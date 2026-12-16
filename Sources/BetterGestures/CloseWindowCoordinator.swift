import AppKit
import ApplicationServices
import GestureCore
import os

/// Serializes changes to keyboard focus. Only the current gesture can still own a return.
/// A posted shortcut never reserves its process or authorizes a later send.
final class CloseWindowCoordinator: @unchecked Sendable {
    typealias Window = PendingWindowShortcut.Window
    typealias Environment = CloseWindowEnvironment
    typealias Completion = @Sendable (GestureOutcome) -> Void

    private struct Return {
        let id = UUID()
        let target: Window
        let snapshot: Environment.TargetSnapshot
        let observation: CloseFocusContinuity?
        let origin: Environment.Origin
        let input: Environment.InputStamp
        let context: ActionContext
        let postedAt: DispatchTime
        let finish: Completion
        var awaitingDialogRead = false
        var deadline: DispatchTime { postedAt + .milliseconds(500) }
    }

    private static let log = Logger(subsystem: "dev.ozberk.BetterGestures", category: "close-routing")
    private let queue = DispatchQueue(label: "dev.ozberk.BetterGestures.close-focus", qos: .userInteractive)
    /// An idle continuation can only supply an origin for another physical gesture.
    /// It has neither a timer nor a capability to post an event or activate a window.
    private struct Continuation {
        let jobID: UUID
        let origin: Environment.Origin
        var target: Window
        // A posted chord can account for at most one replacement of its native tab window.
        var snapshot: Environment.TargetSnapshot?
        let observation: CloseFocusContinuity
        let isCurrent: @Sendable () -> Bool
    }
    private var continuation: Continuation?
    private var active: Return?
    private var lastReturn: (from: pid_t, to: Window, time: DispatchTime)?
    init() {}

    private func environment(_ target: Window, until deadline: DispatchTime,
                             while current: @escaping @Sendable () -> Bool) -> Environment {
        Environment(target: target, until: deadline, canContinue: current)
    }

    /// Called by routing checks on this coordinator's queue. A preceding
    /// gesture can restore its exact origin after the next gesture was captured.
    func restoredWindow(since context: ActionContext) -> Window? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let lastReturn, lastReturn.from == context.frontmostPID,
              lastReturn.time >= context.recognizedAt else { return nil }
        return lastReturn.to
    }

    /// The app publishes the final focus outcome asynchronously. Direct fixture clients can
    /// wait for the same result without adding a handler or changing the production route.
    func close(_ target: Window, capturedInput: Environment.InputStamp, check: DispatchCheck,
               permitsRoute: () -> Bool) -> GestureOutcome {
        if let completion = check.context.closeCompletion {
            return queue.sync { begin(target, capturedInput, check, permitsRoute: permitsRoute, completion) }
        }
        let done = DispatchSemaphore(value: 0)
        let final = OSAllocatedUnfairLock(initialState: GestureOutcome.close(.unconfirmed))
        let immediate = queue.sync {
            begin(target, capturedInput, check, permitsRoute: permitsRoute) { result in
                final.withLock { $0 = result }
                done.signal()
            }
        }
        guard immediate == .pending else { return immediate }
        done.wait()
        return final.withLock { $0 }
    }

    func performWindowAction(check: DispatchCheck, endsCloseSequence: Bool = false,
                             perform: () -> GestureOutcome) -> GestureOutcome {
        queue.sync {
            guard check.current() else { return check.outcome(false, otherwise: .cancelled) }
            if let active { finish(active, .unconfirmed) }
            if endsCloseSequence { clearContinuation() }
            return perform()
        }
    }

    private func begin(_ target: Window, _ capturedInput: Environment.InputStamp, _ check: DispatchCheck,
                       permitsRoute: () -> Bool,
                       _ completion: @escaping Completion) -> GestureOutcome {
        check.context.enter(.verify)
        guard check.allowed(), permitsRoute() else { return check.outcome(false, otherwise: .cancelled) }
        let env = environment(target, until: check.deadline, while: check.current)
        let pointer = PointerWindow(target: target, until: check.deadline, canContinue: check.current)
        let input = Environment.inputStamp()
        guard !input.hasMouseChange(since: capturedInput) else { return .targetChanged }
        let front = env.foregroundPID()
        let previous = active
        let inherited = matchingContinuation(target: target, env: env, until: check.deadline, while: check.context.isCurrent)
        if inherited == nil { clearContinuation() }
        if inherited == nil && !Self.acceptsForeground(front, context: check.context,
                                                       lastReturn: lastReturn.map { ($0.from, $0.to.pid, $0.time) }) {
            return .targetChanged
        }

        check.context.enter(.origin)
        let captureDeadline = min(check.deadline, .now() + .milliseconds(90))
        let actualOrigin: Environment.Origin?
        let captured = environment(target, until: captureDeadline, while: check.current).captureOrigin(since: input)
        check.context.trace?.mark("origin.end")
        switch captured {
        case .value(let verified): actualOrigin = verified
        case .unavailable(.axError(AXError.apiDisabled.rawValue)): return .permissionDenied
        case .unavailable: actualOrigin = nil
        case .selectionChanged: return .targetChanged
        }
        let origin = inherited?.origin ?? actualOrigin
        var attempted = false
        func permitsInput(_ stamp: Environment.InputStamp) -> Bool {
            guard !stamp.hasMouseChange(since: input), let live = env.foregroundPID(),
                  check.allowed(foreground: { (live, NSRunningApplication(processIdentifier: live)?.bundleIdentifier) })
            else { return false }
            if attempted && stamp.hasKeyChange(since: input) {
                guard let focused = env.focusedWindow(), focused == actualOrigin?.window || focused == target else { return false }
            }
            return live == front || live == target.pid
        }
        check.context.enter(.focus)
        let ready = pointer.focus(while: check.current, permitsActivation: {
            check.context.enter(.activation)
            let before = Environment.inputStamp()
            guard permitsInput(before), permitsRoute() else { return false }
            if !attempted {
                if let actualOrigin {
                    guard env.focusedWindow() == actualOrigin.window else { return check.reject(.targetChanged) }
                } else if before.hasKeyChange(since: input) {
                    // With no proven origin, we cannot distinguish a keyboard window switch from typing.
                    return check.reject(.targetChanged)
                }
            }
            return Self.unchangedInput(since: before, check: check)
        }, permitsWrite: {
            guard check.permitsLocalInput() else { return false }
            return !Environment.inputStamp().hasMouseChange(since: input) || check.reject(.targetChanged)
        }, beforeRetry: { check.permitsFocusRetry($0, since: input, presence: env.targetPresence) }, willWrite: { step in
            check.context.trace?.mark("activation.write")
            guard step == .makeMain else { return }
            attempted = true
            if let previous { finish(previous, inherited == nil ? .userChanged : .unconfirmed) }
        })
        check.context.trace?.mark("focus.end")
        func failed(_ reason: GestureOutcome) -> GestureOutcome {
            let failure = check.outcome(false, otherwise: reason)
            guard attempted else { return failure }
            return .closeNotSent(failure, recoverFailedActivation(target, before: front, origin: origin,
                                                                 input: input, context: check.context))
        }
        guard ready else { return failed(.focusFailed) }
        // Snapshot only for a focus change we may need to undo. An already-focused close
        // finishes as soon as the chord is posted.
        let needsReturn = (attempted || inherited != nil) && origin != nil && origin?.window != target &&
            check.context.returnIsCurrent()
        let snapshot: Environment.TargetSnapshot?
        if needsReturn {
            check.context.enter(.snapshot)
            snapshot = environment(target, until: min(check.deadline, .now() + .milliseconds(90)),
                                   while: check.current).targetSnapshot()
            check.context.trace?.mark("snapshot.end")
        } else { snapshot = nil }
        // Arm before posting so a tab selection or a brief trip to another window cannot
        // happen between the chord and registration. Posting is still allowed when
        // observation is unavailable; a later automatic focus write requires proof.
        let observation = snapshot.flatMap {
            check.context.trace?.mark("observer.begin")
            defer { check.context.trace?.mark("observer.end") }
            return CloseFocusContinuity.arm(target: target, element: $0.observedElement, windows: $0.observedWindows,
                                            activatingFrom: attempted && actualOrigin?.window.pid == front ? front : nil,
                                            until: check.deadline, while: check.context.returnIsCurrent)
        }
        let flags = ShortcutRoutingPlatform.closeModifierFlags
        var verifiedInput = input
        func readyToPost() -> Bool {
            check.context.enter(.verify)
            defer { check.context.trace?.mark("verify.end") }
            let before = Environment.inputStamp()
            guard CloseReturnPolicy.permitsDelivery(check.context, validateChain: {
                inherited?.observation.isValid(allowing: target, until: check.deadline, while: check.context.returnIsCurrent) != false
            }, verifyRecipient: {
                // A floating panel can own the keyboard while another app still owns the menu bar.
                permitsInput(before) && permitsRoute() && pointer.isFocused() && target.isOnScreen()
            }, chainStillValid: {
                inherited?.observation.stillPermitsCompletedClose(current: target) != false
            }) else { return check.reject(.targetChanged) }
            verifiedInput = before
            guard ShortcutRoutingPlatform.closeModifierFlags.contains(.maskCommand) == flags.contains(.maskCommand)
            else { return check.reject(.cancelled) }
            check.context.enter(.send)
            return check.permitsLocalInput() && Self.unchangedInput(since: before, check: check)
        }
        let sent = KeyboardEventSender.postShortcut(.commandW, heldFlags: flags, beforeModifiers: readyToPost,
            beforeKey: { ownsModifiers in
                guard ownsModifiers else { return readyToPost() }
                return check.permitsLocalInput() && Self.unchangedInput(since: verifiedInput, check: check)
            }, trace: check.context.trace, post: { event in
                event.timestamp = DispatchTime.now().uptimeNanoseconds
                ShortcutRoutingPlatform.post(event, recipient: target.pid)
            })
        guard sent else { observation?.stop(); return failed(.eventCreationFailed) }
        if check.context.trace != nil { Self.log.notice("posted Command-W pid=\(target.pid) window=\(target.id) activated=\(attempted)") }
        if let previous { finish(previous, inherited == nil ? .userChanged : .unconfirmed) }
        clearContinuation()
        guard check.context.returnIsCurrent() else { observation?.stop(); return .sent }
        guard attempted || inherited != nil else { return .close(.alreadyFocused) }
        guard let origin else { return .close(.originUnavailable) }
        guard let snapshot else { return .close(.alreadyFocused) }
        let job = Return(target: target, snapshot: snapshot, observation: observation, origin: origin,
                         input: verifiedInput, context: check.context, postedAt: .now(), finish: completion)
        if let observation {
            continuation = Continuation(jobID: job.id, origin: origin, target: target, snapshot: snapshot,
                                        observation: observation, isCurrent: check.context.returnIsCurrent)
        }
        active = job
        schedulePoll(job)
        return .pending
    }

    /// A click or key during the last blocking lookup supersedes the gesture
    /// even if that lookup still reports the expected recipient.
    static func unchangedInput(since stamp: Environment.InputStamp, check: DispatchCheck,
                               read: () -> Environment.InputStamp = Environment.inputStamp) -> Bool {
        guard read() == stamp else { return check.reject(.targetChanged) }
        return check.current()
    }

    private func clearContinuation() {
        continuation?.observation.stop()
        continuation = nil
    }

    func discardInvalidatedContinuations() {
        queue.async { [self] in
            if let continuation, !continuation.isCurrent() { clearContinuation() }
        }
    }

    private func matchingContinuation(target: Window, env: Environment, until deadline: DispatchTime,
                                      while current: @escaping @Sendable () -> Bool) -> Continuation? {
        guard var chain = continuation, chain.isCurrent(), chain.target.pid == target.pid,
              env.foregroundPID() == target.pid, env.focusedWindow() == target,
              env.activeDialog() == false else { return nil }
        let live: @Sendable () -> Bool = { [valid = chain.isCurrent] in valid() && current() }
        if target != chain.target {
            let old = environment(chain.target, until: deadline, while: live)
            guard let snapshot = chain.snapshot, old.tabSuccessor(since: snapshot) == target else { return nil }
        }
        guard chain.observation.isValid(allowing: target, until: deadline, while: live),
              env.canRestore(chain.origin), env.foregroundPID() == target.pid,
              env.keyboardPermitsReturn(from: target), chain.observation.stillPermitsCompletedClose(current: target) else { return nil }
        if chain.target != target {
            chain.target = target
            chain.snapshot = nil
            continuation = chain
        }
        return chain
    }

    private func schedulePoll(_ job: Return) {
        queue.asyncAfter(deadline: .now() + .milliseconds(15)) { [self] in
            guard let currentJob = active, currentJob.id == job.id else { return }
            inspect(currentJob)
            if active?.id == job.id { schedulePoll(job) }
        }
    }

    private func inspect(_ job: Return) {
        guard job.context.returnIsCurrent(), job.context.localDeviceIsCurrent(), Accessibility.isTrusted else {
            finish(job, .userChanged)
            return
        }
        let limit = job.deadline + .milliseconds(200)
        guard .now() < limit else { finish(job, .unconfirmed); return }
        let observer = environment(job.target, until: min(limit, .now() + .milliseconds(80)), while: job.context.returnIsCurrent)
        let effect = observer.effect(since: job.snapshot,
            allowRetainedExit: job.origin.window.pid != job.target.pid)
        guard job.context.returnIsCurrent() else { finish(job, .userChanged); return }
        if effect == .dialog { finish(job, .prompt); return }
        if effect == .unavailable && observer.dialogFailure == .visibleWithoutAXMatch
            && !job.awaitingDialogRead {
            active?.awaitingDialogRead = true
            ShortcutRoutingPlatform.recordReturnRetry()
        }
        let readback = environment(job.target, until: min(limit, .now() + .milliseconds(80)), while: job.context.returnIsCurrent)
        let current = readback.focusedWindow()
        let front = readback.foregroundPID()
        if job.observation?.hasExternalInterruption == true && !(front == job.origin.window.pid && current == job.origin.window) {
            finish(job, .userChanged); return
        }
        let input = Environment.inputStamp()
        let expired = DispatchTime.now() >= job.deadline
        let noKey = effect == .closed && current == nil && front == job.target.pid && readback.hasNoKeyWindow()
        guard job.context.returnIsCurrent() else { finish(job, .userChanged); return }
        let decision = CloseReturnPolicy.decide(target: job.target, origin: job.origin.window, current: current,
            front: front, effect: effect, clicked: input.hasMouseChange(since: job.input),
            pressedKey: input.hasKeyChange(since: job.input), confirmedKeyless: noKey, expired: expired)
        switch decision {
        case .wait: break
        case .endOnVisibleTarget(let result):
            // Only another gesture may consume the retained origin. This job ends now,
            // including when typing or a click interrupted its observation period.
            let keepOrigin: Bool
            if let current, continuation?.jobID == job.id {
                let deadline = min(limit, .now() + .milliseconds(90))
                let live = environment(job.target, until: deadline, while: job.context.returnIsCurrent)
                keepOrigin = matchingContinuation(target: current, env: live, until: deadline, while: job.context.returnIsCurrent) != nil
            } else {
                keepOrigin = false
            }
            finish(job, result, keepOrigin: keepOrigin)
        case .finish(let result):
            if result == .unconfirmed {
                let observation = job.observation?.diagnostic ?? "noObserver"
                Self.log.notice("close observation window=\(job.target.id) effect=\(String(describing: effect), privacy: .public) detail=\(observer.observationDetail, privacy: .public) dialog=\(observer.dialogFailure?.description ?? "-", privacy: .public) front=\(front ?? 0) current=\(current?.id ?? 0) keyless=\(noKey) keylessDetail=\(readback.observationDetail, privacy: .public) trail=\(observation, privacy: .public)")
            }
            finish(job, result)
        case .restore:
            if let result = restore(job.origin, from: job.target, current: current, input: input,
                                    context: job.context, retryJob: job) {
                finish(job, result)
            }
        }
    }

    private func restore(_ origin: Environment.Origin, from target: Window, current: Window?,
                         input: Environment.InputStamp, context: ActionContext,
                         retryJob: Return? = nil) -> CloseFocusResult? {
        let restoreDeadline = DispatchTime.now() + .milliseconds(150)
        let env = environment(target, until: restoreDeadline, while: context.returnIsCurrent)
        guard env.canRestore(origin) else { return .originalUnavailable }
        guard env.focusedWindow() == current else {
            return Environment.inputStamp() == input && context.returnIsCurrent() ? nil : .userChanged
        }
        if current == nil && !env.hasNoKeyWindow() { return nil }
        var stoppedBeforeWrite: CloseFocusResult?
        func stillCurrent() -> Bool {
            if let job = retryJob, env.returnWrites == 0 {
                if DispatchTime.now() >= job.deadline { stoppedBeforeWrite = .unconfirmed; return false }
                guard let observation = job.observation, observation.stillPermitsCompletedClose(current: current) else {
                    stoppedBeforeWrite = job.observation?.hasExternalInterruption == true ? .userChanged : .unconfirmed
                    return false
                }
            }
            return Environment.inputStamp() == input && context.returnIsCurrent()
        }
        let outcome = env.restore(origin, beforeFirstWrite: {
            guard let job = retryJob else { return true }
            guard let observation = job.observation,
                  observation.permitsCompletedClose(current: current, until: min(job.deadline, restoreDeadline),
                                                      while: context.returnIsCurrent),
                  env.effect(since: job.snapshot,
                             allowRetainedExit: job.origin.window.pid != job.target.pid) == .closed,
                  env.keyboardPermitsReturn(from: current) else { return false }
            return stillCurrent()
        }, permitsWrite: {
            context.localDeviceIsCurrent() && Environment.inputStamp() == input && context.returnIsCurrent()
        }) {
            CloseReturnPolicy.permitsReturn(while: stillCurrent) {
                guard Accessibility.isTrusted, let pid = env.foregroundPID() else { return false }
                if !context.excludedBundleIDs.isEmpty {
                    guard let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                          !context.excludedBundleIDs.contains(bundle) else { return false }
                }
                return pid == target.pid || pid == origin.window.pid
            }
        }
        guard context.returnIsCurrent(), context.localDeviceIsCurrent() else { return .userChanged }
        if let stoppedBeforeWrite { return stoppedBeforeWrite }
        if outcome == .unconfirmed || outcome == .restoreFailed {
            let reason = [env.dialogFailure?.description ?? env.observationDetail, retryJob?.observation?.diagnostic ?? "noObserver"].joined(separator: " ")
            let retry = CloseReturnPolicy.canRetryDialogRead(outcome, writes: env.returnWrites,
                                                            before: retryJob?.deadline, now: .now())
            if !retry || retryJob?.awaitingDialogRead != true {
                Self.log.notice("return interrupted gesture=\(context.recognizedAt.uptimeNanoseconds) pid=\(target.pid) window=\(target.id) originPID=\(origin.window.pid) originWindow=\(origin.window.id) writes=\(env.returnWrites) retry=\(retry) reason=\(reason, privacy: .public)")
            }
            // The next poll reads the keyboard window, foreground, physical input and dialogs
            // again. An ambiguous read after any AX write must never replay the activation.
            if retry {
                if retryJob?.awaitingDialogRead != true { ShortcutRoutingPlatform.recordReturnRetry() }
                active?.awaitingDialogRead = true
                return nil
            }
        }
        if outcome == .restored { lastReturn = (target.pid, origin.window, .now()) }
        if outcome == .restoreFailed && Environment.inputStamp() != input { return .userChanged }
        return outcome
    }

    private func recoverFailedActivation(_ target: Window, before front: pid_t?, origin: Environment.Origin?,
                                         input: Environment.InputStamp, context: ActionContext) -> CloseFocusResult {
        guard let origin else { return .originUnavailable }
        let env = environment(target, until: .now() + .milliseconds(150), while: context.returnIsCurrent)
        guard context.returnIsCurrent(), context.localDeviceIsCurrent(), Environment.inputStamp() == input else { return .userChanged }
        let current = env.focusedWindow()
        if current == origin.window && env.foregroundPID() == origin.window.pid { return .restored }
        switch env.activeDialog() {
        case true: return .prompt
        case nil: return .unconfirmed
        default: break
        }
        let activatedOwner = front == origin.window.pid && front != target.pid &&
            env.foregroundPID() == target.pid && current?.pid == target.pid
        guard current == target || activatedOwner, target != origin.window else { return .userChanged }
        return restore(origin, from: target, current: current, input: input, context: context) ?? .unconfirmed
    }

    private func finish(_ job: Return, _ result: CloseFocusResult, keepOrigin: Bool = false) {
        guard active?.id == job.id else { return }
        active = nil
        if !keepOrigin && continuation?.jobID == job.id { clearContinuation() }
        if job.context.trace != nil { Self.log.notice("finished Command-W pid=\(job.target.pid) window=\(job.target.id) originPID=\(job.origin.window.pid) originWindow=\(job.origin.window.id) result=\(result.rawValue, privacy: .public)") }
        job.finish(.close(result))
    }

    static func acceptsForeground(_ foreground: pid_t?, context: ActionContext,
                                  lastReturn: (from: pid_t, to: pid_t, time: DispatchTime)?) -> Bool {
        guard let expected = context.frontmostPID, expected != foreground else { return true }
        guard let lastReturn else { return false }
        return lastReturn.time >= context.recognizedAt && lastReturn.from == expected && lastReturn.to == foreground
    }
}
enum CloseReturnPolicy {
    typealias Window = PendingWindowShortcut.Window
    enum Decision: Equatable { case wait, restore, finish(CloseFocusResult), endOnVisibleTarget(CloseFocusResult) }

    /// A settings change can retire the old observer during either read. It
    /// cannot authorize a different recipient or cancel the new chord by itself.
    static func permitsDelivery(_ context: ActionContext, validateChain: () -> Bool,
                                verifyRecipient: () -> Bool, chainStillValid: () -> Bool) -> Bool {
        if !validateChain(), context.returnIsCurrent() { return false }
        guard context.isCurrent(), verifyRecipient() else { return false }
        if !chainStillValid(), context.returnIsCurrent() { return false }
        return context.isCurrent()
    }

    /// The foreground read may wait on the main queue. Revalidate the gesture after that wait.
    static func permitsReturn(while current: () -> Bool, foregroundAllowed: () -> Bool) -> Bool {
        current() && foregroundAllowed() && current()
    }

    static func canRetryDialogRead(_ outcome: CloseFocusResult, writes: Int,
                                   before deadline: DispatchTime?, now: DispatchTime) -> Bool {
        guard outcome == .unconfirmed, writes == 0, let deadline else { return false }
        return now < deadline
    }

    static func decide(target: Window, origin: Window, current: Window?, front: pid_t?,
                       effect: CloseWindowEnvironment.Effect, clicked: Bool, pressedKey: Bool,
                       confirmedKeyless: Bool = false, expired: Bool) -> Decision {
        if effect == .dialog { return .finish(.prompt) }
        if clicked || pressedKey {
            if front == target.pid, let current, current.pid == target.pid,
               (effect == .unchanged && current == target) || effect == .tabChanged {
                return .endOnVisibleTarget(.userChanged)
            }
            return .finish(.userChanged)
        }
        if current == origin && front == origin.pid {
            if effect == .closed { return .finish(.restored) }
            return expired ? .finish(.unconfirmed) : .wait
        }
        if let front, front != target.pid && front != origin.pid { return .finish(.userChanged) }
        if let current, current.pid != target.pid { return .finish(.userChanged) }
        if effect == .tabChanged { return .endOnVisibleTarget(.targetStillVisible) }
        if effect == .unchanged && expired && current == target && front == target.pid {
            return .endOnVisibleTarget(.targetStillVisible)
        }
        if effect == .closed && !expired && front == target.pid &&
            (current?.pid == target.pid || (current == nil && confirmedKeyless)) { return .restore }
        return expired ? .finish(.unconfirmed) : .wait
    }
}
