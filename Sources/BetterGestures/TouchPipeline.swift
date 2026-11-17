import Foundation
import GestureCore
import os

/// Recognition and mode changes are ordered together; capturing a target, posting input and
/// notifying observers all happen outside that lock.
final class TouchPipeline: @unchecked Sendable {
    struct Settings: Sendable {
        var enabled = false
        var debug = false
        /// while the settings window is in front: gestures are recognized and reported but no shortcut
        /// is sent, and unmapped double taps are awaited too so they show up while trying them.
        var previewing = false
        var bindings: [Gesture: GestureAction] = [:]
        var excludedBundleIDs: Set<String> = []
        var tuning = RecognizerTuning()
        var frontmostPID: pid_t?
        var accessibilityTrusted = true
        var frontmostExcluded = false
    }

    struct Event: Sendable, Identifiable, Equatable {
        let id: UInt64
        let date: Date
        let gesture: Gesture
        let action: GestureAction?
        var outcome: GestureOutcome
        var timing: GestureTiming

        var recognized: Bool { if case .rejected = outcome { false } else { true } }
        var sent: Bool { outcome == .sent }
    }

    typealias CaptureAction = @Sendable (GestureAction, ActionContext, DispatchTime) -> ShortcutSender.Prepared
    typealias Work = @Sendable () -> Void

    /// The queue position is reserved before releasing the recognizer lock. Captures may finish
    /// out of order on different devices. Only dispatch waits for its own capture or deadline.
    private final class ActionSlot: Sendable {
        let ready = DispatchGroup()
        struct State {
            var started: DispatchTime?
            var finished: DispatchTime?
            var execute: ShortcutSender.Prepared?
        }
        let state = OSAllocatedUnfairLock(initialState: State())
        init() { ready.enter() }
    }

    private let captureAction: CaptureAction
    private let actionLifetime: DispatchTimeInterval
    private let actionQueue = DispatchQueue(label: "dev.ozberk.BetterGestures.shortcuts", qos: .userInteractive)
    private let eventQueue = DispatchQueue(label: "dev.ozberk.BetterGestures.events", qos: .userInitiated)
    private var nextID: UInt64 = 0
    func latestEventID() -> UInt64 { lock.withLock { nextID } }
    private static let log = Logger(subsystem: DebugLogger.subsystem, category: "gesture")
    private let frames = OSAllocatedUnfairLock(initialState: [UInt64: TouchFrame]())
    private let fingers = OSAllocatedUnfairLock(initialState: FingerState())
    private let eventHandler = OSAllocatedUnfairLock<(@Sendable (Event) -> Void)?>(initialState: nil)
    private let timerQueue = DispatchQueue(label: "dev.ozberk.BetterGestures.flush")

    private let lock = NSLock()
    // Mode changes, frames and scheduled tap delivery share one ordering.
    private var settings = Settings()
    private var drainingDevices = false
    // Workers can check a queued action without acquiring the recognizer lock.
    private struct ActionState {
        var modeGeneration: UInt64 = 0
        var foregroundGeneration: UInt64 = 0
        var frontmostPID: pid_t?
    }
    private let actionState = OSAllocatedUnfairLock(initialState: ActionState())
    private let logger = DebugLogger()
    private var recognizer = GestureRecognizer()
    private var awaitingLift: Set<UInt64> = []
    /// device clock → `systemUptime` offset; devices timestamp frames with their own clocks.
    private var clockOffsets: [UInt64: Double] = [:]
    private var scheduledDeadlines: [UInt64: Double] = [:]

    init(actionLifetime: DispatchTimeInterval = .milliseconds(500), captureAction: @escaping CaptureAction = ShortcutSender.capture) {
        self.actionLifetime = actionLifetime
        self.captureAction = captureAction
    }

    func apply(_ newValue: Settings) {
        lock.lock()
        defer { lock.unlock() }
        let modeChanged = settings.previewing != newValue.previewing || settings.enabled != newValue.enabled
        let policyChanged = modeChanged || settings.bindings != newValue.bindings ||
            settings.excludedBundleIDs != newValue.excludedBundleIDs ||
            settings.accessibilityTrusted != newValue.accessibilityTrusted
        updateForegroundLocked(newValue.frontmostPID)
        if policyChanged {
            invalidateActions()
            recognizer.reset()
            scheduledDeadlines.removeAll()
            // Frames from a still-held contact must not start a fresh gesture in the new mode.
            awaitingLift = fingers.withLock { Set($0.counts.filter { $0.value > 0 }.keys) }
        }
        let windowChanged = settings.tuning.doubleTapWindow != newValue.tuning.doubleTapWindow
        settings = newValue
        recognizer.tuning = newValue.tuning
        // Outside preview, only mapped double taps should delay a single tap.
        let doubles = Set(Gesture.doubleTaps)
        recognizer.awaitedDoubleTaps = newValue.previewing ? doubles : doubles.intersection(newValue.bindings.keys)
        if windowChanged { scheduleFlushes() }
    }

    private func invalidateActions() {
        actionState.withLock { $0.modeGeneration &+= 1 }
    }

    /// Keep resting anchors for focused TipTaps. A lifted tap still waiting for its
    /// double-tap decision must not be reinterpreted in another foreground app.
    func updateFrontmostPID(_ pid: pid_t?) {
        lock.withLock { updateForegroundLocked(pid) }
    }

    private func updateForegroundLocked(_ pid: pid_t?) {
        let changed = actionState.withLock { state in
            guard state.frontmostPID != pid else { return false }
            state.frontmostPID = pid
            state.foregroundGeneration &+= 1
            return true
        }
        if changed {
            recognizer.discardPendingTaps()
            scheduledDeadlines.removeAll()
        }
    }

    /// gesture decisions go to this closure (on the touch side's thread).
    func setEventHandler(_ handler: @escaping @Sendable (Event) -> Void) {
        eventHandler.withLock { $0 = handler }
    }

    /// latest frame of each device, for the live view.
    func latestFrames() -> [UInt64: TouchFrame] {
        frames.withLock { $0 }
    }

    /// pressed (`making`/`touching`) fingers on each trackpad; read by the event filter.
    struct FingerState: Sendable {
        var counts: [UInt64: Int] = [:]
        var maxCount: Int { counts.values.max() ?? 0 }

        /// The most recent touch reached three fingers on a single, unambiguous trackpad.
        /// Keep this through lift and momentum, even if no scroll event arrived before lift.
        private(set) var threeFingerDevice: UInt64?
        var touchHadThreeFingers: Bool { threeFingerDevice != nil }
        private(set) var threeFingerEpoch = 0
        private(set) var liftedAt: UInt64?

        mutating func update(device: UInt64, pressed: Int) {
            let previous = counts[device] ?? 0
            if pressed > 0 { counts[device] = pressed } else { counts[device] = nil }

            if counts.count > 1 || (previous == 0 && pressed > 0) {
                // Sender metadata may be missing. Avoid guessing while both pads have contacts.
                threeFingerDevice = nil
                liftedAt = nil
            }
            if counts.count == 1, pressed >= 3, previous < 3 || !touchHadThreeFingers {
                threeFingerEpoch += 1
                threeFingerDevice = device
            }
            if touchHadThreeFingers, previous > 0, counts.isEmpty {
                // Compare callback receipt times on the host, independently of device/event timestamps.
                liftedAt = DispatchTime.now().uptimeNanoseconds
            }
        }

        mutating func reset() {
            counts.removeAll()
            threeFingerDevice = nil
            liftedAt = nil
            // Epochs stay unique across rescans and changes to the scroll-blocking preference.
        }
    }

    func fingerState() -> FingerState {
        fingers.withLock { $0 }
    }

    func handle(_ frame: TouchFrame) {
        prepare(frame)?()
    }

    /// The bridge orders this short state transition by frame arrival. It invokes returned work
    /// immediately on the same callback after dropping its ordering lock.
    func prepare(_ frame: TouchFrame) -> Work? {
        let started = DispatchTime.now()
        lock.lock()
        defer { lock.unlock() }
        guard !drainingDevices else { return nil }
        frames.withLock { $0[frame.deviceID] = frame }
        let pressed = frame.pressedTouches.count
        fingers.withLock { $0.update(device: frame.deviceID, pressed: pressed) }

        if settings.debug { logger.enqueue(frame) }
        if awaitingLift.contains(frame.deviceID) {
            if pressed == 0 { awaitingLift.remove(frame.deviceID) }
            return nil
        }
        clockOffsets[frame.deviceID] = ProcessInfo.processInfo.systemUptime - frame.timestamp
        let results = recognizer.process(frame)
        let work = prepare(results, started: started)
        scheduleFlushes()
        return work
    }

    func click(deviceID: UInt64) -> Bool {
        let started = DispatchTime.now()
        let (work, swallow): (Work?, Bool) = lock.withLock {
            guard !drainingDevices else { return (nil, false) }
            let results = recognizer.click(deviceID: deviceID)
            let work = prepare(results, started: started)
            guard case .recognized(let gesture)? = results.last else { return (work, false) }
            return (work, settings.enabled && (settings.previewing || settings.bindings[gesture] != nil))
        }
        work?()
        return swallow
    }

    /// Revoke old work before the bridge waits for outstanding window captures. A late callback
    /// from this group of devices must not start a new gesture while the bridge is draining.
    func beginDeviceDrain() {
        lock.withLock {
            drainingDevices = true
            invalidateActions()
            scheduledDeadlines.removeAll()
            fingers.withLock { $0.reset() }
        }
    }

    /// when listening stops or devices are rescanned: fingers left "down" on a device that stopped
    /// sending frames shouldn't fool the scroll and click filter.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        drainingDevices = false
        invalidateActions()
        recognizer.reset()
        awaitingLift.removeAll()
        clockOffsets = [:]
        scheduledDeadlines = [:]
        frames.withLock { $0 = [:] }
        fingers.withLock { $0.reset() }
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

    private static func elapsed(_ start: DispatchTime, _ end: DispatchTime) -> TimeInterval {
        Double(end.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000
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
                if settings.previewing { outcome = .preview }
                else if settings.frontmostExcluded { outcome = .excludedApplication }
                else if !settings.enabled { outcome = .disabled }
                else if settings.bindings[gesture] == nil { outcome = .unmapped }
                else if !settings.accessibilityTrusted { outcome = .permissionDenied }
                else { outcome = .pending }
            }
            let event = Event(id: nextID, date: date, gesture: gesture, action: settings.bindings[gesture],
                              outcome: outcome, timing: GestureTiming(recognition: Self.elapsed(started, recognizedAt)))
            publish(event, debug: settings.debug)
            if outcome == .pending, let action = event.action {
                captures.append(reserve(event, action: action, deadline: recognizedAt + actionLifetime))
            }
        }
        if captures.count <= 1 { return captures.first }
        return { [captures] in for capture in captures { capture() } }
    }

    private func reserve(_ event: Event, action: GestureAction, deadline: DispatchTime) -> Work {
        let requiresOriginalForeground: Bool
        switch action {
        case .focusedShortcut: requiresOriginalForeground = false
        case .shortcut, .commandClick: requiresOriginalForeground = true
        }
        let original = actionState.withLock { $0 }
        let context = ActionContext(excludedBundleIDs: settings.excludedBundleIDs, frontmostPID: original.frontmostPID,
                                    requiresOriginalForeground: requiresOriginalForeground) { [actionState] in
            actionState.withLock { live in
                live.modeGeneration == original.modeGeneration &&
                    (!requiresOriginalForeground || live.foregroundGeneration == original.foregroundGeneration)
            }
        }
        let slot = ActionSlot()
        let debug = settings.debug
        actionQueue.async { [self] in
            var completed = event
            let ready = slot.ready.wait(timeout: deadline) == .success
            let captured = slot.state.withLock { $0 }
            let began = DispatchTime.now()
            if let start = captured.started { completed.timing.capture = Self.elapsed(start, captured.finished ?? began) }
            if ready, let execute = captured.execute, let capturedAt = captured.finished {
                completed.timing.queue = Self.elapsed(capturedAt, began)
                if began >= deadline { completed.outcome = .timedOut }
                else if !context.isCurrent() { completed.outcome = .cancelled }
                else {
                    completed.outcome = execute()
                    completed.timing.dispatch = Self.elapsed(began, .now())
                }
            } else { completed.outcome = .timedOut }
            publish(completed, debug: debug)
        }
        return { [captureAction] in
            let start = DispatchTime.now()
            let prepared: ShortcutSender.Prepared
            if start >= deadline { prepared = { .timedOut } }
            else if !context.isCurrent() { prepared = { .cancelled } }
            else {
                slot.state.withLock { $0.started = start }
                prepared = captureAction(action, context, deadline)
            }
            slot.state.withLock {
                $0.finished = .now()
                $0.execute = prepared
            }
            slot.ready.leave()
        }
    }

    /// Preserve pending → terminal order without running observers or formatting log text in the input callback.
    private func publish(_ event: Event, debug: Bool) {
        eventQueue.async { [self] in
            eventHandler.withLock { $0 }?(event)
            if event.outcome == .pending { return }
            if debug || event.recognized {
                let line = "[gesture] \(event.gesture.rawValue) → \(event.action?.text ?? "—") (\(event.outcome))"
                if debug { logger.enqueue(line) } else { Self.log.notice("\(line, privacy: .public)") }
            }
        }
    }
}
