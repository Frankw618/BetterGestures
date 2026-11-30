import Foundation
import GestureCore
import os

/// Reserves actions in recognition order. Window capture may overlap across devices;
/// only the sender waits for its own capture and deadline.
final class GestureActionDispatcher: Sendable {
    typealias Event = TouchPipeline.Event
    typealias Work = TouchPipeline.Work
    typealias CaptureAction = TouchPipeline.CaptureAction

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
    private static let log = Logger(subsystem: DebugLogger.subsystem, category: "gesture")
    private let eventHandler = OSAllocatedUnfairLock<(@Sendable (Event) -> Void)?>(initialState: nil)
    // Workers can check a queued action without acquiring the recognizer lock.
    private struct ActionState {
        var modeGeneration: UInt64 = 0
        var foregroundGeneration: UInt64 = 0
        var frontmostPID: pid_t?
    }
    private let actionState = OSAllocatedUnfairLock(initialState: ActionState())
    private let logger: DebugLogger

    init(lifetime: DispatchTimeInterval, captureAction: @escaping CaptureAction, logger: DebugLogger) {
        actionLifetime = lifetime
        self.captureAction = captureAction
        self.logger = logger
    }

    func invalidateActions() {
        actionState.withLock { $0.modeGeneration &+= 1 }
    }

    func updateForeground(_ pid: pid_t?) -> Bool {
        actionState.withLock { state in
            guard state.frontmostPID != pid else { return false }
            state.frontmostPID = pid
            state.foregroundGeneration &+= 1
            return true
        }
    }

    func setEventHandler(_ handler: @escaping @Sendable (Event) -> Void) {
        eventHandler.withLock { $0 = handler }
    }

    func reserve(_ event: Event, action: GestureAction, recognizedAt: DispatchTime,
                 excludedBundleIDs: Set<String>, debug: Bool) -> Work {
        let deadline = recognizedAt + actionLifetime
        let requiresOriginalForeground: Bool
        switch action {
        case .focusedShortcut: requiresOriginalForeground = false
        case .shortcut, .commandClick: requiresOriginalForeground = true
        }
        let original = actionState.withLock { $0 }
        let slot = ActionSlot()
        let awaitingReturn = OSAllocatedUnfairLock<(Event, DispatchTime)?>(initialState: nil)
        let context = ActionContext(excludedBundleIDs: excludedBundleIDs, frontmostPID: original.frontmostPID,
                                    requiresOriginalForeground: requiresOriginalForeground, closeCompletion: { [self] outcome in
            // The close monitor can finish before execute() returns. Queue behind this
            // dispatch so the final history row always carries its original timings.
            let finished = DispatchTime.now()
            actionQueue.async { [self] in
                guard let (posted, began) = awaitingReturn.withLock({ state in
                    defer { state = nil }
                    return state
                }) else { return }
                var completed = posted
                completed.outcome = outcome
                completed.timing.focusReturn = GestureTiming.elapsed(began, max(began, finished))
                publish(completed, debug: debug)
            }
        }) { [actionState] in
            actionState.withLock { live in
                live.modeGeneration == original.modeGeneration &&
                    (!requiresOriginalForeground || live.foregroundGeneration == original.foregroundGeneration)
            }
        }
        actionQueue.async { [self] in
            var completed = event
            let stopped = waitForAction(slot.ready, until: deadline, while: context.isCurrent)
            let captured = slot.state.withLock { $0 }
            let began = DispatchTime.now()
            if let start = captured.started { completed.timing.capture = GestureTiming.elapsed(start, captured.finished ?? began) }
            if let capturedAt = captured.finished {
                completed.timing.queue = GestureTiming.elapsed(capturedAt, began)
            }
            if let stopped { completed.outcome = stopped }
            else if began >= deadline { completed.outcome = .timedOut }
            else if !context.isCurrent() { completed.outcome = .cancelled }
            else if let execute = captured.execute {
                completed.outcome = execute()
                completed.timing.dispatch = GestureTiming.elapsed(began, .now())
            } else { completed.outcome = .timedOut }
            if completed.outcome == .pending {
                let dispatched = completed
                let posted = DispatchTime.now()
                awaitingReturn.withLock { $0 = (dispatched, posted) }
            } else {
                publish(completed, debug: debug)
            }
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
    func publish(_ event: Event, debug: Bool) {
        eventQueue.async { [self] in
            eventHandler.withLock { $0 }?(event)
            if event.outcome == .pending { return }
            if debug || event.recognized {
                func milliseconds(_ duration: TimeInterval?) -> String {
                    duration.map { String(format: "%.2fms", $0 * 1_000) } ?? "—"
                }
                let timing = event.timing
                let line = "[gesture] \(event.gesture.rawValue) → \(event.action?.text ?? "—") (\(event.outcome))" +
                    " capture=\(milliseconds(timing.capture)) queue=\(milliseconds(timing.queue))" +
                    " dispatch=\(milliseconds(timing.dispatch))" +
                    (timing.focusReturn.map { " return=\(milliseconds($0))" } ?? "")
                if debug { logger.enqueue(line) } else { Self.log.notice("\(line, privacy: .public)") }
            }
        }
    }
}
