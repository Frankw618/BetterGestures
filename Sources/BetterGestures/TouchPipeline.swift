import CoreGraphics
import Foundation
import GestureCore

/// Recognition and mode changes are ordered together; capturing a target, posting input and
/// notifying observers all happen outside that lock.
final class TouchPipeline: @unchecked Sendable {
    struct Settings: Sendable {
        var enabled = false
        var debug = false
        /// The key Settings window previews the same mapped gestures without posting their actions.
        var previewing = false
        var bindings: [Gesture: GestureAction] = [:]
        var excludedBundleIDs: Set<String> = []
        var tuning = RecognizerTuning()
        var frontmostPID: pid_t?
        var accessibilityTrusted = true
        var frontmostExcluded = false
        var optimizeThreeFingerDrag = false

        var gesturesEnabled: Bool { enabled && !frontmostExcluded }
        var capturesClicks: Bool { gesturesEnabled && accessibilityTrusted }
        var canOptimizeDrag: Bool { capturesClicks && optimizeThreeFingerDrag }
    }

    struct Event: Sendable, Identifiable, Equatable {
        let id: UInt64
        let date: Date
        let gesture: Gesture
        let action: GestureAction?
        var outcome: GestureOutcome
        var timing: GestureTiming

        var recognized: Bool { if case .rejected = outcome { false } else { true } }
        var sent: Bool { outcome.sentShortcut }

        var requestsHapticFeedback: Bool {
            guard let action else { return false }
            if case .tipTap(.twoAnchors, _) = gesture.kind {
                return outcome == .pending || outcome == .preview
            }
            guard sent else { return false }
            switch action {
            case .focusedShortcut, .commandClick: return true
            case .shortcut: return false
            }
        }
    }

    struct LiveSnapshot: Sendable {
        var frames: [UInt64: TouchFrame] = [:]
        var heldButtons: [UInt64: Set<CGMouseButton>] = [:]
        var tipTapOnlyPalmIDs: [UInt64: Int] = [:]
    }

    typealias CaptureAction = @Sendable (GestureAction, ActionContext, DispatchTime) -> ShortcutSender.Prepared
    typealias Work = @Sendable () -> Void

    private struct HeldButtons {
        var tokens: [CGMouseButton: UInt64] = [:]
        var awaitingReleaseConfirmation: UInt64?
        var lastProbe = -Double.infinity
    }

    private var heldButtons: [UInt64: HeldButtons] = [:]
    private var dragTracker = NativeDragReleaseTracker()
    private var resumeTracker = NativeDragResumeTracker()
    private var dragSurfaces: [UInt64: CGSize] = [:]
    private var dragReleaseHandler: (@Sendable (TrackpadPress) -> Void)?
    private let uptime: @Sendable () -> TimeInterval
    private let hardwareButtonDown: @Sendable (CGMouseButton) -> Bool
    private var nextID: UInt64 = 0
    func latestEventID() -> UInt64 { lock.withLock { nextID } }
    private let timerQueue = DispatchQueue(label: "dev.ozberk.BetterGestures.flush")

    private let lock = NSLock()
    private var liveDisplay: LiveFrameDelivery?
    // Mode changes, frames and scheduled tap delivery share one ordering.
    private var frames: [UInt64: TouchFrame] = [:]
    private var settings = Settings()
    private var drainingDevices = false
    // The Quartz sender lookup is published after the new touch listeners start.
    // During that interval an event from the old lookup cannot claim a new device.
    private var deviceGeneration: UInt64 = 0
    var clickDeviceGeneration: UInt64 { lock.withLock { deviceGeneration } }
    private let logger: DebugLogger
    private var debugFrames: DebugLogger.FrameSession?
    private let dispatcher: GestureActionDispatcher
    private var palmFilter = CornerPalmFilter()
    private var recognizer = GestureRecognizer(enabledGestures: [])
    private var tracksDoubleTaps = false
    private var awaitingLift: Set<UInt64> = []
    // Switching the key Settings window cancels shortcuts, but an already-started
    // native drag can cross that focus change, including on its very first mouse down.
    private var previewDragDevices: Set<UInt64> = []
    /// device clock → `systemUptime` offset; devices timestamp frames with their own clocks.
    private var clockOffsets: [UInt64: Double] = [:]
    private var scheduledDeadlines: [UInt64: Double] = [:]

    init(actionLifetime: DispatchTimeInterval = .milliseconds(500), logger: DebugLogger = DebugLogger(),
         captureAction: @escaping CaptureAction = ShortcutSender.capture,
         hardwareButtonDown: @escaping @Sendable (CGMouseButton) -> Bool = { CGEventSource.buttonState(.hidSystemState, button: $0) },
         uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.hardwareButtonDown = hardwareButtonDown
        self.uptime = uptime
        self.logger = logger
        dispatcher = GestureActionDispatcher(lifetime: actionLifetime, captureAction: captureAction, logger: logger)
    }

    func apply(_ newValue: Settings) {
        lock.lock()
        var finishRedrag: Work?
        defer { lock.unlock(); finishRedrag?() }
        let previewChanged = settings.previewing != newValue.previewing
        if settings.debug != newValue.debug { debugFrames = newValue.debug ? .init() : nil }
        let settingsBindingsChanged = settings.bindings != newValue.bindings
        let inputPolicyChanged = settings.gesturesEnabled != newValue.gesturesEnabled || settingsBindingsChanged ||
            settings.frontmostExcluded != newValue.frontmostExcluded ||
            settings.excludedBundleIDs != newValue.excludedBundleIDs ||
            settings.accessibilityTrusted != newValue.accessibilityTrusted
        let keepNativeDrag = settings.canOptimizeDrag && newValue.canOptimizeDrag && !inputPolicyChanged
        updateForegroundLocked(newValue.frontmostPID)
        if inputPolicyChanged || settings.canOptimizeDrag != newValue.canOptimizeDrag {
            dragTracker = NativeDragReleaseTracker()
            finishRedrag = resetRedragLocked()
            previewDragDevices.removeAll()
        }
        if inputPolicyChanged || previewChanged {
            if !keepNativeDrag { heldButtons.removeAll() }
            dispatcher.invalidateActions()
            scheduledDeadlines.removeAll()
            // Frames from a still-held contact must not start a fresh gesture in the new mode.
            let touching = Set(frames.compactMap { device, frame in frame.pressedTouches.isEmpty ? nil : device })
            if keepNativeDrag {
                previewDragDevices.formIntersection(touching)
                previewDragDevices.formUnion(touching.subtracting(awaitingLift).filter { frames[$0]?.builtIn == true })
            }
            awaitingLift = touching
            recognizer.reset(preservingContactsOn: previewDragDevices)
        }
        settings = newValue
        if settingsBindingsChanged {
            recognizer.enabledGestures = Set(newValue.bindings.keys)
            tracksDoubleTaps = !recognizer.enabledGestures.isDisjoint(with: Gesture.doubleTaps)
        }
        applyTuningLocked(newValue.tuning)
        if inputPolicyChanged || previewChanged { reloadLiveLocked() }
    }

    func updateTuning(_ tuning: RecognizerTuning) {
        lock.withLock { applyTuningLocked(tuning) }
    }

    private func applyTuningLocked(_ tuning: RecognizerTuning) {
        let windowChanged = recognizer.tuning.doubleTapWindow != tuning.doubleTapWindow
        recognizer.tuning = tuning
        if windowChanged { scheduleFlushes() }
    }

    /// Keep resting anchors for focused TipTaps. A lifted tap still waiting for its
    /// double-tap decision must not be reinterpreted in another foreground app.
    func updateFrontmostPID(_ pid: pid_t?) {
        lock.withLock { updateForegroundLocked(pid) }
    }

    private func updateForegroundLocked(_ pid: pid_t?) {
        if dispatcher.updateForeground(pid) {
            recognizer.discardPendingTaps()
            scheduledDeadlines.removeAll()
        }
    }

    /// Decisions and later delivery outcomes are published in order.
    func setEventHandler(_ handler: @escaping @Sendable (Event) -> Void) {
        dispatcher.setEventHandler(handler)
    }

    func setDragReleaseHandler(_ handler: @escaping @Sendable (TrackpadPress) -> Void) {
        lock.withLock { dragReleaseHandler = handler }
    }

    func setDragSurfaces(_ surfaces: [UInt64: CGSize]) {
        lock.withLock { dragSurfaces = surfaces }
    }

    /// A forwarded, nonzero movement still belongs to the drag that already ended.
    /// Only the event tap can issue this request and deliver the next logical press.
    func claimRedrag(_ released: TrackpadPress, _ next: TrackpadPress) -> Bool {
        lock.withLock {
            guard settings.canOptimizeDrag, !drainingDevices, next.generation == deviceGeneration,
                  !awaitingLift.contains(next.device), heldButtons[next.device]?.tokens.isEmpty != false,
                  resumeTracker.claim(released: released, next: next, at: uptime()) else { return false }
            heldButtons[next.device, default: HeldButtons()].tokens[.left] = next.id
            recognizer.physicalDrag(deviceID: next.device)
            refreshLiveLocked(on: next.device)
            return true
        }
    }

    func redragStillActive(_ press: TrackpadPress) -> Bool {
        lock.withLock {
            settings.canOptimizeDrag && !drainingDevices && resumeTracker.stillActive(press, at: uptime())
        }
    }

    private func resetRedragLocked() -> Work? {
        guard let active = resumeTracker.cancel(), let dragReleaseHandler else { return nil }
        return { dragReleaseHandler(active) }
    }

    /// The event tap owns the native mouse press. Check the touch stream again at the
    /// point where it posts the release, as either the fingers or the setting may have changed.
    func commitDragRelease(_ press: TrackpadPress, post: () -> Bool) -> Bool {
        lock.withLock {
            guard !drainingDevices, press.generation == deviceGeneration, settings.canOptimizeDrag,
                  heldButtons[press.device]?.tokens[.left] == press.id,
                  dragTracker.canRelease(press, at: uptime()) else { return false }
            dragTracker.invalidatePress()
            guard post() else { return false }
            heldButtons[press.device]?.awaitingReleaseConfirmation = press.id
            return true
        }
    }

    func confirmDragRelease(_ press: TrackpadPress) {
        lock.withLock {
            guard press.generation == deviceGeneration, heldButtons[press.device]?.tokens[.left] == press.id else { return }
            if settings.canOptimizeDrag { resumeTracker.confirmRelease(press) }
            clearHeldButton(press)
            // A fresh tap can use the same anchors without restarting their resting clock.
            if previewDragDevices.remove(press.device) != nil, awaitingLift.contains(press.device),
               let frame = frames[press.device], frame.pressedTouches.count <= 2 {
                awaitingLift.remove(press.device)
            }
        }
    }

    private func clearHeldButton(_ press: TrackpadPress) {
        guard heldButtons[press.device]?.tokens[press.button] == press.id else { return }
        heldButtons[press.device]?.tokens[press.button] = nil
        if press.button == .left { heldButtons[press.device]?.awaitingReleaseConfirmation = nil }
        if heldButtons[press.device]?.tokens.isEmpty == true { heldButtons[press.device] = nil }
        refreshLiveLocked(on: press.device)
    }

    /// A matching button-up can arrive after the last touch frame.
    func liveSnapshot() -> LiveSnapshot {
        lock.withLock { makeLiveSnapshotLocked() }
    }

    private func makeLiveSnapshotLocked() -> LiveSnapshot {
        let previewFrames = frames.mapValues { recognizer.tipTapFrame(for: $0) }
        var tipTapOnlyPalmIDs: [UInt64: Int] = [:]
        for (device, preview) in previewFrames where frames[device]?.ignoredPalmID == nil {
            tipTapOnlyPalmIDs[device] = preview.ignoredPalmID
        }
        return LiveSnapshot(frames: previewFrames, heldButtons: heldButtons.mapValues { Set($0.tokens.keys) },
                            tipTapOnlyPalmIDs: tipTapOnlyPalmIDs)
    }

    @MainActor
    func observeLive(_ receive: @escaping LiveFrameDelivery.Receiver) -> (UUID, LiveSnapshot) {
        lock.withLock {
            let initial = makeLiveSnapshotLocked()
            let display = LiveFrameDelivery(initial: initial, receive: receive) { [weak self] token in
                self?.deliverLive(token)
            }
            liveDisplay = display
            return (display.id, initial)
        }
    }

    @MainActor
    func stopObservingLive(_ token: UUID) {
        lock.withLock {
            if liveDisplay?.id == token { liveDisplay = nil }
        }
    }

    @MainActor
    private func deliverLive(_ token: UUID) {
        let delivery = lock.withLock {
            liveDisplay?.id == token ? liveDisplay?.take() : nil
        }
        if let (snapshot, receive) = delivery { receive(snapshot) }
    }

    private func refreshLiveLocked(on device: UInt64) {
        guard let liveDisplay else { return }
        let raw = frames[device]
        let visible = raw.map { recognizer.tipTapFrame(for: $0) }
        liveDisplay.update(device: device, frame: visible, tipTapOnlyPalm: raw?.ignoredPalmID == nil ? visible?.ignoredPalmID : nil,
                           buttons: heldButtons[device].map { Set($0.tokens.keys) })
    }

    private func reloadLiveLocked() {
        guard let liveDisplay else { return }
        liveDisplay.replace(with: makeLiveSnapshotLocked())
    }

    func latestFrames() -> [UInt64: TouchFrame] {
        lock.withLock { frames }
    }

    func handle(_ frame: TouchFrame) {
        prepare(frame)?()
    }

    /// The bridge orders this short state transition by frame arrival. It invokes returned work
    /// immediately on the same callback after dropping its ordering lock.
    func prepare(_ rawFrame: TouchFrame) -> Work? {
        let started = DispatchTime.now()
        lock.lock()
        defer {
            refreshLiveLocked(on: rawFrame.deviceID)
            lock.unlock()
        }
        guard !drainingDevices else { return nil }
        let buttonHeld = physicalButtonHeld(in: rawFrame)
        let (frame, transition) = palmFilter.process(rawFrame)
        frames[frame.deviceID] = frame
        let pressed = frame.pressedTouches.count

        if let debugFrames { logger.enqueue(rawFrame, in: debugFrames) }
        switch transition {
        case .confirmedSolitaryPalm(let palm):
            recognizer.discardSolitaryPalm(palm, on: frame.deviceID)
            awaitingLift.remove(frame.deviceID)
        case .previousContactsLifted:
            awaitingLift.remove(frame.deviceID)
        case .confirmedPreexistingPalm(let palm, let firstFinger):
            if !awaitingLift.contains(frame.deviceID) {
                recognizer.confirmPreexistingPalm(palm, firstFinger: firstFinger, on: frame.deviceID)
            }
        case .confirmedOverlappingPalm(let palm):
            if !awaitingLift.contains(frame.deviceID) {
                recognizer.discardOverlappingPalm(palm, on: frame.deviceID)
            }
        case .none: break
        }
        let waiting = awaitingLift.contains(frame.deviceID)
        let trackDrag = settings.canOptimizeDrag && rawFrame.builtIn && (!waiting || previewDragDevices.contains(frame.deviceID))
        var release: TrackpadPress?
        if trackDrag {
            let now = uptime()
            let size = dragSurfaces[frame.deviceID] ?? .zero
            let finishRedrag = resumeTracker.observe(frame, widthMM: size.width, heightMM: size.height, at: now)
            release = finishRedrag ?? dragTracker.observe(frame, at: now)
        }
        if waiting {
            if trackDrag { _ = recognizer.process(frame, physicalButtonHeld: true) }
            if pressed == 0 {
                awaitingLift.remove(frame.deviceID)
                previewDragDevices.remove(frame.deviceID)
            }
            if let release, let dragReleaseHandler { return { dragReleaseHandler(release) } }
            return nil
        }
        // A configuration with no double taps never needs a device clock offset.
        if tracksDoubleTaps, frame.timestamp.isFinite {
            clockOffsets[frame.deviceID] = ProcessInfo.processInfo.systemUptime - frame.timestamp
        }
        var results: [RecognitionEvent]
        if transition == .previousContactsLifted {
            // Every preceding ID left in the frame where the new solitary corner arrived.
            let lift = TouchFrame(timestamp: frame.timestamp, deviceID: frame.deviceID, touches: [])
            results = recognizer.process(lift, physicalButtonHeld: buttonHeld)
            results += recognizer.process(frame, physicalButtonHeld: buttonHeld)
        } else {
            results = recognizer.process(frame, physicalButtonHeld: buttonHeld)
        }
        let work = prepare(results, started: started)
        if tracksDoubleTaps { scheduleFlushes() }
        if let release, let dragReleaseHandler {
            return { dragReleaseHandler(release); work?() }
        }
        return work
    }

    /// Reconcile a missed release at a raw lift or fresh touchdown. A physical drag may
    /// continue while all fingertips briefly leave the sensor. Combined HID state can
    /// prove a button is up, but a down from another device cannot claim this gesture.
    private func physicalButtonHeld(in frame: TouchFrame) -> Bool {
        let device = frame.deviceID
        guard var held = heldButtons[device] else { return false }
        let previous = frames[device]
        let shouldProbe: Bool
        if frame.pressedTouches.isEmpty {
            shouldProbe = previous?.touches.contains(where: { $0.phase.isPressed }) == true
        } else {
            shouldProbe = frame.timestamp - held.lastProbe >= 0.1 && frame.pressedTouches.contains { touch in
                previous?.touches.contains(where: { $0.id == touch.id && $0.phase.isPressed }) != true
            }
        }
        if shouldProbe {
            held.lastProbe = frame.timestamp
            // Our HID post can clear the global button before the tagged release reaches the
            // session event tap. Keep the two anchors paused until delivery or a full lift.
            held.tokens = held.tokens.filter { button, id in
                if button == .left, id == resumeTracker.activePress?.id { return true }
                if button == .left, id == held.awaitingReleaseConfirmation, !frame.pressedTouches.isEmpty { return true }
                return hardwareButtonDown(button)
            }
            heldButtons[device] = held.tokens.isEmpty ? nil : held
        }
        return !held.tokens.isEmpty
    }

    func handlePress(_ press: TrackpadPress, _ phase: TrackpadPress.Phase) -> Bool {
        let started = DispatchTime.now()
        let (work, swallow): (Work?, Bool) = lock.withLock {
            guard !drainingDevices, press.generation == deviceGeneration else { return (nil, false) }
            let device = press.device
            if phase == .up {
                let orphan = resumeTracker.end(press)
                if settings.canOptimizeDrag { _ = dragTracker.observe(press, phase: phase, at: uptime()) }
                clearHeldButton(press)
                if let orphan, let dragReleaseHandler { return ({ dragReleaseHandler(orphan) }, false) }
                return (nil, false)
            }
            guard settings.capturesClicks else { return (nil, false) }
            let waiting = awaitingLift.contains(device)
            let trackDrag = settings.canOptimizeDrag && frames[device]?.builtIn == true
            if waiting && !(trackDrag && previewDragDevices.contains(device) && press.button == .left) { return (nil, false) }
            if trackDrag {
                if let release = dragTracker.observe(press, phase: phase, at: uptime()),
                   let dragReleaseHandler {
                    return ({ dragReleaseHandler(release) }, false)
                }
            }
            if phase == .drag, heldButtons[device]?.tokens[press.button] == press.id { return (nil, false) }
            if press.button == .left { heldButtons[device]?.awaitingReleaseConfirmation = nil }
            heldButtons[device, default: HeldButtons()].tokens[press.button] = press.id
            heldButtons[device]?.lastProbe = frames[device]?.timestamp ?? -.infinity
            defer { refreshLiveLocked(on: device) }
            if waiting { return (nil, false) }
            if phase == .drag {
                recognizer.physicalDrag(deviceID: device)
                return (nil, false)
            }
            let results = recognizer.click(deviceID: device)
            let work = prepare(results, started: started)
            guard case .recognized(let gesture)? = results.last, case .click = gesture.kind else { return (work, false) }
            if settings.canOptimizeDrag, press.button == .left, frames[device]?.builtIn == true { dragTracker.invalidatePress() }
            return (work, true)
        }
        work?()
        return swallow
    }

    /// Revoke old work before the bridge waits for outstanding window captures. A late callback
    /// from this group of devices must not start a new gesture while the bridge is draining.
    func beginDeviceDrain() {
        let finishRedrag = lock.withLock {
            drainingDevices = true
            dragTracker = NativeDragReleaseTracker()
            heldButtons.removeAll()
            dispatcher.invalidateActions()
            scheduledDeadlines.removeAll()
            frames.removeAll()
            reloadLiveLocked()
            return resetRedragLocked()
        }
        finishRedrag?()
    }

    /// when listening stops or devices are rescanned: fingers left "down" on a device that stopped
    /// sending frames shouldn't affect the next physical click.
    func reset() {
        lock.lock()
        let finishRedrag = resetRedragLocked()
        defer { lock.unlock(); finishRedrag?() }
        drainingDevices = false
        if settings.debug { debugFrames = .init() }
        dragTracker = NativeDragReleaseTracker()
        dragSurfaces.removeAll()
        deviceGeneration &+= 1
        resumeTracker = NativeDragResumeTracker()
        heldButtons.removeAll()
        dispatcher.invalidateActions()
        recognizer.reset()
        palmFilter = CornerPalmFilter()
        awaitingLift.removeAll()
        previewDragDevices.removeAll()
        clockOffsets = [:]
        scheduledDeadlines = [:]
        frames.removeAll()
        reloadLiveLocked()
    }

    /// if the second tap never comes the trackpad sends no frames; the pending single tap is
    /// released from here when its time is up.
    private func flushDue(on device: UInt64, deadline: Double) {
        let started = DispatchTime.now()
        let work: Work? = lock.withLock {
            guard scheduledDeadlines[device] == deadline, let offset = clockOffsets[device] else { return nil }
            scheduledDeadlines[device] = nil
            let results = recognizer.flush(deviceID: device, time: ProcessInfo.processInfo.systemUptime - offset)
            let work = prepare(results, started: started)
            scheduleFlushes()
            return work
        }
        work?()
    }

    /// call with `lock` held.
    private func scheduleFlushes() {
        for (device, deadline) in recognizer.pendingDeadlines() where scheduledDeadlines[device] != deadline {
            scheduledDeadlines[device] = deadline
            let wall = deadline + (clockOffsets[device] ?? 0)
            let delay = max(0, wall - ProcessInfo.processInfo.systemUptime) + 0.005
            timerQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.flushDue(on: device, deadline: deadline)
            }
        }
    }

    /// Called under the recognizer lock. Only scheduling and immutable decision data belong here.
    private func prepare(_ results: [RecognitionEvent], started: DispatchTime) -> Work? {
        guard !results.isEmpty else { return nil }
        let recognizedAt = DispatchTime.now()
        let date = Date()
        var captures: [Work] = []
        for result in results {
            nextID &+= 1
            let gesture: Gesture
            let outcome: GestureOutcome
            switch result {
            case .rejected(let rejected, let reason):
                gesture = rejected
                outcome = .rejected(reason)
            case .recognized(let recognized):
                gesture = recognized
                if settings.frontmostExcluded { outcome = .excludedApplication }
                else if !settings.enabled { outcome = .disabled }
                else if settings.previewing { outcome = .preview }
                else if !settings.accessibilityTrusted { outcome = .permissionDenied }
                else { outcome = .pending }
            }
            let event = Event(id: nextID, date: date, gesture: gesture, action: settings.bindings[gesture],
                              outcome: outcome, timing: GestureTiming(recognition: GestureTiming.elapsed(started, recognizedAt)))
            dispatcher.publish(event, debug: settings.debug)
            if outcome == .pending, let action = event.action {
                captures.append(dispatcher.reserve(event, action: action, recognizedAt: recognizedAt,
                                                   excludedBundleIDs: settings.excludedBundleIDs, debug: settings.debug))
            }
        }
        if captures.count <= 1 { return captures.first }
        return { [captures] in for capture in captures { capture() } }
    }

}
