import AppKit
import GestureCore
import os

/// Focus mutations from the sender and from a pending return share this queue. AX observation
/// never waits on the gesture callback or occupies the dispatcher's action queue between samples.
final class CloseWindowCoordinator: @unchecked Sendable {
    static let shared = CloseWindowCoordinator()
    typealias Window = PendingWindowShortcut.Window
    typealias Environment = CloseWindowEnvironment
    typealias Completion = @Sendable (GestureOutcome) -> Void

    struct Recognition: Sendable {
        let time = DispatchTime.now()
        let input = Environment.inputStamp()
    }

    private final class Delivery: @unchecked Sendable {
        let target: Window
        var snapshot: Environment.TargetSnapshot
        var input: Environment.InputStamp
        var observation: Environment.Observation?
        // Multiple deliberate W presses to the same still-key window can arrive before any
        // visible change. One later change cannot acknowledge all of those presses.
        var outstanding = 1
        var consumedWindowClosure = false
        let notificationQueued = OSAllocatedUnfairLock(initialState: false)
        init(_ target: Window, _ snapshot: Environment.TargetSnapshot, input: Environment.InputStamp) {
            self.target = target
            self.snapshot = snapshot
            self.input = input
        }
    }

    private struct Return {
        let id = UUID()
        let delivery: Delivery
        let origin: Environment.Origin
        let input: Environment.InputStamp
        let context: ActionContext
        let deadline: DispatchTime
        let finish: Completion
    }

    private let queue = DispatchQueue(label: "dev.ozberk.BetterGestures.close-focus", qos: .userInteractive)
    private var pending: [Window: Delivery] = [:]
    private var active: Return?
    private var lastReturn: (from: pid_t, to: pid_t, time: DispatchTime)?
    private var terminationObserver: NSObjectProtocol?

    private init() {
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            self?.queue.async { [weak self] in
                guard let self else { return }
                for delivery in self.pending.values.filter({ $0.target.pid == pid }) { self.inspect(delivery) }
            }
        }
    }

    private func environment(_ target: Window, until deadline: DispatchTime,
                             while current: @escaping @Sendable () -> Bool = { true }) -> Environment {
        Environment(target: target, until: deadline, canContinue: current)
    }

    /// Direct acceptance clients receive a terminal result. The production dispatcher receives
    /// it asynchronously, leaving unrelated gestures free to run during the observation period.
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

    /// When another W remains unconfirmed a user may already have selected a sibling.
    /// Sending to its proven key window is safe here, but the focus routine must not raise it.
    private enum Selection { case canActivate, keyOnly, deferred }

    func performWindowAction(_ target: Window?, check: DispatchCheck,
                             perform: (_ canActivate: Bool) -> GestureOutcome) -> GestureOutcome {
        queue.sync {
            guard check.current() else { return check.outcome(false, otherwise: .cancelled) }
            let permission = target.map { selection(for: $0, until: check.deadline) } ?? .canActivate
            guard permission != .deferred else { return .closeDeferred }
            if let active { finish(active, .unconfirmed) }
            return perform(permission == .canActivate)
        }
    }

    private func selection(for target: Window, until deadline: DispatchTime) -> Selection {
        let earlier = pending.values.filter { $0.target.pid == target.pid }
        guard !earlier.isEmpty else { return .canActivate }
        for item in earlier {
            guard DispatchTime.now() < deadline else { return .deferred }
            reconcile(item, in: environment(item.target, until: deadline))
        }
        guard pending.keys.contains(where: { $0.pid == target.pid }) else { return .canActivate }
        let pointer = PointerWindow(target: target, until: deadline, canContinue: { DispatchTime.now() < deadline })
        return pointer.isFocused() ? .keyOnly : .deferred
    }

    private func begin(_ target: Window, _ recognition: Recognition, _ check: DispatchCheck,
                       _ completion: @escaping Completion) -> GestureOutcome {
        guard check.allowed() else { return check.outcome(false, otherwise: .cancelled) }
        let permission = selection(for: target, until: check.deadline)
        guard permission != .deferred else { return .closeDeferred }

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
            guard permission == .canActivate, permitsInput() else { return false }
            if !attempted, let actualOrigin { return env.focusedWindow() == actualOrigin.window }
            return true
        }, willActivate: {
            attempted = true
            if let previous { finish(previous, inherited == nil ? .userChanged : .unconfirmed) }
        })
        guard ready else {
            let failure = check.outcome(false, otherwise: .focusFailed)
            guard attempted else { return failure }
            return .closeNotSent(failure, recoverFailedActivation(target, before: front, origin: origin,
                                                                 input: input, context: check.context))
        }
        let proofDeadline = min(check.deadline, .now() + .milliseconds(90))
        let proof = environment(target, until: proofDeadline, while: check.current)
        let snapshot = proof.targetSnapshot()
        let delivery = Delivery(target, snapshot, input: input)
        observe(delivery, in: proof)

        let flags = ShortcutRoutingPlatform.closeModifierFlags
        func readyToPost() -> Bool {
            guard permitsInput(), pointer.isFocused(), check.current() else { return check.reject(.targetChanged) }
            return ShortcutRoutingPlatform.closeModifierFlags.contains(.maskCommand) == flags.contains(.maskCommand)
                || check.reject(.cancelled)
        }
        let sent = ShortcutSender.postShortcut(.commandW, heldFlags: flags, beforeModifiers: readyToPost,
            beforeKey: { ownsModifiers in
                guard ownsModifiers else { return readyToPost() }
                guard !Environment.inputStamp().hasMouseChange(since: input) else { return check.reject(.targetChanged) }
                return check.current()
            },
            post: { ShortcutRoutingPlatform.post($0, recipient: target.pid) })
        guard sent else {
            let failure = check.outcome(false, otherwise: .eventCreationFailed)
            guard attempted else { return failure }
            return .closeNotSent(failure, recoverFailedActivation(target, before: front, origin: origin,
                                                                 input: input, context: check.context))
        }

        let outstanding: Delivery
        if let earlier = pending[target] {
            earlier.outstanding += 1
            outstanding = earlier
        } else {
            pending[target] = delivery
            outstanding = delivery
        }
        if let previous { finish(previous, inherited == nil ? .userChanged : .unconfirmed) }
        guard attempted || inherited != nil else { return .close(.alreadyFocused) }
        guard let origin else { return .close(.originUnavailable) }
        guard origin.window != target else { return .close(.alreadyFocused) }
        let job = Return(delivery: outstanding, origin: origin, input: input, context: check.context,
                         deadline: .now() + .milliseconds(500), finish: completion)
        active = job
        schedulePoll(job)
        return .pending
    }

    private func inheritedOrigin(env: Environment, input: Environment.InputStamp) -> Environment.Origin? {
        guard let previous = active, previous.context.isCurrent(), .now() <= previous.deadline,
              !input.hasMouseChange(since: previous.input), let focused = env.focusedWindow() else { return nil }
        let old = previous.delivery
        if focused == old.target { return previous.origin }
        guard focused.pid == old.target.pid, !input.hasKeyChange(since: previous.input) else { return nil }
        let previousTarget = environment(old.target, until: min(previous.deadline, .now() + .milliseconds(60)))
        switch previousTarget.effect(since: old.snapshot) {
        case .closed: return previous.origin
        case .withdrawn(let sibling?) where sibling == focused && previous.origin.window.pid != sibling.pid:
            return previous.origin
        default: return nil
        }
    }

    private func schedulePoll(_ job: Return) {
        queue.asyncAfter(deadline: min(job.deadline, .now() + .milliseconds(15))) { [self, weak delivery = job.delivery] in
            guard let delivery, let live = active, live.id == job.id else { return }
            inspect(delivery)
            if let next = active, next.id == job.id { schedulePoll(next) }
        }
    }

    private func observe(_ delivery: Delivery, in env: Environment) {
        delivery.observation = env.observeChanges(since: delivery.snapshot) { [weak self, weak delivery] in
            guard let self, let delivery else { return }
            let schedule = delivery.notificationQueued.withLock { queued in
                if queued { return false }
                queued = true
                return true
            }
            if schedule {
                self.queue.async {
                    delivery.notificationQueued.withLock { $0 = false }
                    self.inspect(delivery)
                }
            }
        }
    }

    /// One visible change can settle at most one W. After repeated presses, rebaseline
    /// the surviving tab group before crediting a second change or allowing a new key window.
    @discardableResult
    private func reconcile(_ delivery: Delivery, in env: Environment) -> Environment.Effect {
        if env.sameProcess(as: delivery.snapshot) == false {
            if pending[delivery.target] === delivery { pending.removeValue(forKey: delivery.target) }
            return .closed
        }
        let effect = env.effect(since: delivery.snapshot)
        guard pending[delivery.target] === delivery else { return effect }
        // A user can close the same tab/window while our W is still queued.
        // The change remains relevant to focus ownership, but cannot unlock a new recipient.
        guard Environment.inputStamp() == delivery.input else { return effect }
        switch effect {
        case .closed, .closedWithDialog, .closedWithoutDialogProof:
            guard !delivery.consumedWindowClosure else { return effect }
            delivery.consumedWindowClosure = true
        case .tabChanged: break
        case .newDialog: break
        default: return effect
        }
        delivery.outstanding -= 1
        if delivery.outstanding == 0 {
            pending.removeValue(forKey: delivery.target)
        } else if !delivery.consumedWindowClosure {
            delivery.snapshot = env.targetSnapshot()
            delivery.input = Environment.inputStamp()
            observe(delivery, in: env)
        }
        return effect
    }

    private func inspect(_ delivery: Delivery) {
        let job = active.flatMap { $0.delivery === delivery ? $0 : nil }
        guard pending[delivery.target] === delivery || job != nil else { return }
        let env = environment(delivery.target, until: .now() + .milliseconds(100))
        let effect = reconcile(delivery, in: env)
        guard let job else { return } // A late signal can release the fence, never reclaim focus.
        if effect == .dialog || effect == .newDialog || effect == .closedWithDialog { finish(job, .prompt); return }
        // One bounded read may straddle the observation deadline. Never bring a window
        // forward on the strength of an observation that was delayed in the queue.
        if DispatchTime.now() >= job.deadline + .milliseconds(100) { finish(job, .unconfirmed); return }
        guard job.context.isCurrent(), Accessibility.isTrusted else { finish(job, .userChanged); return }
        let current = env.focusedWindow()
        let front = env.foregroundPID()
        let input = Environment.inputStamp()
        let decision = CloseReturnPolicy.decide(target: delivery.target, origin: job.origin.window,
            current: current, front: front, effect: effect, clicked: input.hasMouseChange(since: job.input),
            pressedKey: input.hasKeyChange(since: job.input), expired: .now() >= job.deadline)
        switch decision {
        case .wait: return
        case .finish(let result): finish(job, result)
        case .restore:
            if selection(for: job.origin.window, until: .now() + .milliseconds(100)) != .canActivate {
                finish(job, .unconfirmed)
                return
            }
            let result = restore(job.origin, from: delivery.target, current: current, input: input, context: job.context)
            finish(job, result)
        }
    }

    private func restore(_ origin: Environment.Origin, from target: Window, current: Window?,
                         input: Environment.InputStamp, context: ActionContext) -> CloseFocusResult {
        let env = environment(target, until: .now() + .milliseconds(150), while: context.isCurrent)
        guard env.canRestore(origin) else { return .originalUnavailable }
        // The inspection and the mutations are separated by accessibility IPC. Re-read the
        // keyboard surface and recheck physical input before every write through PointerWindow.
        guard env.focusedWindow() == current else { return .userChanged }
        if current == nil && !env.hasNoKeyWindow() { return .unconfirmed }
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
        guard context.isCurrent(), Environment.inputStamp() == input else { return .userChanged }
        let deadline = DispatchTime.now() + .milliseconds(150)
        let env = environment(target, until: deadline)
        let current = env.focusedWindow()
        if current == origin.window && env.foregroundPID() == origin.window.pid { return .restored }
        switch env.activeDialog() {
        case true: return .prompt
        case nil: return .unconfirmed
        default: break
        }
        let temporarilyActivated = front == origin.window.pid && front != target.pid &&
            env.foregroundPID() == target.pid && current?.pid == target.pid
        guard current == target || temporarilyActivated else { return .userChanged }
        guard target != origin.window, selection(for: origin.window, until: deadline) == .canActivate else { return .unconfirmed }
        return restore(origin, from: target, current: current, input: input, context: context)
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
                       effect: CloseWindowEnvironment.Effect, clicked: Bool, pressedKey: Bool, expired: Bool) -> Decision {
        if effect == .dialog || effect == .newDialog || effect == .closedWithDialog { return .finish(.prompt) }
        if current == origin && front == origin.pid { return .finish(.restored) }
        if clicked { return .finish(.userChanged) }
        if let front, front != target.pid && front != origin.pid { return .finish(.userChanged) }
        if case .withdrawn(let keyWindow) = effect {
            // A nil keyWindow here means the environment positively verified the absence
            // of a key window. A failed AX read produces .unavailable instead.
            guard !pressedKey, front == target.pid, current == keyWindow else { return .finish(.userChanged) }
            if let keyWindow, keyWindow.pid != target.pid || keyWindow == target { return .finish(.userChanged) }
            guard expired else { return .wait }
            // Returning to another process cannot select a new key window in this one.
            // A retained, ordered-out target is not evidence for releasing its routing fence.
            return origin.pid != target.pid ? .restore : .finish(.unconfirmed)
        }
        if let current, current != target {
            guard !pressedKey, current.pid == target.pid else { return .finish(.userChanged) }
            // AppKit may select the surviving sibling before WindowServer/AX have
            // retired the closed surface. Do not mistake that ordering for a user click.
            if effect != .closed { return expired ? .finish(.unconfirmed) : .wait }
        }
        if effect == .closed || effect == .tabChanged { return .restore }
        guard expired else { return .wait }
        if origin.pid != target.pid && current == target && front == target.pid && effect == .unchanged { return .restore }
        return .finish(.unconfirmed)
    }
}
