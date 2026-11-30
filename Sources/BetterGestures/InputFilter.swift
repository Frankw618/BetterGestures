import CoreGraphics
import Darwin
import Foundation
import os

/// A token survives aliases in a device's HID sender paths. A delayed release cannot end a newer press.
struct TrackpadPress: Sendable, Equatable {
    enum Phase { case down, drag, up }
    let device: UInt64
    let button: CGMouseButton
    let id: UInt64
    let generation: UInt64
    var downUptime: TimeInterval? = nil
    var eventUptime: TimeInterval? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.device == rhs.device && lhs.button == rhs.button && lhs.id == rhs.id && lhs.generation == rhs.generation
    }
}

/// Captures a trackpad button press and its matching drags and release when a mapped
/// click gesture uses the press. The event tap's thread owns the captured-button state.
final class InputFilter: @unchecked Sendable {
    private static let log = Logger(subsystem: DebugLogger.subsystem, category: "input")

    static let eventMask: CGEventMask = {
        let buttons: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                      .rightMouseDown, .rightMouseUp, .rightMouseDragged]
        return buttons.reduce(CGEventMask(0)) { $0 | CGEventMask(1) << $1.rawValue }
    }()

    typealias CommitDragRelease = @Sendable (TrackpadPress, () -> Bool) -> Bool
    private let commitDragRelease: CommitDragRelease
    typealias ClaimRedrag = @Sendable (TrackpadPress, TrackpadPress) -> Bool
    private let claimRedrag: ClaimRedrag
    private let redragStillActive: @Sendable (TrackpadPress) -> Bool
    private let postSessionRelease: @Sendable (CGEvent) -> Void
    private let confirmDragRelease: @Sendable (TrackpadPress) -> Void
    private let makeDragReleaseEvent: @Sendable () -> CGEvent?
    typealias PointerState = (location: CGPoint, flags: CGEventFlags)
    private let releasePointerState: @Sendable () -> PointerState?
    private let postRelease: @Sendable (CGEvent) -> Void
    private let postAllowed: @Sendable () -> Bool
    private let uptime: @Sendable () -> TimeInterval
    private let releaseSignature = UInt64.random(in: 1...UInt64(UInt32.max)) << 32
    private struct DragPolicy {
        var captureClicks = false
        var enabled = false
        var revision: UInt64 = 0
        var alreadyHeld = false
    }
    private let dragPolicy = OSAllocatedUnfairLock(initialState: DragPolicy())

    private let handlePress: @Sendable (TrackpadPress, TrackpadPress.Phase) -> Bool
    private let hardwareButtonDown: @Sendable (CGMouseButton) -> Bool
    private let clickDevices = OSAllocatedUnfairLock(initialState: (map: [UInt64: UInt64](), generation: UInt64(0)))
    private var tap: CFMachPort?
    // A replacement Mach port uses the same event thread, including its button state.
    private lazy var eventLoop: CFRunLoop = {
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var loop: CFRunLoop!
        let thread = Thread {
            let keepAlive = Port()
            RunLoop.current.add(keepAlive, forMode: .default)
            loop = CFRunLoopGetCurrent()
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "InputFilter"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return loop
    }()
    private struct ButtonPress: Hashable {
        var sender: UInt64
        var button: CGMouseButton
    }
    private enum EarlyEnd { case resumeAllowed, settled }

    private struct ObservedPress {
        let press: TrackpadPress
        let number: Int64
        let senders: Set<UInt64>
        let timestamp: UInt64
        let captured: Bool
        var interrupted = false
        var earlyEnd: EarlyEnd?
        var swallowed: Bool { captured && !interrupted }
    }
    private var presses: [ButtonPress: ObservedPress] = [:]
    private var nextPressID: UInt64 = 0

    private var ownership = DragOwnership()

    /// macOS can continue sending drags under its original number after our early up. Each
    /// subsequent, deliberate three-finger movement needs its own balanced downstream press.
    private struct Redrag {
        var tail: DragOwnership.Tail
        let press: TrackpadPress
        let reservedUp: CGEvent
        let startedAt: UInt64
        var confirmationDeadline: TimeInterval?
        var mayResume = true
        var unconfirmed = false
        var interrupted = false
    }
    private var redrag: Redrag?
    private var redragProbe: CFRunLoopTimer?
    private var terminating: DispatchSemaphore?
    private var policyRevision: UInt64 = 0
    private var eventThreadTap: CFMachPort?
    private var releaseProbe: CFRunLoopTimer?
    // Hardware events can originate from the system itself or its WindowServer.
    private var systemSenderPIDs: Set<Int64> = [0]

    init(handlePress: @escaping @Sendable (TrackpadPress, TrackpadPress.Phase) -> Bool,
         commitDragRelease: @escaping CommitDragRelease = { _, _ in false },
         confirmDragRelease: @escaping @Sendable (TrackpadPress) -> Void = { _ in },
         claimRedrag: @escaping ClaimRedrag = { _, _ in false },
         redragStillActive: @escaping @Sendable (TrackpadPress) -> Bool = { _ in false },
         makeDragReleaseEvent: @escaping @Sendable () -> CGEvent? = InputFilter.makeSystemDragRelease,
         releasePointerState: @escaping @Sendable () -> PointerState? = InputFilter.systemPointerState,
         postRelease: @escaping @Sendable (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) },
         postSessionRelease: @escaping @Sendable (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) },
         postAllowed: @escaping @Sendable () -> Bool = { CGPreflightPostEventAccess() },
         uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         hardwareButtonDown: @escaping @Sendable (CGMouseButton) -> Bool = { CGEventSource.buttonState(.hidSystemState, button: $0) }) {
        self.commitDragRelease = commitDragRelease
        self.confirmDragRelease = confirmDragRelease
        self.claimRedrag = claimRedrag
        self.redragStillActive = redragStillActive
        self.postSessionRelease = postSessionRelease
        self.makeDragReleaseEvent = makeDragReleaseEvent
        self.releasePointerState = releasePointerState
        self.postRelease = postRelease
        self.postAllowed = postAllowed
        self.uptime = uptime
        self.handlePress = handlePress
        self.hardwareButtonDown = hardwareButtonDown
    }

    var isInstalled: Bool {
        guard let tap, CFMachPortIsValid(tap) else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    /// The main-thread retry poll only checks the event tap when click capture was requested.
    var needsInstallation: Bool { dragPolicy.withLock { $0.captureClicks } && !isInstalled }

    func setClickDevices(_ senders: [UInt64: UInt64], generation: UInt64 = 0) {
        let changed = clickDevices.withLock { before in
            let changed = before.generation != generation || before.map != senders
            before = (senders, generation)
            return changed
        }
        if changed { checkRedragAfterPolicyChange() }
    }

    func setCaptureClicks(_ enabled: Bool) {
        let changed = dragPolicy.withLock { policy in
            guard policy.captureClicks != enabled else { return false }
            policy.captureClicks = enabled
            policy.revision &+= 1
            policy.alreadyHeld = enabled && policy.enabled && hardwareButtonDown(.left)
            return true
        }
        if changed { checkRedragAfterPolicyChange() }
    }

    func setStrictDragEnabled(_ enabled: Bool) {
        let changed = dragPolicy.withLock { policy in
            guard policy.enabled != enabled else { return false }
            policy.enabled = enabled
            policy.revision &+= 1
            policy.alreadyHeld = policy.captureClicks && enabled && hardwareButtonDown(.left)
            return true
        }
        if changed { checkRedragAfterPolicyChange() }
    }

    private func checkRedragAfterPolicyChange() {
        guard tap != nil else { return }
        let loop = eventLoop
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [weak self] in self?.reconcileRedragOnEventThread() }
        CFRunLoopWakeUp(loop)
    }

    /// A touch-frame callback only enqueues the request. Button state and event ownership remain
    /// serial with native Quartz callbacks. Creation of the run loop happens during tap installation.
    func requestDragRelease(_ press: TrackpadPress) {
        let requested = uptime()
        let loop = eventLoop
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [self] in
            releaseDragOnEventThread(press, requestedAt: requested)
        }
        CFRunLoopWakeUp(loop)
    }

    /// installs the event tap. fails (false) without the accessibility permission.
    /// call from the main thread.
    func install() -> Bool {
        if let tap, CFMachPortIsValid(tap) {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            if CGEvent.tapIsEnabled(tap: tap) { return true }
            CFMachPortInvalidate(tap)
        }
        tap = nil
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: Self.eventMask, callback: inputTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        self.tap = tap

        let loop = eventLoop
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [self] in
            eventThreadTap = tap
            reconcileInterruptedPresses()
            CFRunLoopAddSource(loop, source, .commonModes)
        }
        CFRunLoopWakeUp(loop)
        CGEvent.tapEnable(tap: tap, enable: true)
        Self.log.notice("event filter installed")
        return true
    }

    /// true if the event should be dropped.
    func shouldDrop(_ type: CGEventType, _ event: CGEvent, insertBefore: ((CGEvent) -> Void)? = nil) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // This is a tap status notification, not a mouse sample.
            DispatchQueue.main.async { [weak self] in
                if let tap = self?.tap, CFMachPortIsValid(tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            }
            reconcileInterruptedPresses()
            Self.log.notice("event filter was disabled by the system, turned it back on")
            return false
        }
        let policy = dragPolicy.withLock { $0 }
        if !policy.captureClicks, !policy.enabled, presses.isEmpty, ownership.isIdle, redrag == nil {
            // No native input is owned. A duplicate or superseded up of our own remains private.
            return type == .leftMouseUp && isReleaseTag(event.getIntegerValueField(.eventSourceUserData))
        }
        let tag = event.getIntegerValueField(.eventSourceUserData)
        if type == .leftMouseUp, isReleaseTag(tag) {
            return handleTaggedRelease(event)
        }
        if let pending = ownership.pending {
            accountForNativeEdge(type, event, pending: pending, insertBefore: insertBefore)
        }
        if redrag != nil, let drop = routeRedrag(type, event, insertBefore: insertBefore) { return drop }
        // Generated Command-clicks pass to their original target. They cannot supply a native drag.
        if tag == ShortcutSender.commandClickEventTag {
            if type == .leftMouseDown {
                ownership.generatedDown(strictEnabled: policy.enabled)
                scheduleReleaseProbeIfNeeded()
            } else if type == .leftMouseUp { reconcileBlockedButton() }
            return false
        }
        synchronizeDragPolicy(policy)
        if type == .rightMouseDown { ownership.observeUnclaimed(type) }
        if type == .leftMouseDown || type == .leftMouseDragged || type == .leftMouseUp {
            if ownership.hasTails, let drop = routeReleasedTail(type, event, insertBefore: insertBefore) { return drop }
            ownership.observeUnclaimed(type)
            if policy.enabled {
                ownership.observeNative(type, sender: TrackpadClickSource.sender(of: event),
                                        number: event.getIntegerValueField(.mouseEventNumber), timestamp: event.timestamp,
                                        devices: clickDevices.withLock { $0 }, isSystem: { belongsToSystem(event) },
                                        leftDown: { hardwareButtonDown(.left) })
                scheduleReleaseProbeIfNeeded()
            }
        }
        switch type {
        case .leftMouseDown, .rightMouseDown:
            let button: CGMouseButton = type == .leftMouseDown ? .left : .right
            let sender = TrackpadClickSource.sender(of: event)
            let old = matching(button, sender: sender, number: 0)
            if let old {
                if old.value.timestamp > event.timestamp { return false }
                let number = event.getIntegerValueField(.mouseEventNumber)
                if old.value.press.generation == clickDevices.withLock({ $0.generation }),
                   number != 0 && number == old.value.number {
                    return old.value.swallowed
                }
                presses[old.key] = nil
            }
            // Install the replacement token before retiring the old one. Frames can arrive
            // on another thread between callbacks, even though Quartz orders the button events.
            let swallow = observe(event, button: button, sender: sender, phase: .down)
            if let old { endObservation(old.value) }
            return swallow
        case .leftMouseDragged, .leftMouseUp, .rightMouseDragged, .rightMouseUp:
            let button: CGMouseButton = type == .leftMouseDragged || type == .leftMouseUp ? .left : .right
            let released = type == .leftMouseUp || type == .rightMouseUp
            let sender = TrackpadClickSource.sender(of: event)
            let number = released ? event.getIntegerValueField(.mouseEventNumber) : 0
            if let (key, record) = matching(button, sender: sender, number: number) {
                guard event.timestamp >= record.timestamp else { return false }
                if released {
                    // After a new press or reconnect, a matching sender and recent timestamp
                    // cannot pair an up if either press number is missing. Leave the current
                    // press intact while hardware still reports the button down.
                    let uncertain = number == 0 || record.number == 0 || (record.interrupted && sender == 0)
                    if uncertain && hardwareButtonDown(button) { return false }
                    end(key)
                } else if record.earlyEnd == nil, dragPolicy.withLock({ $0.captureClicks }),
                          clickDevices.withLock({ $0.generation == record.press.generation && $0.map[sender] == record.press.device }) {
                    var press = record.press
                    press.eventUptime = Self.eventTime(event)
                    _ = handlePress(press, .drag)
                }
                return record.swallowed
            }
            // A native drag may already be underway when observation starts. Its down
            // belonged to the system, so its drags and release must continue there.
            guard !released, !presses.contains(where: { $0.key.button == button && $0.value.senders.contains(sender) })
                else { return false }
            return observe(event, button: button, sender: sender, phase: .drag)
        default:
            return false
        }
    }

    private func observe(_ event: CGEvent, button: CGMouseButton, sender: UInt64, phase: TrackpadPress.Phase) -> Bool {
        let devices = clickDevices.withLock { $0 }
        guard dragPolicy.withLock({ $0.captureClicks }), sender != 0, let device = devices.map[sender] else { return false }
        nextPressID &+= 1
        let time = Self.eventTime(event)
        let press = TrackpadPress(device: device, button: button, id: nextPressID, generation: devices.generation,
                                  downUptime: phase == .down ? time : nil, eventUptime: time)
        let handled = handlePress(press, phase)
        let swallow = phase == .down && handled
        let key = ButtonPress(sender: sender, button: button)
        // Drop oldest disconnected ownership when its device never delivered a release.
        if presses.count >= 32, let oldest = presses.filter({ devices.map[$0.key.sender] == nil })
            .min(by: { $0.value.press.id < $1.value.press.id }) {
            end(oldest.key)
        }
        let senders = Set(devices.map.compactMap { $0.value == device ? $0.key : nil })
        presses[key] = ObservedPress(press: press, number: event.getIntegerValueField(.mouseEventNumber),
                                     senders: senders, timestamp: event.timestamp,
                                     captured: swallow)
        let number = event.getIntegerValueField(.mouseEventNumber)
        if button == .left, phase == .down, !swallow, number > 0, time != nil,
           !ownership.blockedUntilRelease, dragPolicy.withLock({ $0.enabled && $0.revision == policyRevision }),
           belongsToSystem(event) {
            ownership.track(.init(press: press, sender: sender, number: number, aliases: senders,
                                  downTime: event.timestamp, revision: policyRevision))
        }
        return swallow
    }

    private func synchronizeDragPolicy(_ policy: DragPolicy) {
        guard policy.revision != policyRevision else { return }
        policyRevision = policy.revision
        ownership.routingPolicyChanged(leftAlreadyHeld: policy.alreadyHeld && hardwareButtonDown(.left))
        scheduleReleaseProbeIfNeeded()
    }

    private func scheduleReleaseProbeIfNeeded() {
        guard ownership.blockedUntilRelease, eventThreadTap != nil, releaseProbe == nil else { return }
        // An unrelated mouse may disappear with its button down. Stop polling as soon as
        // the combined HID state proves no left button remains down.
        releaseProbe = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 0.1, 0.1, 0, 0) { [weak self] _ in
            self?.reconcileBlockedButton()
        }
        if let releaseProbe { CFRunLoopAddTimer(CFRunLoopGetCurrent(), releaseProbe, CFRunLoopMode.commonModes) }
    }

    private func reconcileBlockedButton() {
        if ownership.blockedUntilRelease && (!dragPolicy.withLock({ $0.enabled }) || !hardwareButtonDown(.left)) {
            ownership.allButtonsUp()
        }
        if !ownership.blockedUntilRelease, let probe = releaseProbe {
            CFRunLoopTimerInvalidate(probe)
            releaseProbe = nil
        }
    }

    private static func eventTime(_ event: CGEvent) -> TimeInterval? {
        event.timestamp > 0 ? Double(event.timestamp) / 1_000_000_000 : nil
    }

    private func belongsToSystem(_ event: CGEvent) -> Bool {
        guard event.getIntegerValueField(.eventSourceUserData) == 0,
              Int32(truncatingIfNeeded: event.getIntegerValueField(.eventSourceStateID)) != CGEventSourceStateID.privateState.rawValue
        else { return false }
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        if systemSenderPIDs.contains(pid) { return true }
        guard pid > 0, pid <= Int64(Int32.max) else { return false }
        var path = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid_t(pid), &path, UInt32(path.count))
        guard length > 0 else { return false }
        let executable = String(decoding: path.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard executable.hasPrefix("/System/Library/"), executable.hasSuffix("/WindowServer") else { return false }
        systemSenderPIDs.insert(pid)
        return true
    }

    /// Called on the Quartz event thread. The pipeline validates the current fingers and settings
    /// inside commitDragRelease. Nothing resumes until the tagged up is actually observed.
    func releaseDragOnEventThread(_ press: TrackpadPress, requestedAt: TimeInterval) {
        if redrag?.press == press {
            endRedrag(mayResume: true)
            return
        }
        let now = uptime()
        guard let drag = ownership.candidate(for: press), now >= requestedAt, now - requestedAt <= 0.160,
              dragPolicy.withLock({ $0.captureClicks && $0.enabled && $0.revision == drag.revision }), clickDevices.withLock({ drag.stillAttributed(in: $0) }),
              let record = presses[ButtonPress(sender: drag.sender, button: .left)], record.press == press, !record.captured, !record.interrupted,
              eventThreadTap.map({ CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) }) ?? true,
              hardwareButtonDown(.left)
        else { return }
        let up = makeDragReleaseEvent()
        let tag = releaseTag(press)
        if let up {
            up.setIntegerValueField(.mouseEventNumber, value: drag.number)
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.setDoubleValueField(.mouseEventPressure, value: 0)
            up.setIntegerValueField(.eventSourceUserData, value: tag)
        }
        let permitted = postAllowed()
        // A failed allocation still consumes an eligible claim. Position and flags must
        // describe the drop after any wait for the touch lock.
        _ = commitDragRelease(press) { [self] in
            guard permitted, uptime() - requestedAt <= 0.160, hardwareButtonDown(.left),
                  let up, let pointer = releasePointerState() else { return false }
            up.location = pointer.location
            up.flags = pointer.flags
            guard hardwareButtonDown(.left), !hardwareButtonDown(.right),
                  dragPolicy.withLock({ $0.captureClicks && $0.enabled && $0.revision == drag.revision }),
                  clickDevices.withLock({ drag.stillAttributed(in: $0) })
            else { return false }
            let postedAt = uptime()
            guard postedAt - requestedAt <= 0.160 else { return false }
            up.timestamp = DispatchTime.now().uptimeNanoseconds
            ownership.submit(drag, up: up, tag: tag, at: postedAt)
            postRelease(up)
            return true
        }
    }

    private static func makeSystemDragRelease() -> CGEvent? {
        guard let source = CGEventSource(stateID: .privateState) else { return nil }
        source.localEventsSuppressionInterval = 0
        return CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: .zero, mouseButton: .left)
    }

    private static func systemPointerState() -> PointerState? {
        guard let point = CGEvent(source: nil)?.location, point.x.isFinite, point.y.isFinite else { return nil }
        return (point, CGEventSource.flagsState(.combinedSessionState))
    }

    private func makeCurrentDragRelease() -> CGEvent? {
        guard let up = makeDragReleaseEvent(), let pointer = releasePointerState() else { return nil }
        up.location = pointer.location
        up.flags = pointer.flags
        return up
    }

    private func isReleaseTag(_ tag: Int64) -> Bool {
        UInt64(bitPattern: tag) & 0xFFFF_FFFF_0000_0000 == releaseSignature
    }

    private func releaseTag(_ press: TrackpadPress) -> Int64 {
        Int64(bitPattern: releaseSignature | (press.id & 0xFFFF_FFFF))
    }

    private func handleTaggedRelease(_ event: CGEvent) -> Bool {
        if let owned = redrag, let deadline = owned.confirmationDeadline,
           event.getIntegerValueField(.eventSourceUserData) == releaseTag(owned.press),
           event.getIntegerValueField(.mouseEventNumber) == owned.tail.number {
            retireRedrag(owned, mayResume: owned.mayResume && uptime() <= deadline)
            return false
        }
        guard let pending = ownership.pending,
              event.getIntegerValueField(.eventSourceUserData) == pending.tag,
              event.getIntegerValueField(.mouseEventNumber) == pending.drag.number else { return true }
        guard stillOwes(pending) else {
            ownership.discardSubmission()
            return true
        }
        settle(pending, with: event, eligibleRevision: activeRevision)
        return false
    }

    private var activeRevision: UInt64? {
        dragPolicy.withLock { $0.captureClicks && $0.enabled ? $0.revision : nil }
    }

    private func stillOwes(_ pending: DragOwnership.Submission) -> Bool {
        let record = presses[ButtonPress(sender: pending.drag.sender, button: .left)]
        return ownership.stillOwes(pending, currentPress: record?.interrupted == false ? record?.press : nil,
                                   devices: clickDevices.withLock { $0 })
    }

    private func settle(_ pending: DragOwnership.Submission, with up: CGEvent, eligibleRevision: UInt64?) {
        let resume = ownership.settle(pending, at: uptime(), location: up.location, timestamp: up.timestamp,
                                      eligibleRevision: eligibleRevision, devices: clickDevices.withLock { $0 })
        let drag = pending.drag
        presses[ButtonPress(sender: drag.sender, button: .left)]?.earlyEnd = resume ? .resumeAllowed : .settled
        if resume { confirmDragRelease(drag.press) }
        else { _ = handlePress(drag.press, .up) }
    }

    private func accountForNativeEdge(_ type: CGEventType, _ event: CGEvent, pending: DragOwnership.Submission,
                                      insertBefore: ((CGEvent) -> Void)?) {
        switch pending.classify(type, sender: TrackpadClickSource.sender(of: event),
                                number: event.getIntegerValueField(.mouseEventNumber), timestamp: event.timestamp) {
        case .unrelated: return
        case .nextDown:
            // Deliver the outstanding up before the competing down. A queued duplicate will be ignored.
            if let insertBefore, stillOwes(pending) {
                let up = pending.event.copy() ?? pending.event
                up.timestamp = min(up.timestamp, event.timestamp)
                insertBefore(up)
                settle(pending, with: up, eligibleRevision: nil)
            } else { ownership.discardSubmission() }
        case .throughUp, .conflictingDrag:
            ownership.discardSubmission()
        }
    }

    /// Return nil to continue with ordinary input handling. A qualified continuation preserves
    /// the original movement and inserts its new down immediately before that movement.
    private func routeReleasedTail(_ type: CGEventType, _ event: CGEvent, insertBefore: ((CGEvent) -> Void)?) -> Bool? {
        let number = event.getIntegerValueField(.mouseEventNumber)
        let sender = TrackpadClickSource.sender(of: event)
        let decision = ownership.routeTail(type, sender: sender, number: number, timestamp: event.timestamp,
                                           devices: clickDevices.withLock { $0 }, isSystem: { belongsToSystem(event) },
                                           location: { event.location })
        let tail: DragOwnership.Tail
        switch decision {
        case .unrelated: return nil
        case .replaced(let press):
            if let key = presses.first(where: { $0.value.press == press })?.key { end(key) }
            return nil
        case .ended(let press):
            if let key = presses.first(where: { $0.value.press == press })?.key { end(key) }
            if !hardwareButtonDown(.left) { ownership.allButtonsUp() }
            return true
        case .suppress: return true
        case .canResume(let previous): tail = previous
        }
        guard let insertBefore, redrag == nil, policyAllows(tail, sender: sender), let time = Self.eventTime(event),
              event.getIntegerValueField(.mouseEventDeltaX) != 0 || event.getIntegerValueField(.mouseEventDeltaY) != 0,
              !hardwareButtonDown(.right) else { return true }
        let next = TrackpadPress(device: tail.press.device, button: .left, id: nextPressID &+ 1,
                                 generation: tail.press.generation, downUptime: time, eventUptime: time)
        guard claimRedrag(tail.press, next) else { return true }
        nextPressID = next.id
        // Build a fresh mouse event so the earlier drag's original target window/PID is not
        // copied onto a press starting over a different control or application.
        guard policyAllows(tail, sender: sender), postAllowed(), let up = makeCurrentDragRelease(), let down = up.copy(),
              redragStillActive(next), !hardwareButtonDown(.right), policyAllows(tail, sender: sender) else {
            ownership.abandonRestart()
            _ = handlePress(next, .up)
            return true
        }
        down.type = .leftMouseDown
        down.location = event.location
        if event.timestamp - tail.lastMotionTime <= 35_000_000, tail.lastLocation.x.isFinite, tail.lastLocation.y.isFinite {
            down.location = tail.lastLocation  // Measured prior pointer point; never extrapolate across an idle gap.
        }
        down.timestamp = event.timestamp
        down.flags = event.flags
        down.setIntegerValueField(.mouseEventNumber, value: number)
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        down.setIntegerValueField(.mouseEventDeltaX, value: 0)
        down.setIntegerValueField(.mouseEventDeltaY, value: 0)
        down.setDoubleValueField(.mouseEventPressure, value: event.getDoubleValueField(.mouseEventPressure))
        down.setIntegerValueField(.eventSourceUserData, value: releaseTag(next))
        up.setIntegerValueField(.mouseEventNumber, value: number)
        up.setIntegerValueField(.mouseEventClickState, value: 1)
        up.setIntegerValueField(.eventSourceUserData, value: releaseTag(next))
        up.setDoubleValueField(.mouseEventPressure, value: 0)
        up.location = event.location
        up.flags = event.flags
        guard let claimed = ownership.claimTail(tail.press) else { _ = handlePress(next, .up); return true }
        if let key = presses.first(where: { $0.value.press == tail.press })?.key { presses[key] = nil }
        redrag = Redrag(tail: claimed, press: next, reservedUp: up, startedAt: event.timestamp)
        startRedragProbe()
        insertBefore(down)  // CGEventTapPostEvent delivers this before the unmodified drag returned by the callback.
        return false
    }

    private func policyAllows(_ tail: DragOwnership.Tail, sender: UInt64? = nil) -> Bool {
        tail.permitsRestart(revision: activeRevision, devices: clickDevices.withLock { $0 }, sender: sender)
    }

    /// A natural up for this sequence can always finish our downstream press. A competing down
    /// must see the old up before it starts. The callback's proxy provides that ordering.
    private func routeRedrag(_ type: CGEventType, _ event: CGEvent, insertBefore: ((CGEvent) -> Void)?) -> Bool? {
        guard var owned = redrag else { return nil }
        let sender = TrackpadClickSource.sender(of: event)
        let knownNumber = event.getIntegerValueField(.mouseEventNumber) == owned.tail.number && belongsToSystem(event)
        let same = knownNumber && owned.tail.senders.contains(sender)
        let numberedUp = knownNumber && type == .leftMouseUp && sender == 0
        // The public event number belongs to the original OS stream. An old delivery from that
        // stream cannot end or move the newer logical press which started at this exact drag sample.
        if (same || numberedUp) && (type == .leftMouseDragged || type == .leftMouseUp || type == .leftMouseDown)
            && event.timestamp < owned.startedAt { return true }
        switch type {
        case .leftMouseUp where same || numberedUp:
            retireRedrag(owned, mayResume: false, preserveTail: false)
            return false
        case .leftMouseDragged where same:
            if event.timestamp < owned.tail.lastMotionTime { return true }
            if owned.confirmationDeadline != nil { return true } // The pending up owns the boundary; never let another update move the item.
            guard policyAllows(owned.tail, sender: sender) else {
                endRedrag(mayResume: false, insertBefore: insertBefore)
                return true
            }
            owned.tail.lastMotionTime = event.timestamp
            owned.tail.lastLocation = event.location
            owned.reservedUp.location = event.location
            owned.reservedUp.flags = event.flags
            redrag = owned
            return false
        case .leftMouseDown, .rightMouseDown, .leftMouseDragged, .rightMouseDragged, .leftMouseUp:
            endRedrag(mayResume: false, insertBefore: insertBefore)
            return nil
        default: return nil
        }
    }

    private func retireRedrag(_ owned: Redrag, mayResume: Bool, preserveTail: Bool = true) {
        redrag = nil
        defer { terminating?.signal(); terminating = nil }
        if let timer = redragProbe { CFRunLoopTimerInvalidate(timer); redragProbe = nil }
        let resume = ownership.endRedrag(owned.tail, press: owned.press, preserveTail: preserveTail, mayResume: mayResume,
                                         eligibleRevision: activeRevision, devices: clickDevices.withLock { $0 })
        if resume { confirmDragRelease(owned.press) }
        else if !owned.unconfirmed { _ = handlePress(owned.press, .up) }
    }

    private func endRedrag(mayResume: Bool, insertBefore: ((CGEvent) -> Void)? = nil) {
        guard var owned = redrag else { return }
        owned.mayResume = owned.mayResume && mayResume
        if let insertBefore {
            // If an asynchronous copy is already queued, its tag will be discarded when it
            // arrives. The proxy sends exactly one up downstream before a competing native down.
            if owned.confirmationDeadline == nil || !owned.interrupted {
                let up = owned.reservedUp.copy() ?? owned.reservedUp
                up.timestamp = DispatchTime.now().uptimeNanoseconds
                insertBefore(up)
            } // During a tap outage, our queued up may already have passed straight to the target.
            retireRedrag(owned, mayResume: owned.mayResume)
            return
        }
        if owned.confirmationDeadline == nil {
            owned.confirmationDeadline = uptime() + 0.5
            if mayResume, let current = makeCurrentDragRelease() {
                owned.reservedUp.location = current.location
                owned.reservedUp.flags = current.flags
            }
            owned.reservedUp.timestamp = DispatchTime.now().uptimeNanoseconds
            redrag = owned
            postSessionRelease(owned.reservedUp)
        } else { redrag = owned }
    }

    private func startRedragProbe() {
        guard eventThreadTap != nil, redragProbe == nil else { return }
        redragProbe = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 0.25, 0.25, 0, 0) { [weak self] _ in
            self?.reconcileRedragOnEventThread()
        }
        if let redragProbe { CFRunLoopAddTimer(CFRunLoopGetCurrent(), redragProbe, CFRunLoopMode.commonModes) }
    }

    func reconcileRedragOnEventThread() {
        guard let owned = redrag else { return }
        if let deadline = owned.confirmationDeadline {
            if !policyAllows(owned.tail) { redrag?.mayResume = false }
            if !owned.unconfirmed, uptime() > deadline {
                // Keep the reserved up available to balance a later competing down. The touch
                // pipeline can now forget the child, and a late acknowledgment cannot rearm it.
                redrag?.unconfirmed = true
                redrag?.mayResume = false
                _ = handlePress(owned.press, .up)
                if let timer = redragProbe { CFRunLoopTimerInvalidate(timer); redragProbe = nil }
            }
        } else if !policyAllows(owned.tail) || !redragStillActive(owned.press) {
            endRedrag(mayResume: false)
        }
    }

    /// App termination may occur before another pointer callback. The reserved release needs
    /// neither a fresh touch frame nor a CGEventSource allocation on this shutdown path.
    func finishRedragBeforeTermination() {
        guard tap != nil else { return }
        let done = DispatchSemaphore(value: 0)
        let loop = eventLoop
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [self] in
            guard redrag != nil else { done.signal(); return }
            terminating = done
            endRedrag(mayResume: false)
        }
        CFRunLoopWakeUp(loop)
        _ = done.wait(timeout: .now() + 1)
    }

    private func matching(_ button: CGMouseButton, sender: UInt64, number: Int64)
        -> Dictionary<ButtonPress, ObservedPress>.Element? {
        guard sender != 0 || number != 0 else { return nil }
        var matches = presses.lazy.filter { key, record in
            guard key.button == button else { return false }
            if sender == 0 { return number == record.number }
            return record.senders.contains(sender) && (number == 0 || record.number == 0 || number == record.number)
        }.makeIterator()
        guard let match = matches.next(), matches.next() == nil else { return nil }
        return match
    }

    private func end(_ key: ButtonPress) {
        if let record = presses.removeValue(forKey: key) { endObservation(record) }
    }

    private func endObservation(_ record: ObservedPress) {
        if record.earlyEnd != .settled { _ = handlePress(record.press, .up) }
    }

    private func reconcileInterruptedPresses() {
        if redrag != nil {
            redrag?.interrupted = true
            endRedrag(mayResume: false)
        }
        let held = dragPolicy.withLock { $0.enabled } && hardwareButtonDown(.left)
        ownership.routingPolicyChanged(leftAlreadyHeld: held, observationInterrupted: true)
        scheduleReleaseProbeIfNeeded()
        // A press or release could have reached the system during the gap. Resume native
        // delivery, but keep already-attributed holds until a release can be verified.
        for (key, record) in presses {
            if hardwareButtonDown(record.press.button) {
                presses[key]?.interrupted = true
            } else {
                end(key)
            }
        }
    }
}

private func inputTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let filter = Unmanaged<InputFilter>.fromOpaque(refcon).takeUnretainedValue()
    return filter.shouldDrop(type, event, insertBefore: { $0.tapPostEvent(proxy) }) ? nil : Unmanaged.passUnretained(event)
}
