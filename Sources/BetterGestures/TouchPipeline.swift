import Foundation
import GestureCore
import os

/// the touch side: reads settings under a lock, processes the frame, acts on gesture decisions.
/// `handle` is called serially by the bridge; the double-tap timer runs on its own queue, so the
/// recognizer and logger are guarded by `lock`.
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
    }

    /// a gesture decision passed to the ui.
    struct Event: Sendable {
        var gesture: Gesture
        var recognized: Bool
        /// the shortcut sent (or to be sent) if recognized, the reason if rejected.
        var detail: String
        var sent: Bool
    }

    private static let log = Logger(subsystem: DebugLogger.subsystem, category: "gesture")
    private let frames = OSAllocatedUnfairLock(initialState: [UInt64: TouchFrame]())
    private let fingers = OSAllocatedUnfairLock(initialState: FingerState())
    private let eventHandler = OSAllocatedUnfairLock<(@Sendable (Event) -> Void)?>(initialState: nil)
    private let timerQueue = DispatchQueue(label: "dev.ozberk.BetterGestures.flush")

    private let lock = NSLock()
    // Mode changes, frames and scheduled tap delivery share one ordering.
    private var settings = Settings()
    private let logger = DebugLogger()
    private var recognizer = GestureRecognizer()
    private var awaitingLift: Set<UInt64> = []
    /// device clock → `systemUptime` offset; devices timestamp frames with their own clocks.
    private var clockOffsets: [UInt64: Double] = [:]
    private var scheduledDeadlines: [UInt64: Double] = [:]

    func apply(_ newValue: Settings) {
        lock.lock()
        defer { lock.unlock() }
        if settings.previewing != newValue.previewing || settings.enabled != newValue.enabled {
            recognizer.reset()
            scheduledDeadlines.removeAll()
            // Frames from a still-held contact must not start a fresh gesture in the new mode.
            awaitingLift = fingers.withLock { Set($0.counts.filter { $0.value > 0 }.keys) }
        }
        settings = newValue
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
        /// goes up every time the first finger lands on an otherwise empty set of trackpads, to tell
        /// events of one touch (including lift-off and momentum after it) from the next touch.
        var touchEpoch = 0

        var maxCount: Int { counts.values.max() ?? 0 }
    }

    func fingerState() -> FingerState {
        fingers.withLock { $0 }
    }

    func handle(_ frame: TouchFrame) {
        lock.lock()
        defer { lock.unlock() }
        frames.withLock { $0[frame.deviceID] = frame }
        let pressed = frame.touches.count { $0.phase == .making || $0.phase == .touching }
        fingers.withLock { state in
            if state.maxCount == 0, pressed > 0 { state.touchEpoch += 1 }
            state.counts[frame.deviceID] = pressed
        }

        if settings.debug { logger.log(frame) }
        if awaitingLift.contains(frame.deviceID) {
            if pressed == 0 { awaitingLift.remove(frame.deviceID) }
            return
        }
        clockOffsets[frame.deviceID] = ProcessInfo.processInfo.systemUptime - frame.timestamp
        configure(settings)
        deliver(recognizer.process(frame), settings)
        scheduleFlushes()
    }

    /// trackpad was clicked (from the event filter's thread). true if the click was recognized as a
    /// gesture and its shortcut sent, or shown in the settings window: the click should be swallowed.
    func click() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let results = recognizer.click()
        deliver(results, settings)
        guard case .recognized(let gesture)? = results.last else { return false }
        return settings.enabled && (settings.previewing || settings.bindings[gesture] != nil)
    }

    /// when listening stops or devices are rescanned: fingers left "down" on a device that stopped
    /// sending frames shouldn't fool the scroll and click filter.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        recognizer.reset()
        awaitingLift.removeAll()
        clockOffsets = [:]
        scheduledDeadlines = [:]
        frames.withLock { $0 = [:] }
        fingers.withLock { $0.counts = [:] }
    }

    /// if the second tap never comes the trackpad sends no frames; the pending single tap is
    /// released from here when its time is up.
    private func flushDue(on device: UInt64, deadline: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard scheduledDeadlines[device] == deadline, let offset = clockOffsets[device] else { return }
        scheduledDeadlines[device] = nil
        configure(settings)
        deliver(recognizer.flush(deviceID: device, time: ProcessInfo.processInfo.systemUptime - offset), settings)
        scheduleFlushes()
    }

    /// call with `lock` held.
    private func configure(_ current: Settings) {
        if recognizer.tuning != current.tuning { recognizer.tuning = current.tuning }
        // waiting for an unmapped double tap would just delay a mapped single tap.
        let doubles: Set<Gesture> = [.threeFingerDoubleTap, .fourFingerDoubleTap, .fiveFingerDoubleTap]
        let awaited = current.previewing ? doubles : doubles.intersection(current.bindings.keys)
        if recognizer.awaitedDoubleTaps != awaited { recognizer.awaitedDoubleTaps = awaited }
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

    /// call with `lock` held.
    private func deliver(_ results: [RecognitionEvent], _ current: Settings) {
        for result in results {
            switch result {
            case .recognized(let gesture):
                dispatch(gesture, current)
            case .rejected(let gesture, let reason):
                let event = Event(gesture: gesture, recognized: false, detail: reason.text, sent: false)
                if current.debug { logger.emit("[gesture] \(gesture.rawValue) rejected: \(reason.text)") }
                eventHandler.withLock { $0 }?(event)
            }
        }
    }

    private func dispatch(_ gesture: Gesture, _ current: Settings) {
        let action = current.bindings[gesture]
        let report: @Sendable (Bool) -> Void = { [self] sent in
            let detail = action?.text ?? String(localized: "eşleme yok")
            let event = Event(gesture: gesture, recognized: true, detail: detail, sent: sent)
            let line = "[gesture] \(gesture.rawValue) → \(detail)" + (sent || action == nil ? "" : " (not sent)")
            if current.debug { logger.emit(line) } else { Self.log.notice("\(line, privacy: .public)") }
            eventHandler.withLock { $0 }?(event)
        }
        guard current.enabled, !current.previewing, let action else {
            report(false)
            return
        }
        switch action {
        case .shortcut(let shortcut):
            ShortcutSender.send(shortcut)
            report(true)
        case .focusedShortcut(let shortcut):
            ShortcutSender.sendToWindowUnderPointer(shortcut, excludedBundleIDs: current.excludedBundleIDs,
                                                    completion: report)
        case .commandClick:
            ShortcutSender.commandClick(completion: report)
        }
    }
}
