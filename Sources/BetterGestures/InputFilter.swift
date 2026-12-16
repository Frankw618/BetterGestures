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
    var sender: UInt64? = nil
    // Temporary HID evidence has no capture or release authority. Keep
    // its original number so a different mouse up cannot clear the veto.
    var unassignedNumber: Int64? = nil
    // Aggregate HID state cannot distinguish two devices holding the same
    // button. Preserve the conflict even if the mouse lifts before dispatch.
    var overlapsUnattributedButton = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.device == rhs.device && lhs.button == rhs.button && lhs.id == rhs.id && lhs.generation == rhs.generation
    }
}

/// Availability of native button edges, independent of how the touch pipeline receives them.
enum TrackpadButtonObservation {
    case interrupted, resumed
    case nativeUp(button: CGMouseButton, sender: UInt64, number: Int64, uptime: TimeInterval?)
    case unassigned(TrackpadPress)
    case routes(generation: UInt64, senders: [UInt64: UInt64])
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
    private let dragPointerIsLocal: @Sendable () -> Bool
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
    private let observeButtons: @Sendable (TrackpadButtonObservation) -> Void
    private let hardwareButtonDown: @Sendable (CGMouseButton) -> Bool
    private struct ClickDevices {
        let map: [UInt64: UInt64]
        var generation: UInt64
        var gap = TrackpadClickSource.Gap()
        let aliases: [UInt64: Set<UInt64>]
        var routes: DragOwnership.Devices { (map, generation) }

        init(_ map: [UInt64: UInt64], generation: UInt64) {
            self.map = map
            self.generation = generation
            aliases = map.reduce(into: [:]) { result, entry in
                result[entry.value, default: []].insert(entry.key)
            }
        }
    }
    private let clickDevices = OSAllocatedUnfairLock(initialState: ClickDevices([:], generation: 0))
    // The event thread owns the port and its outstanding button state. Only
    // publish a replacement after its source is attached and ready to observe.
    private let publishedTap = OSAllocatedUnfairLock<(any InputEventTap)?>(initialState: nil)
    private let makeTap: @Sendable (InputFilter) -> (any InputEventTap)?
    @MainActor private var installationPending = false
    @MainActor private var retry = RetryDelay()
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
    // Veto only. These buttons never authorize capturing a native event.
    private var unattributedButtons = Set<CGMouseButton>()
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
    private var suppressCommandClickUp = false
    private var redragProbe: CFRunLoopTimer?
    private var terminating: DispatchSemaphore?
    private var policyRevision: UInt64 = 0
    private var eventThreadTap: (any InputEventTap)?
    private var interrupted = false
    private var releaseProbe: CFRunLoopTimer?
    // Hardware events can originate from the system itself or its WindowServer.
    private var systemSenderPIDs: Set<Int64> = [0]

    init(handlePress: @escaping @Sendable (TrackpadPress, TrackpadPress.Phase) -> Bool,
         observeButtons: @escaping @Sendable (TrackpadButtonObservation) -> Void = { _ in },
         commitDragRelease: @escaping CommitDragRelease = { _, _ in false },
         confirmDragRelease: @escaping @Sendable (TrackpadPress) -> Void = { _ in },
         claimRedrag: @escaping ClaimRedrag = { _, _ in false },
         redragStillActive: @escaping @Sendable (TrackpadPress) -> Bool = { _ in false },
         dragPointerIsLocal: @escaping @Sendable () -> Bool = { true },
         makeDragReleaseEvent: @escaping @Sendable () -> CGEvent? = InputFilter.makeSystemDragRelease,
         releasePointerState: @escaping @Sendable () -> PointerState? = InputFilter.systemPointerState,
         postRelease: @escaping @Sendable (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) },
         postSessionRelease: @escaping @Sendable (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) },
         postAllowed: @escaping @Sendable () -> Bool = { CGPreflightPostEventAccess() },
         uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         makeTap: @escaping @Sendable (InputFilter) -> (any InputEventTap)? = { QuartzInputEventTap($0) },
         hardwareButtonDown: @escaping @Sendable (CGMouseButton) -> Bool = { CGEventSource.buttonState(.hidSystemState, button: $0) }) {
        self.commitDragRelease = commitDragRelease
        self.confirmDragRelease = confirmDragRelease
        self.claimRedrag = claimRedrag
        self.redragStillActive = redragStillActive
        self.dragPointerIsLocal = dragPointerIsLocal
        self.postSessionRelease = postSessionRelease
        self.makeDragReleaseEvent = makeDragReleaseEvent
        self.releasePointerState = releasePointerState
        self.postRelease = postRelease
        self.postAllowed = postAllowed
        self.uptime = uptime
        self.handlePress = handlePress
        self.observeButtons = observeButtons
        self.makeTap = makeTap
        self.hardwareButtonDown = hardwareButtonDown
    }

    var isInstalled: Bool {
        publishedTap.withLock { $0 }?.isEnabled == true
    }

    /// The main-thread retry poll only checks the event tap when click capture was requested.
    var needsInstallation: Bool { dragPolicy.withLock { $0.captureClicks } && !isInstalled }

    func setClickDevices(_ senders: [UInt64: UInt64], generation: UInt64 = 0, gap: TrackpadClickSource.Gap = .init()) {
        // The reverse lookup changes only on a device scan. Each observed down
        // retains its exact aliases even when the next scan replaces this map.
        var next = clickDevices.withLock { $0 }
        let recovering = !next.gap.devices.isEmpty
        if next.map == senders {
            guard next.generation != generation || next.gap != gap else { return }
            next.generation = generation
        } else {
            next = ClickDevices(senders, generation: generation)
        }
        next.gap = gap
        let snapshot = next
        clickDevices.withLock { $0 = snapshot }
        if generation != 0 || recovering || !gap.devices.isEmpty {
            observeButtons(.routes(generation: generation, senders: senders))
        }
        checkRedragAfterPolicyChange()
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
        if changed {
            Self.log.debug("Three-finger drag optimization active: \(enabled, privacy: .public)")
            checkRedragAfterPolicyChange()
        }
    }

    // Core Foundation does not enforce Sendable on run-loop blocks. Require it
    // here so callers on MainActor never inherit its executor on the tap thread.
    private func enqueueOnEventThread(_ work: @escaping @Sendable () -> Void) {
        let loop = eventLoop
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(loop)
    }

    private func checkRedragAfterPolicyChange() {
        guard publishedTap.withLock({ $0 != nil }) else { return }
        enqueueOnEventThread { [weak self] in self?.reconcileRedragOnEventThread() }
    }

    /// A touch-frame callback only enqueues the request. Button state and event ownership remain
    /// serial with native Quartz callbacks. Creation of the run loop happens during tap installation.
    func requestDragRelease(_ press: TrackpadPress) {
        let requested = uptime()
        enqueueOnEventThread { [self] in
            releaseDragOnEventThread(press, requestedAt: requested)
        }
    }

    // The previous device session's failed install must not hold off a fresh
    // wake check. syncCapture still serializes installation and owns the port.
    @MainActor func resetInstallationBackoff() {
        retry.reset()
    }

    /// A heartbeat can discover the outage before Quartz delivers its status
    /// callback. Queue the same repair on the owner thread without blocking AppKit.
    @MainActor func syncCapture(_ enabled: Bool, reportFailure: @escaping @MainActor @Sendable (Bool) -> Void) {
        setCaptureClicks(enabled)
        if enabled && installationPending { return }
        guard enabled, !isInstalled else {
            retry.reset()
            reportFailure(false)
            return
        }
        guard retry.canAttempt(at: uptime()) else { return }
        installationPending = true
        let expected = publishedTap.withLock { $0 }
        enqueueOnEventThread { [self] in
            if dragPolicy.withLock({ $0.captureClicks }) { recoverTapOnEventThread(expected) }
            DispatchQueue.main.async { [self] in
                installationPending = false
                // A toggle may have changed while the port was being created.
                let failed = needsInstallation
                if failed { retry.failed(at: uptime()) } else { retry.reset() }
                reportFailure(failed)
            }
        }
    }

    /// Both disabled notifications and health checks are serialized here. A
    /// late notification for a now healthy port cannot interrupt a newer press.
    func recoverTapOnEventThread(_ expected: (any InputEventTap)?, create: (() -> (any InputEventTap)?)? = nil) {
        guard eventThreadTap === expected, expected?.isEnabled != true else { return }
        if !interrupted {
            interrupted = true
            reconcileInterruptedPresses()
        }
        if expected?.enable() != true {
            expected?.invalidate()
            eventThreadTap = nil
            publishedTap.withLock { $0 = nil }
            let replacement = if let create { create() } else { makeTap(self) }
            guard let next = replacement else { return }
            guard next.isEnabled || next.enable() else { next.invalidate(); return }
            eventThreadTap = next
        }
        // Creation and re-enabling may block. If capture was disabled in the
        // meantime, only existing native sequences can still require the port.
        guard dragPolicy.withLock({ $0.captureClicks }) || !presses.isEmpty || !ownership.isIdle || redrag != nil else {
            eventThreadTap?.invalidate()
            eventThreadTap = nil
            publishedTap.withLock { $0 = nil }
            return
        }
        interrupted = false
        // A mouse may already be held when event observation (re)starts.
        // An up missed during the outage must also retire its old veto.
        unattributedButtons.removeAll(keepingCapacity: true)
        for button in [CGMouseButton.left, .right] where hardwareButtonDown(button) {
            unattributedButtons.insert(button)
        }
        scheduleReleaseProbeIfNeeded()
        observeButtons(.resumed)
        publishedTap.withLock { $0 = eventThreadTap }
        Self.log.notice("event filter ready")
    }

    func receive(_ type: CGEventType, _ event: CGEvent, from tap: any InputEventTap,
                 insertBefore: @escaping (CGEvent) -> Void) -> Bool {
        guard eventThreadTap === tap else { return false }
        return shouldDrop(type, event, insertBefore: insertBefore)
    }

    /// Quartz fields are immutable within one callback. Device attribution,
    /// hardware state and delivery permission are deliberately checked live.
    private struct MouseSample {
        let event: CGEvent
        let sender: UInt64
        let number: Int64
        let tag: Int64

        init(_ event: CGEvent, tag: Int64) {
            self.event = event
            sender = TrackpadClickSource.sender(of: event)
            number = event.getIntegerValueField(.mouseEventNumber)
            self.tag = tag
        }
    }

    /// true if the event should be dropped.
    func shouldDrop(_ type: CGEventType, _ event: CGEvent, insertBefore: ((CGEvent) -> Void)? = nil) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventThreadTap {
                recoverTapOnEventThread(tap)
            } else {
                // A disconnected stream still revokes any outstanding observations.
                reconcileInterruptedPresses()
            }
            return false
        }
        // Even a release with no attributed token can end a down missed during an outage.
        // Our own generated releases are not independent native button observations.
        let policy = dragPolicy.withLock { $0 }
        let idle = !policy.captureClicks && !policy.enabled && presses.isEmpty && ownership.isIdle && redrag == nil &&
            !suppressCommandClickUp
        let released = type == .leftMouseUp || type == .rightMouseUp
        let down = type == .leftMouseDown || type == .rightMouseDown
        if idle && !released && !down { return false }
        let tag = event.getIntegerValueField(.eventSourceUserData)
        if !policy.captureClicks, down, tag != CommandClickSender.eventTag {
            noteUnattributedButton(type == .leftMouseDown ? .left : .right)
        }
        if idle && !released { return false }
        let sample = MouseSample(event, tag: tag)
        if released, tag != CommandClickSender.eventTag, !isReleaseTag(tag) {
            if !unattributedButtons.isEmpty { reconcileUnattributedButtons() }
            observeButtons(.nativeUp(button: type == .leftMouseUp ? .left : .right, sender: sample.sender,
                                     number: sample.number, uptime: Self.eventTime(event)))
        }
        if idle {
            // No native input is owned. A duplicate or superseded up of our own remains private.
            return type == .leftMouseUp && isReleaseTag(tag)
        }
        if type == .leftMouseUp, isReleaseTag(tag) {
            return handleTaggedRelease(sample)
        }
        // A re-drag can start between the sender's final check and Quartz
        // delivery. Suppress both click edges even if the drag ends between
        // them. A timed-out release still uses the normal cleanup below.
        if tag == CommandClickSender.eventTag {
            if type == .leftMouseDown {
                suppressCommandClickUp = redrag?.unconfirmed == false
                if suppressCommandClickUp { return true }
            } else if type == .leftMouseUp && suppressCommandClickUp {
                suppressCommandClickUp = false
                return true
            }
        }
        if let pending = ownership.pending {
            accountForNativeEdge(type, sample, pending: pending, insertBefore: insertBefore)
        }
        if redrag != nil, let drop = routeRedrag(type, sample, insertBefore: insertBefore) { return drop }
        // Generated Command-clicks cannot supply a native drag.
        if tag == CommandClickSender.eventTag {
            if type == .leftMouseDown {
                ownership.generatedDown(strictEnabled: policy.enabled)
                scheduleReleaseProbeIfNeeded()
            } else if type == .leftMouseUp { reconcileBlockedButtonsOnEventThread() }
            return false
        }
        let sender = sample.sender
        synchronizeDragPolicy(policy)
        if type == .rightMouseDown { ownership.observeUnclaimed(type) }
        if type == .leftMouseDown || type == .leftMouseDragged || type == .leftMouseUp {
            if ownership.hasTails, let drop = routeReleasedTail(type, sample, insertBefore: insertBefore) { return drop }
            ownership.observeUnclaimed(type)
            if policy.enabled {
                ownership.observeNative(type, sender: sender, number: sample.number, timestamp: event.timestamp,
                                        devices: clickDevices.withLock { $0.routes }, isSystem: { belongsToSystem(sample) },
                                        leftDown: { hardwareButtonDown(.left) })
                scheduleReleaseProbeIfNeeded()
            }
        }
        switch type {
        case .leftMouseDown, .rightMouseDown:
            let button: CGMouseButton = type == .leftMouseDown ? .left : .right
            let old = matching(button, sender: sender, number: 0)
            if let old {
                if old.value.timestamp > event.timestamp { return false }
                if old.value.press.generation == clickDevices.withLock({ $0.generation }),
                   sample.number != 0 && sample.number == old.value.number {
                    return old.value.swallowed
                }
                presses[old.key] = nil
            }
            // Install the replacement token before retiring the old one. Frames can arrive
            // on another thread between callbacks, even though Quartz orders the button events.
            let swallow = observe(sample, button: button, phase: .down)
            if let old { endObservation(old.value) }
            return swallow
        case .leftMouseDragged, .leftMouseUp, .rightMouseDragged, .rightMouseUp:
            let button: CGMouseButton = type == .leftMouseDragged || type == .leftMouseUp ? .left : .right
            let number = released ? sample.number : 0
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
            return observe(sample, button: button, phase: .drag)
        default:
            return false
        }
    }

    private func observe(_ sample: MouseSample, button: CGMouseButton, phase: TrackpadPress.Phase) -> Bool {
        let event = sample.event, sender = sample.sender, number = sample.number
        guard dragPolicy.withLock({ $0.captureClicks }) else { return false }
        let devices = clickDevices.withLock { $0 }
        guard sender != 0, let device = devices.map[sender], let senders = devices.aliases[device] else {
            noteUnattributedButton(button)
            guard sender != 0 else { return false }
            if !devices.gap.devices.isEmpty, !devices.gap.excludedSenders.contains(sender), belongsToSystem(sample) {
                for id in devices.gap.devices {
                    nextPressID &+= 1
                    observeButtons(.unassigned(.init(device: id, button: button, id: nextPressID,
                        generation: devices.generation, eventUptime: Self.eventTime(event),
                        sender: sender, unassignedNumber: number)))
                }
            }
            return false
        }
        nextPressID &+= 1
        let time = Self.eventTime(event)
        let press = TrackpadPress(device: device, button: button, id: nextPressID, generation: devices.generation,
                                  downUptime: phase == .down ? time : nil, eventUptime: time, sender: sender,
                                  overlapsUnattributedButton: unattributedButtons.contains(button))
        let handled = handlePress(press, phase)
        let swallow = phase == .down && handled
        let key = ButtonPress(sender: sender, button: button)
        // Drop oldest disconnected ownership when its device never delivered a release.
        if presses.count >= 32, let oldest = presses.filter({ devices.map[$0.key.sender] == nil })
            .min(by: { $0.value.press.id < $1.value.press.id }) {
            end(oldest.key)
        }
        presses[key] = ObservedPress(press: press, number: number,
                                     senders: senders, timestamp: event.timestamp,
                                     captured: swallow)
        if button == .left, phase == .down, !swallow, number > 0, time != nil,
           !ownership.blockedUntilRelease, dragPolicy.withLock({ $0.enabled && $0.revision == policyRevision }),
           belongsToSystem(sample) {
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

    private func noteUnattributedButton(_ button: CGMouseButton) {
        if unattributedButtons.insert(button).inserted { scheduleReleaseProbeIfNeeded() }
    }

    private func reconcileUnattributedButtons() {
        // One device's up cannot clear another's hold. Also recover if a
        // mouse disappears without sending its up.
        for button in unattributedButtons where !hardwareButtonDown(button) {
            unattributedButtons.remove(button)
        }
    }

    private var needsReleaseProbe: Bool { ownership.blockedUntilRelease || !unattributedButtons.isEmpty }

    private func scheduleReleaseProbeIfNeeded() {
        guard needsReleaseProbe, eventThreadTap != nil, releaseProbe == nil else { return }
        releaseProbe = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 0.1, 0.1, 0, 0) { [weak self] _ in
            self?.reconcileBlockedButtonsOnEventThread()
        }
        if let releaseProbe { CFRunLoopAddTimer(CFRunLoopGetCurrent(), releaseProbe, CFRunLoopMode.commonModes) }
    }

    func reconcileBlockedButtonsOnEventThread() {
        reconcileUnattributedButtons()
        if ownership.blockedUntilRelease && (!dragPolicy.withLock({ $0.enabled }) || !hardwareButtonDown(.left)) {
            ownership.allButtonsUp()
        }
        if !needsReleaseProbe, let probe = releaseProbe {
            CFRunLoopTimerInvalidate(probe)
            releaseProbe = nil
        }
    }

    private static func eventTime(_ event: CGEvent) -> TimeInterval? {
        event.timestamp > 0 ? Double(event.timestamp) / 1_000_000_000 : nil
    }

    private func belongsToSystem(_ sample: MouseSample) -> Bool {
        let event = sample.event
        guard sample.tag == 0,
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
        if let owned = redrag, owned.press == press {
            // Balance a synthetic down even if the pointer left the Mac. Use
            // the reserved local up and do not offer a new drag in that case.
            endRedrag(mayResume: policyAllows(owned.tail) && dragPointerIsLocal())
            return
        }
        let now = uptime()
        guard let drag = ownership.candidate(for: press), NativeDragReleaseTracker.isTimely(since: requestedAt, at: now),
              eligible(drag),
              let record = presses[ButtonPress(sender: drag.sender, button: .left)], record.press == press, !record.captured, !record.interrupted,
              !interrupted, eventThreadTap?.isEnabled ?? true,
              hardwareButtonDown(.left)
        else { return }
        let up = makeDragReleaseEvent()
        let tag = releaseTag(press)
        if let up { Self.prepareRelease(up, number: drag.number, tag: tag) }
        let permitted = postAllowed()
        // A failed allocation still consumes an eligible claim. Position and flags must
        // describe the drop after any wait for the touch lock.
        _ = commitDragRelease(press) { [self] in
            guard permitted, NativeDragReleaseTracker.isTimely(since: requestedAt, at: uptime()), hardwareButtonDown(.left),
                  let up, let pointer = releasePointerState() else { return false }
            up.location = pointer.location
            up.flags = pointer.flags
            // A device notification may still be queued when the fingers lift.
            guard hardwareButtonDown(.left), !hardwareButtonDown(.right), dragPointerIsLocal(), eligible(drag)
            else { return false }
            let postedAt = uptime()
            guard NativeDragReleaseTracker.isTimely(since: requestedAt, at: postedAt) else { return false }
            up.timestamp = DispatchTime.now().uptimeNanoseconds
            ownership.submit(drag, up: up, tag: tag, at: postedAt)
            postRelease(up)
            return true
        }
    }

    private func eligible(_ drag: DragOwnership.Native) -> Bool {
        activeRevision == drag.revision && clickDevices.withLock { drag.stillAttributed(in: $0.routes) }
    }

    private static func prepareRelease(_ up: CGEvent, number: Int64, tag: Int64) {
        up.setIntegerValueField(.mouseEventNumber, value: number)
        up.setIntegerValueField(.mouseEventClickState, value: 1)
        up.setDoubleValueField(.mouseEventPressure, value: 0)
        up.setIntegerValueField(.eventSourceUserData, value: tag)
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

    private func handleTaggedRelease(_ sample: MouseSample) -> Bool {
        if let owned = redrag, let deadline = owned.confirmationDeadline,
           sample.tag == releaseTag(owned.press),
           sample.number == owned.tail.number {
            retireRedrag(owned, mayResume: owned.mayResume && uptime() <= deadline)
            return false
        }
        guard let pending = ownership.pending,
              sample.tag == pending.tag,
              sample.number == pending.drag.number else { return true }
        guard stillOwes(pending) else {
            ownership.discardSubmission()
            return true
        }
        settle(pending, with: sample.event, eligibleRevision: activeRevision)
        return false
    }

    private var activeRevision: UInt64? {
        dragPolicy.withLock { $0.captureClicks && $0.enabled ? $0.revision : nil }
    }

    private func stillOwes(_ pending: DragOwnership.Submission) -> Bool {
        let record = presses[ButtonPress(sender: pending.drag.sender, button: .left)]
        return ownership.stillOwes(pending, currentPress: record?.interrupted == false ? record?.press : nil,
                                   devices: clickDevices.withLock { $0.routes })
    }

    private func settle(_ pending: DragOwnership.Submission, with up: CGEvent, eligibleRevision: UInt64?) {
        let resume = ownership.settle(pending, at: uptime(), location: up.location, timestamp: up.timestamp,
                                      eligibleRevision: eligibleRevision, devices: clickDevices.withLock { $0.routes })
        let drag = pending.drag
        presses[ButtonPress(sender: drag.sender, button: .left)]?.earlyEnd = resume ? .resumeAllowed : .settled
        if resume { confirmDragRelease(drag.press) }
        else { _ = handlePress(drag.press, .up) }
    }

    private func accountForNativeEdge(_ type: CGEventType, _ sample: MouseSample, pending: DragOwnership.Submission,
                                      insertBefore: ((CGEvent) -> Void)?) {
        let event = sample.event
        switch pending.classify(type, sender: sample.sender, number: sample.number, timestamp: event.timestamp) {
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
    private func routeReleasedTail(_ type: CGEventType, _ sample: MouseSample, insertBefore: ((CGEvent) -> Void)?) -> Bool? {
        let event = sample.event, sender = sample.sender, number = sample.number
        let decision = ownership.routeTail(type, sender: sender, number: number, timestamp: event.timestamp,
                                           devices: clickDevices.withLock { $0.routes }, isSystem: { belongsToSystem(sample) },
                                           location: { event.location })
        let tail: DragOwnership.Tail
        switch decision {
        case .unrelated: return nil
        case .replaced(let press), .ended(let press):
            if let key = presses.first(where: { $0.value.press == press })?.key { end(key) }
            if case .replaced = decision { return nil }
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
              redragStillActive(next), !hardwareButtonDown(.right) else {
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
        let tag = releaseTag(next)
        down.setIntegerValueField(.eventSourceUserData, value: tag)
        Self.prepareRelease(up, number: number, tag: tag)
        up.location = event.location
        up.flags = event.flags
        guard dragPointerIsLocal(), policyAllows(tail, sender: sender), let claimed = ownership.claimTail(tail.press) else {
            ownership.abandonRestart()
            _ = handlePress(next, .up)
            return true
        }
        if let key = presses.first(where: { $0.value.press == tail.press })?.key { presses[key] = nil }
        redrag = Redrag(tail: claimed, press: next, reservedUp: up, startedAt: event.timestamp)
        startRedragProbe()
        insertBefore(down)  // CGEventTapPostEvent delivers this before the unmodified drag returned by the callback.
        return false
    }

    private func policyAllows(_ tail: DragOwnership.Tail, sender: UInt64? = nil) -> Bool {
        tail.permitsRestart(revision: activeRevision, devices: clickDevices.withLock { $0.routes }, sender: sender)
    }

    /// A natural up for this sequence can always finish our downstream press. A competing down
    /// must see the old up before it starts. The callback's proxy provides that ordering.
    private func routeRedrag(_ type: CGEventType, _ sample: MouseSample, insertBefore: ((CGEvent) -> Void)?) -> Bool? {
        guard var owned = redrag else { return nil }
        let event = sample.event, sender = sample.sender
        let knownNumber = sample.number == owned.tail.number && belongsToSystem(sample)
        // Some native releases omit the event number. The same system
        // sender, still assigned to this pad, can end the active child once.
        // It cannot authorize a new press or consume another device's up.
        let unnumberedUp = sample.number == 0 && type == .leftMouseUp &&
            owned.tail.ownsUnnumberedUp(sender: sender, devices: clickDevices.withLock { $0.routes }) &&
            belongsToSystem(sample)
        let same = unnumberedUp || (knownNumber && owned.tail.senders.contains(sender))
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
                                         eligibleRevision: activeRevision, devices: clickDevices.withLock { $0.routes })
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
        guard publishedTap.withLock({ $0 != nil }) else { return }
        let done = DispatchSemaphore(value: 0)
        enqueueOnEventThread { [self] in
            guard redrag != nil else { done.signal(); return }
            terminating = done
            endRedrag(mayResume: false)
        }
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
        observeButtons(.interrupted)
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
