import Foundation
import GestureCore
import os

/// A gesture retires the dwell that preceded it at recognition, before
/// either the main thread or a window lookup can delay the request.
final class HoverPriority: Sendable {
    private struct State {
        var revision: UInt64 = 0
        var lastAction: UInt64 = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let actions = DispatchGroup()

    var current: UInt64 { state.withLock { $0.revision } }

    // Quartz timestamps and DispatchTime uptime are both boot-relative
    // nanoseconds. Use the event time even if AppKit delivers it much later.
    func revision(forMotionAt timestamp: UInt64) -> UInt64? {
        state.withLock { timestamp > $0.lastAction ? $0.revision : nil }
    }

    func beginAction(at time: DispatchTime) {
        actions.enter()
        state.withLock {
            $0.revision &+= 1
            $0.lastAction = max($0.lastAction, time.uptimeNanoseconds)
        }
    }

    func endAction() { actions.leave() }

    // A newer movement can wait behind a gesture without consuming its own
    // window lookup budget or holding a worker thread. Never retarget it.
    func schedule(_ context: ActionContext, on worker: DispatchQueue,
                  perform: @escaping @Sendable (DispatchCheck) -> Void) {
        actions.notify(queue: worker) {
            guard context.isCurrent() else { return }
            perform(DispatchCheck(context, .now() + .milliseconds(250)))
        }
    }
}

/// Reserves actions in recognition order. Window capture may overlap across devices;
/// only the sender waits for its own capture and deadline.
final class GestureActionDispatcher: Sendable {
    static let defaultActionLifetime: DispatchTimeInterval = .milliseconds(500)
    private static let overviewLifetime: DispatchTimeInterval = .milliseconds(85)
    private static let snapshotLifetime: DispatchTimeInterval = .milliseconds(500)
    typealias CaptureAction = ShortcutSender.Capture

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

    private let sender: ShortcutSender
    private let actionLifetime: DispatchTimeInterval
    private let actionQueue = DispatchQueue(label: "dev.ozberk.BetterGestures.shortcuts", qos: .userInteractive)
    private let eventQueue = DispatchQueue(label: "dev.ozberk.BetterGestures.events", qos: .userInitiated)
    private static let log = Logger(subsystem: DebugLogger.subsystem, category: "gesture")
    private let eventHandler = OSAllocatedUnfairLock<(@Sendable (GestureEvent) -> Void)?>(initialState: nil)
    // Workers can check a queued action without acquiring the recognizer lock.
    private struct ActionState {
        var modeGeneration: UInt64 = 0
        var focusedGeneration: UInt64 = 0
        var directGeneration: UInt64 = 0
        var foregroundGeneration: UInt64 = 0
        var frontmostPID: pid_t?
        var lastDirectEventID: UInt64?
        var restoreFocusAfterClose = true
        var closeGeneration: UInt64 = 0
    }
    private let actionState = OSAllocatedUnfairLock(initialState: ActionState())
    let hoverPriority = HoverPriority()
    private let overviewSlots = DispatchSemaphore(value: 2)
    private let logger: DebugLogger

    convenience init(lifetime: DispatchTimeInterval, captureAction: @escaping CaptureAction, logger: DebugLogger) {
        self.init(lifetime: lifetime, sender: ShortcutSender(prepare: captureAction, invalidate: {}), logger: logger)
    }

    init(lifetime: DispatchTimeInterval, sender: ShortcutSender, logger: DebugLogger) {
        actionLifetime = lifetime
        self.sender = sender
        self.logger = logger
    }

    func invalidateActions(_ reason: ShortcutSender.Invalidation = .all) {
        actionState.withLock {
            $0.modeGeneration &+= 1
            // A focused shortcut can await the same device transfer as Hover.
            // Clicks and native overview entries still expire on either change.
            if reason != .hoverTransfer { $0.focusedGeneration &+= 1 }
            // A pointer-only crossing invalidates window targets and pending
            // focus returns, but a plain chord still has the same keyboard.
            if reason != .pointerOnly && reason != .hoverTransfer { $0.directGeneration &+= 1 }
        }
        sender.cancelRemote?(reason)
        sender.invalidate()
    }

    func updateForeground(_ pid: pid_t?) {
        actionState.withLock { state in
            guard state.frontmostPID != pid else { return }
            state.frontmostPID = pid
            state.foregroundGeneration &+= 1
        }
    }

    /// Turning off automatic return retires an in-flight return and any
    /// inherited tab sequence, without resetting unrelated gestures.
    func updateCloseReturn(_ enabled: Bool) {
        let retired = actionState.withLock { state in
            guard enabled != state.restoreFocusAfterClose else { return false }
            state.restoreFocusAfterClose = enabled
            if !enabled { state.closeGeneration &+= 1 }
            return !enabled
        }
        if retired { sender.invalidate() }
    }

    func setEventHandler(_ handler: @escaping @Sendable (GestureEvent) -> Void) {
        eventHandler.withLock { $0 = handler }
    }

    typealias CaptureOverview = @Sendable (OverviewSwipe, DispatchCheck, CloseWindowEnvironment.InputStamp) -> ShortcutSender.Prepared?
    enum OverviewRead: Sendable {
        case exit
        case ready(CaptureOverview)
    }
    typealias PreflightOverview = @Sendable (DispatchCheck) -> OverviewRead?

    /// One read-only opportunity per device/contact sequence. The bridge can
    /// finish a later frame first. Never wait for this work on the action queue.
    final class OverviewPreparation: Sendable {
        private struct State {
            var open = true
            var result: OverviewRead?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        private let check: DispatchCheck
        private let slots: DispatchSemaphore

        init(started: DispatchTime, excluded: Set<String>, foreground: pid_t?, slots: DispatchSemaphore,
             current: @escaping @Sendable () -> Bool) {
            self.slots = slots
            let context = ActionContext(excludedBundleIDs: excluded, frontmostPID: foreground,
                                        requiresOriginalForeground: true, recognizedAt: started) { [state] in
                state.withLock { $0.open } && current()
            }
            check = DispatchCheck(context, started + GestureActionDispatcher.overviewLifetime)
        }

        func read(_ preflight: PreflightOverview) {
            // Saturation costs a missed optimization, never a queued or delayed gesture.
            guard slots.wait(timeout: .now()) == .success else { return }
            defer { slots.signal() }
            guard check.current(), let result = preflight(check), check.current() else { return }
            state.withLock { if $0.open { $0.result = result } }
        }

        func take(at time: DispatchTime = .now()) -> OverviewRead? {
            // I/O still expires after 85 ms. A completed stack can help a
            // slower start because the live hit and covering prefix are
            // checked again and no activation authority is carried forward.
            let current = check.context.isCurrent() && time < check.context.recognizedAt + GestureActionDispatcher.snapshotLifetime
            return state.withLock { state in
                state.open = false
                defer { state.result = nil }
                // Only window snapshots expire. Seeing an open overview rules
                // out activation until lift, even if the fingers pause first.
                if case .exit = state.result { return .exit }
                return current ? state.result : nil
            }
        }

        func cancel() { state.withLock { $0 = State(open: false) } }
    }

    func prepareOverview(started: DispatchTime, excluded: Set<String>) -> OverviewPreparation {
        let original = actionState.withLock { $0 }
        return OverviewPreparation(started: started, excluded: excluded, foreground: original.frontmostPID,
                                   slots: overviewSlots) { [actionState] in
            actionState.withLock {
                $0.modeGeneration == original.modeGeneration && $0.foregroundGeneration == original.foregroundGeneration
            }
        }
    }

    /// A native overview has no key to send, haptic or return job. Serialize
    /// its one focus request with shortcuts, but never replay a late entry.
    func reserveOverview(_ entry: OverviewSwipeTracker.Entry, started: DispatchTime, excluded: Set<String>,
                         capture: @escaping CaptureOverview) -> @Sendable () -> Void {
        hoverPriority.beginAction(at: started)
        let original = actionState.withLock { $0 }
        // Input can change while the touch bridge hands off the capture.
        let input = CloseWindowEnvironment.inputStamp()
        let context = ActionContext(excludedBundleIDs: excluded, frontmostPID: original.frontmostPID,
                                    requiresOriginalForeground: false, recognizedAt: started) { [actionState] in
            entry.isCurrent && actionState.withLock { $0.modeGeneration == original.modeGeneration }
        }
        // The short swipe budget includes a cold AX connection. The live
        // overview check and the finger lift can each end it earlier.
        let check = DispatchCheck(context, started + Self.overviewLifetime)
        let slot = ActionSlot()
        actionQueue.async { [actionState, hoverPriority] in
            defer { hoverPriority.endAction() }
            guard waitForAction(slot.ready, until: check.deadline, while: context.isCurrent) == nil,
                  actionState.withLock({ $0.foregroundGeneration == original.foregroundGeneration }),
                  check.current(), let execute = slot.state.withLock({ $0.execute }) else { return }
            _ = execute()
        }
        return {
            defer { slot.ready.leave() }
            guard check.current() else { return }
            let perform = capture(entry.swipe, check, input)
            slot.state.withLock { $0.execute = perform }
        }
    }

    func reserve(_ event: GestureEvent, action: GestureAction, recognizedAt: DispatchTime,
                 excludedBundleIDs: Set<String>, debug: Bool,
                 canCommandClick: (@Sendable () -> Bool)? = nil) -> @Sendable () -> Void {
        // Keep chords in recognition order. Only pointer actions have a target that expires.
        let direct = if case .shortcut = action { true } else { false }
        if !direct { hoverPriority.beginAction(at: recognizedAt) }
        let deadline = direct ? DispatchTime.distantFuture : recognizedAt + actionLifetime
        let requiresOriginalForeground = action == .commandClick
        let original = actionState.withLock { $0 }
        let slot = ActionSlot()
        let trace = debug ? RouteTrace(start: recognizedAt) : nil
        let awaitingReturn: OSAllocatedUnfairLock<(GestureEvent, DispatchTime)?>?
        let completion: (@Sendable (GestureOutcome) -> Void)?
        let closeID = original.restoreFocusAfterClose && action.isPointerClose ? event.id : nil
        if closeID != nil {
            let pending = OSAllocatedUnfairLock<(GestureEvent, DispatchTime)?>(initialState: nil)
            awaitingReturn = pending
            completion = { [self] outcome in
                // The close monitor can finish before execute() returns. Queue behind this
                // dispatch so the final history row always carries its original timings.
                let finished = DispatchTime.now()
                trace?.mark("return.end")
                actionQueue.async { [self] in
                    guard let (posted, began) = pending.withLock({ state in
                        defer { state = nil }
                        return state
                    }) else { return }
                    var completed = posted
                    completed.outcome = outcome
                    completed.timing.focusReturn = GestureTiming.elapsed(began, max(began, finished))
                    publish(completed, debug: debug, trace: trace, stage: .restore)
                }
            }
        } else {
            awaitingReturn = nil
            completion = nil
        }
        let context = ActionContext(excludedBundleIDs: direct ? [] : excludedBundleIDs,
                                    frontmostPID: direct ? nil : original.frontmostPID,
                                    requiresOriginalForeground: requiresOriginalForeground, recognizedAt: recognizedAt,
                                    trace: trace, canCommandClick: canCommandClick, returnEnabled: { [actionState] in
                                        closeID != nil && actionState.withLock { $0.closeGeneration == original.closeGeneration }
                                    },
                                    closeCompletion: completion) { [actionState] in
            actionState.withLock { live in
                if direct { return live.directGeneration == original.directGeneration }
                if let closeID, let directID = live.lastDirectEventID, closeID < directID { return false }
                if requiresOriginalForeground {
                    return live.modeGeneration == original.modeGeneration &&
                        live.foregroundGeneration == original.foregroundGeneration
                }
                return live.focusedGeneration == original.focusedGeneration
            }
        }
        actionQueue.async { [self] in
            defer { if !direct { hoverPriority.endAction() } }
            var completed = event
            let stopped = waitForAction(slot.ready, until: deadline, while: context.isCurrent)
            let captured = slot.state.withLock { $0 }
            let began = DispatchTime.now()
            if let start = captured.started { completed.timing.capture = GestureTiming.elapsed(start, captured.finished ?? began) }
            if let capturedAt = captured.finished {
                completed.timing.queue = GestureTiming.elapsed(capturedAt, began)
            }
            if let stopped { completed.outcome = stopped == .cancelled ? context.cancellation : stopped }
            else if began >= deadline { completed.outcome = .timedOut }
            else if !context.isCurrent() { completed.outcome = context.cancellation }
            else if let execute = captured.execute {
                // An older focused close must not take focus back during a direct chord.
                if direct { actionState.withLock { $0.lastDirectEventID = event.id } }
                trace?.mark("execute.begin")
                completed.outcome = execute()
                trace?.mark("execute.end")
                completed.timing.dispatch = GestureTiming.elapsed(began, .now())
            } else { completed.outcome = .timedOut }
            let posted = DispatchTime.now()
            completed.timing.delivery = GestureTiming.elapsed(recognizedAt, posted)
            completed.timing.route = context.routeTiming(at: posted)
            completed.timing.route.include(.capture, completed.timing.capture)
            completed.timing.route.include(.queue, completed.timing.queue)
            if completed.outcome == .pending, let awaitingReturn {
                let dispatched = completed
                awaitingReturn.withLock { $0 = (dispatched, posted) }
            } else {
                let stage: RouteStage
                if completed.timing.dispatch == nil { stage = captured.finished == nil ? .capture : .queue }
                else if completed.sent || completed.outcome == .eventCreationFailed { stage = .send }
                else if case .closeNotSent(.eventCreationFailed, _) = completed.outcome { stage = .send }
                else { stage = context.stage }
                publish(completed, debug: debug, trace: trace, stage: stage)
            }
        }
        return { [captureAction = sender.prepare] in
            let start = DispatchTime.now()
            let prepared: ShortcutSender.Prepared
            if start >= deadline { prepared = { .timedOut } }
            else if !context.isCurrent() { prepared = { context.cancellation } }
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
    func publish(_ event: GestureEvent, debug: Bool, trace: RouteTrace? = nil, stage: RouteStage = .capture) {
        eventQueue.async { [self] in
            eventHandler.withLock { $0 }?(event)
            guard let line = Self.logLine(event, debug: debug, stage: stage) else { return }
            if debug { logger.enqueue(line + (trace.map { " stages(ms from recognition) " + $0.summary() } ?? "")) }
            else { Self.log.notice("\(line, privacy: .public)") }
        }
    }

    /// History and haptics are independent of this policy. No configured keys,
    /// touch coordinates or application data go into the normal log.
    static func logLine(_ event: GestureEvent, debug: Bool, stage: RouteStage) -> String? {
        let timing = event.timing
        if event.outcome == .pending { return nil }
        if !debug {
            switch event.outcome {
            case .preview, .disabled, .rejected: return nil
            case .sent, .close(.alreadyFocused), .close(.restored), .close(.targetStillVisible):
                guard (timing.delivery ?? 0) >= 0.1 || (timing.focusReturn ?? 0) >= 0.1 else { return nil }
            default: break
            }
        }
        func ms(_ seconds: TimeInterval?) -> String {
            seconds.map { String(format: "%.2fms", $0 * 1_000) } ?? "—"
        }
        let action = debug ? " → " + (event.action?.text ?? "—") : ""
        let route = timing.route
        let longest = route.longest.map { " longest=\($0.rawValue) duration=\(ms(route.duration))" } ?? ""
        let waits = route.lastMiss.map { " polls=\(route.focusPolls) lastMiss=\($0)" } ?? ""
        let presence = route.lastPresence.map { " presence=\($0)" } ?? ""
        return "[gesture] \(event.gesture.rawValue)\(action) (\(event.outcome.receiptName)) stage=\(stage.rawValue)" +
            " capture=\(ms(timing.capture)) queue=\(ms(timing.queue)) dispatch=\(ms(timing.dispatch))" +
            " delivery=\(ms(timing.delivery))" + (timing.focusReturn.map { " return=\(ms($0))" } ?? "") +
            longest + waits + presence
    }
}
