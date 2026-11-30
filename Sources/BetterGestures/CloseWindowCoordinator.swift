import AppKit
import GestureCore
import os

/// Serializes changes to keyboard focus. Only the current gesture can still own a return.
/// A posted shortcut never reserves its process or authorizes a later send.
final class CloseWindowCoordinator: @unchecked Sendable {
    static let shared = CloseWindowCoordinator()
    typealias Window = PendingWindowShortcut.Window
    typealias Environment = CloseWindowEnvironment
    typealias Completion = @Sendable (GestureOutcome) -> Void

    struct Recognition: Sendable {
        let time = DispatchTime.now()
        let input = Environment.inputStamp()
    }

    private struct Return {
        let id = UUID()
        let target: Window
        let sameAppSnapshot: Environment.TargetSnapshot?
        let origin: Environment.Origin
        let input: Environment.InputStamp
        let context: ActionContext
        let postedAt: DispatchTime
        let finish: Completion
        var deadline: DispatchTime { postedAt + .milliseconds(500) }
    }

    private static let log = Logger(subsystem: "dev.ozberk.BetterGestures", category: "close-routing")
    private let queue = DispatchQueue(label: "dev.ozberk.BetterGestures.close-focus", qos: .userInteractive)
    private var active: Return?
    private var lastReturn: (from: pid_t, to: pid_t, time: DispatchTime)?
    private init() {}

    private func environment(_ target: Window, until deadline: DispatchTime,
                             while current: @escaping @Sendable () -> Bool = { true }) -> Environment {
        Environment(target: target, until: deadline, canContinue: current)
    }

    /// The app publishes the final focus outcome asynchronously. Direct fixture clients can
    /// wait for the same result without adding a handler or changing the production route.
    func close(_ target: Window, recognition: Recognition, check: DispatchCheck) -> GestureOutcome {
        if let completion = check.context.closeCompletion {
            return queue.sync { begin(target, recognition, check, completion) }
        }
        let done = DispatchSemaphore(value: 0)
        let final = OSAllocatedUnfairLock(initialState: GestureOutcome.close(.unconfirmed))
        let immediate = queue.sync {
            begin(target, recognition, check) { result in
                final.withLock { $0 = result }
                done.signal()
            }
        }
        guard immediate == .pending else { return immediate }
        done.wait()
        return final.withLock { $0 }
    }

    func performWindowAction(check: DispatchCheck, perform: () -> GestureOutcome) -> GestureOutcome {
        queue.sync {
            guard check.current() else { return check.outcome(false, otherwise: .cancelled) }
            if let active { finish(active, .unconfirmed) }
            return perform()
        }
    }

    private func begin(_ target: Window, _ recognition: Recognition, _ check: DispatchCheck,
                       _ completion: @escaping Completion) -> GestureOutcome {
        guard check.allowed() else { return check.outcome(false, otherwise: .cancelled) }
        let env = environment(target, until: check.deadline, while: check.current)
        let pointer = PointerWindow(target: target, until: check.deadline, canContinue: check.current)
        let input = Environment.inputStamp()
        guard !input.hasMouseChange(since: recognition.input) else { return .targetChanged }
        let front = env.foregroundPID()
        let previous = active
        let inherited = inheritedOrigin(env: env, input: input)
        if let expected = check.context.frontmostPID, expected != front, inherited == nil {
            guard let previous = lastReturn, previous.time >= recognition.time,
                  previous.from == expected, previous.to == front else { return .targetChanged }
        }

        let captureDeadline = min(check.deadline, .now() + .milliseconds(90))
        let actualOrigin = environment(target, until: captureDeadline, while: check.current).captureOrigin()
        let origin = inherited ?? actualOrigin
        var attempted = false
        func permitsInput() -> Bool {
            let stamp = Environment.inputStamp()
            guard !stamp.hasMouseChange(since: input), let live = env.foregroundPID(),
                  check.allowed(foreground: { (live, NSRunningApplication(processIdentifier: live)?.bundleIdentifier) })
            else { return false }
            if attempted && stamp.hasKeyChange(since: input) {
                guard let focused = env.focusedWindow(), focused == actualOrigin?.window || focused == target else { return false }
            }
            return live == front || live == target.pid
        }
        let ready = pointer.focus(while: check.current, permitsActivation: {
            guard permitsInput() else { return false }
            if !attempted, let actualOrigin { return env.focusedWindow() == actualOrigin.window }
            return true
        }, willActivate: {
            attempted = true
            if let previous { finish(previous, inherited == nil ? .userChanged : .unconfirmed) }
        })
        func failed(_ reason: GestureOutcome) -> GestureOutcome {
            let failure = check.outcome(false, otherwise: reason)
            guard attempted else { return failure }
            return .closeNotSent(failure, recoverFailedActivation(target, before: front, origin: origin,
                                                                 input: input, context: check.context))
        }
        guard ready else { return failed(.focusFailed) }
        let requiresFront = attempted && NSRunningApplication(processIdentifier: target.pid)?.activationPolicy == .regular
        if requiresFront {
            // AX can identify a regular app's new key window before activation reaches
            // NSWorkspace. A real foreground shortcut should wait for both observations.
            while check.current(), env.foregroundPID() != target.pid {
                guard permitsInput() else { return failed(.targetChanged) }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }

        // Snapshot only for a focus change we may need to undo. An already-focused close
        // finishes as soon as the chord is posted.
        let needsReturn = (attempted || inherited != nil) && origin != nil && origin?.window != target
        let sameApp = needsReturn && origin?.window.pid == target.pid
        let snapshot = sameApp ? environment(target, until: min(check.deadline, .now() + .milliseconds(90)),
                                               while: check.current).targetSnapshot() : nil
        let flags = ShortcutRoutingPlatform.closeModifierFlags
        var verifiedInput = input
        func readyToPost() -> Bool {
            let before = Environment.inputStamp()
            guard permitsInput(), pointer.isFocused(), target.isOnScreen(), check.current(),
                  !requiresFront || env.foregroundPID() == target.pid,
                  Environment.inputStamp() == before else { return check.reject(.targetChanged) }
            verifiedInput = before
            return ShortcutRoutingPlatform.closeModifierFlags.contains(.maskCommand) == flags.contains(.maskCommand)
                || check.reject(.cancelled)
        }
        let sent = ShortcutSender.postShortcut(.commandW, heldFlags: flags, beforeModifiers: readyToPost,
            beforeKey: { ownsModifiers in
                guard ownsModifiers else { return readyToPost() }
                guard Environment.inputStamp() == verifiedInput else { return check.reject(.targetChanged) }
                return check.current()
            }, post: { event in
                event.timestamp = DispatchTime.now().uptimeNanoseconds
                ShortcutRoutingPlatform.post(event, recipient: target.pid)
            })
        guard sent else { return failed(.eventCreationFailed) }
        Self.log.notice("posted Command-W pid=\(target.pid) window=\(target.id) activated=\(attempted)")
        if let previous { finish(previous, inherited == nil ? .userChanged : .unconfirmed) }
        guard attempted || inherited != nil else { return .close(.alreadyFocused) }
        guard let origin else { return .close(.originUnavailable) }
        guard needsReturn else { return .close(.alreadyFocused) }
        let job = Return(target: target, sameAppSnapshot: snapshot, origin: origin, input: input, context: check.context,
                         postedAt: .now(), finish: completion)
        active = job
        schedulePoll(job)
        return .pending
    }

    private func inheritedOrigin(env: Environment, input: Environment.InputStamp) -> Environment.Origin? {
        guard let previous = active, previous.context.isCurrent(), .now() <= previous.deadline,
              !input.hasMouseChange(since: previous.input), let focused = env.focusedWindow() else { return nil }
        if focused == previous.target { return previous.origin }
        guard focused.pid == previous.target.pid, !input.hasKeyChange(since: previous.input) else { return nil }
        let previousTarget = environment(previous.target, until: min(previous.deadline, .now() + .milliseconds(60)))
        if let snapshot = previous.sameAppSnapshot {
            return previousTarget.effect(since: snapshot) == .closed ? previous.origin : nil
        }
        return previousTarget.foregroundPID() == previous.target.pid && previousTarget.activeDialog() == false ? previous.origin : nil
    }

    private func schedulePoll(_ job: Return) {
        queue.asyncAfter(deadline: .now() + .milliseconds(15)) { [self] in
            guard active?.id == job.id else { return }
            inspect(job)
            if active?.id == job.id { schedulePoll(job) }
        }
    }

    private func inspect(_ job: Return) {
        guard job.context.isCurrent(), Accessibility.isTrusted else { finish(job, .userChanged); return }
        // Bound the final readback separately from AX effect queries. An animation can
        // retire the accessibility window while Quartz still lists its backing window.
        let limit = job.deadline + .milliseconds(200)
        guard .now() < limit else { finish(job, .unconfirmed); return }
        let observer = environment(job.target, until: min(limit, .now() + .milliseconds(80)))
        let effect: Environment.Effect
        if let snapshot = job.sameAppSnapshot {
            // Selecting another window within one PID can redirect an outstanding key.
            // Use a visible transition only to decide whether to return this gesture's focus.
            effect = observer.effect(since: snapshot)
        } else {
            // Other processes have separate key windows. Inspect only focus/dialog ownership.
            // The target may close a window, handle W within its view, or do nothing.
            switch observer.activeDialog() {
            case true: effect = .dialog
            case false: effect = .unchanged
            default: effect = .unavailable
            }
        }
        if effect == .dialog { finish(job, .prompt); return }
        let readback = environment(job.target, until: min(limit, .now() + .milliseconds(80)))
        let current = readback.focusedWindow()
        let front = readback.foregroundPID()
        let input = Environment.inputStamp()
        let expired = DispatchTime.now() >= job.deadline
        let handoffReady = DispatchTime.now() >= job.postedAt + .milliseconds(150)
        let noKey = job.sameAppSnapshot == nil && handoffReady && front == job.target.pid && current == nil &&
            readback.hasNoKeyWindow()
        let decision = CloseReturnPolicy.decide(target: job.target, origin: job.origin.window, current: current,
            front: front, effect: effect, clicked: input.hasMouseChange(since: job.input),
            pressedKey: input.hasKeyChange(since: job.input), crossAppHandoffReady: handoffReady,
            confirmedKeyless: noKey, expired: expired)
        switch decision {
        case .wait: break
        case .finish(.unconfirmed) where job.origin.window.pid != job.target.pid:
            break // retry only within this job's bounded readback
        case .finish(let result): finish(job, result)
        case .restore:
            if let result = restore(job.origin, from: job.target, current: current, input: input, context: job.context) {
                finish(job, result)
            }
        }
    }

    private func restore(_ origin: Environment.Origin, from target: Window, current: Window?,
                         input: Environment.InputStamp, context: ActionContext) -> CloseFocusResult? {
        let env = environment(target, until: .now() + .milliseconds(150), while: context.isCurrent)
        guard env.canRestore(origin) else { return .originalUnavailable }
        guard env.focusedWindow() == current else {
            return Environment.inputStamp() == input && context.isCurrent() ? nil : .userChanged
        }
        if current == nil && !env.hasNoKeyWindow() { return nil }
        let restored = env.restore(origin) {
            guard Environment.inputStamp() == input, context.isCurrent(), Accessibility.isTrusted else { return false }
            guard let pid = env.foregroundPID() else { return false }
            if !context.excludedBundleIDs.isEmpty {
                guard let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                      !context.excludedBundleIDs.contains(bundle) else { return false }
            }
            return pid == target.pid || pid == origin.window.pid
        }
        if restored { lastReturn = (target.pid, origin.window.pid, .now()); return .restored }
        return Environment.inputStamp() == input ? .restoreFailed : .userChanged
    }

    private func recoverFailedActivation(_ target: Window, before front: pid_t?, origin: Environment.Origin?,
                                         input: Environment.InputStamp, context: ActionContext) -> CloseFocusResult {
        guard let origin else { return .originUnavailable }
        let env = environment(target, until: .now() + .milliseconds(150))
        guard context.isCurrent(), Environment.inputStamp() == input else { return .userChanged }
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

    private func finish(_ job: Return, _ result: CloseFocusResult) {
        guard active?.id == job.id else { return }
        active = nil
        job.finish(.close(result))
    }
}
enum CloseReturnPolicy {
    typealias Window = PendingWindowShortcut.Window
    enum Decision: Equatable { case wait, restore, finish(CloseFocusResult) }

    static func decide(target: Window, origin: Window, current: Window?, front: pid_t?,
                       effect: CloseWindowEnvironment.Effect, clicked: Bool, pressedKey: Bool,
                       crossAppHandoffReady: Bool = false, confirmedKeyless: Bool = false, expired: Bool) -> Decision {
        if effect == .dialog { return .finish(.prompt) }
        if current == origin && front == origin.pid { return .finish(.restored) }
        if clicked { return .finish(.userChanged) }
        if let front, front != target.pid && front != origin.pid { return .finish(.userChanged) }
        if let current, current != origin && current.pid != target.pid { return .finish(.userChanged) }
        if pressedKey, let current, current != origin && current != target { return .finish(.userChanged) }

        if origin.pid != target.pid {
            // Returning to A never selects another window inside B. The observed key window
            // can be B itself or a successor selected by B. Never take focus from a dialog.
            if crossAppHandoffReady, !pressedKey, front == target.pid, effect == .unchanged,
               current?.pid == target.pid || (current == nil && confirmedKeyless) { return .restore }
        } else if effect == .closed || effect == .tabChanged {
            return .restore
        }
        return expired ? .finish(.unconfirmed) : .wait
    }
}
