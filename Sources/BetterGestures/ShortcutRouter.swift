import AppKit
import ApplicationServices
import CoreGraphics
import GestureCore
import os

struct ShortcutRouter: Sendable {
    let coordinator: CloseWindowCoordinator
    var click = CommandClickSender()
    var point: @Sendable () -> CGPoint? = { ShortcutRoutingPlatform.point }

    typealias Prepared = ShortcutSender.Prepared
    typealias ModifierState = KeyboardEventSender.ModifierState
    private static let recipientChecks = DispatchQueue(label: "dev.ozberk.BetterGestures.recipient", qos: .userInteractive)
    private static let windowCapture = DispatchQueue(label: "dev.ozberk.BetterGestures.windowCapture", qos: .userInteractive, attributes: .concurrent)

    // The production sender keeps one router. After the first AX connection,
    // keep the established query order and avoid a second worker per action.
    private let firstSelection = OSAllocatedUnfairLock(initialState: true)

    private typealias Window = PendingWindowShortcut.Window
    private typealias InputStamp = CloseWindowEnvironment.InputStamp

    /// A veto against taking the keyboard back after a queued gesture. Using the
    /// app's selected window here never establishes who actually receives keys.
    struct QueuedWindowSelection: Sendable {
        typealias Window = PendingWindowShortcut.Window
        let sourcePID: pid_t?
        let sourceWindow: Window?

        static func selectedWindow(in pid: pid_t?, check: DispatchCheck, until deadline: DispatchTime? = nil) -> Window? {
            guard let pid, check.current() else { return nil }
            let limit = min(check.deadline, deadline ?? check.deadline)
            let lookup = WindowLookup(until: limit) { check.current() && DispatchTime.now() < limit }
            guard case .value(let selected) = lookup.readElement(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
                  let window = lookup.identity(of: selected), window.pid == pid else { return nil }
            return window
        }

        func permits(target: Window, front: pid_t?, restored: Window?, inputChanged: Bool,
                     keyboardWindow: () -> Window?, selectedWindow: () -> Window?) -> Bool {
            guard let sourcePID else { return !inputChanged || keyboardWindow() == target }
            guard let front else { return false }
            let sourceIsFront = front == sourcePID
            guard sourceIsFront || front == target.pid || front == restored?.pid else { return false }
            if sourceIsFront && sourceWindow == nil && !inputChanged { return true }
            // A nonactivating panel can take the keyboard without changing the
            // original app's selected window or the menu-bar owner.
            guard let live = inputChanged ? keyboardWindow() : selectedWindow() else { return false }
            return live == target || live == restored || (sourceIsFront && live == sourceWindow)
        }
    }

    /// Only the first focused shortcut overlaps its source selection with
    /// WindowServer capture. Every action gets a new, independently checked read.
    func initialSelection(check: DispatchCheck, since input: CloseWindowEnvironment.InputStamp,
                          read: @escaping @Sendable (pid_t?, DispatchCheck, DispatchTime?) -> QueuedWindowSelection.Window? = QueuedWindowSelection.selectedWindow,
                          currentInput: @escaping @Sendable () -> CloseWindowEnvironment.InputStamp = CloseWindowEnvironment.inputStamp)
        -> @Sendable () -> QueuedWindowSelection? {
        let sample: @Sendable () -> QueuedWindowSelection? = {
            guard check.current() else { return nil }
            check.context.trace?.mark("selection.begin")
            defer { check.context.trace?.mark("selection.end") }
            let pid = check.context.frontmostPID
            let key = read(pid, check, min(check.deadline, .now() + .milliseconds(35)))
            guard check.current() else { return nil }
            return QueuedWindowSelection(sourcePID: pid, sourceWindow: currentInput() == input ? key : nil)
        }
        let first = firstSelection.withLock { pending in
            defer { pending = false }
            return pending
        }
        guard first else { return sample }
        return captureBeforeDeadline(on: Self.windowCapture, until: check.deadline, while: check.current, read: sample)
    }

    private enum FocusedTarget: Sendable {
        case direct(Window, QueuedWindowSelection)
        case toolbar(ToolbarWindowBinding, originalKey: Window?)

        var window: Window {
            switch self {
            case .direct(let window, _): return window
            case .toolbar(let binding, _): return binding.host
            }
        }

        func permitsRoute(_ check: DispatchCheck, coordinator: CloseWindowCoordinator, input: InputStamp,
                          requireHostFocus: Bool = false) -> Bool {
            let env = CloseWindowEnvironment(target: window, until: check.deadline, canContinue: check.current)
            let before = CloseWindowEnvironment.inputStamp()
            if before.hasMouseChange(since: input) { return check.reject(.targetChanged) }
            switch self {
            case .direct(let target, let selection):
                let front = env.foregroundPID()
                let restored = coordinator.restoredWindow(since: check.context)
                guard selection.permits(target: target, front: front, restored: restored, inputChanged: before != input,
                                        keyboardWindow: env.focusedWindow,
                                        selectedWindow: { QueuedWindowSelection.selectedWindow(in: front, check: check) }),
                      CloseWindowEnvironment.inputStamp() == before else { return check.reject(.targetChanged) }
            case .toolbar(let binding, let originalKey):
                guard let front = env.foregroundPID(), front == check.context.frontmostPID || front == binding.host.pid,
                      binding.isCurrent(until: check.deadline, while: check.current),
                      let key = env.focusedWindow(), key == binding.host || (!requireHostFocus && key == originalKey),
                      !CloseWindowEnvironment.inputStamp().hasMouseChange(since: input)
                else { return check.reject(.targetChanged) }
            }
            return check.current()
        }
    }

    /// Called on the recognizing callback immediately after releasing its lock. The returned work
    /// runs in recognition order on the sending queue, with the original point, stack and deadline.
    func capture(_ action: GestureAction, context: ActionContext, until deadline: DispatchTime) -> Prepared {
        let check = DispatchCheck(context, deadline)
        guard check.current() else { return { check.outcome(false, otherwise: .cancelled) } }
        switch action {
        case .shortcut(let shortcut):
            return {
                coordinator.performWindowAction(check: check) {
                    Self.postPlainShortcut(shortcut, check: check)
                }
            }
        case .commandClick:
            let perform = click.prepare(point: point, check: check)
            return { coordinator.performWindowAction(check: check, perform: perform) }
        case .focusedShortcut(let shortcut):
            return captureFocused(shortcut, check: check)
        }
    }

    private func captureFocused(_ shortcut: KeyShortcut, check: DispatchCheck) -> Prepared {
        // Sample before even the pointer read, which can wait on WindowServer.
        let input = CloseWindowEnvironment.inputStamp()
        guard let point = point(), check.current() else {
            check.context.trace?.mark("pointer.unavailable")
            return { check.outcome(false, otherwise: .targetUnavailable) }
        }
        // The AppKit hit and live checks always follow the original inventory.
        let selection = initialSelection(check: check, since: input)
        check.context.trace?.mark("inventory.begin")
        guard let inventory = PendingWindowShortcut.inventory(at: point) else {
            check.context.trace?.mark("inventory.failed")
            return { check.outcome(false, otherwise: .targetUnavailable) }
        }
        check.context.trace?.mark("inventory.end")
        guard !inventory.covering.isEmpty else {
            check.context.trace?.mark("inventory.empty")
            return { check.outcome(false, otherwise: .targetUnavailable) }
        }
        let hit = PendingWindowShortcut.captureTarget(at: point, original: inventory.covering,
                                                     until: check.deadline, while: check.current, trace: check.context.trace)
        // Resolve during preparation, off the input and main threads. Each queued action keeps its own window pair.
        typealias Resolution = Result<FocusedTarget, PendingWindowShortcut.CaptureFailure>
        let capture = captureBeforeDeadline(on: Self.windowCapture, until: check.deadline, while: check.current) { () -> Resolution? in
            guard let selected = selection() else { return nil }
            return hit()?.flatMap { raw in
                guard inventory.visible.contains(where: { $0.pid == raw.pid && $0 != raw }),
                      ShortcutRoutingPlatform.permits(raw),
                      ActionContext.windowOwnerDenial(raw, excluded: check.context.excludedBundleIDs) == nil
                else { return .success(.direct(raw, selected)) }
                // A slow optional AX read must leave time for an independently routable direct hit.
                check.context.trace?.mark("toolbar.begin")
                defer { check.context.trace?.mark("toolbar.end") }
                let limit = min(check.deadline, .now() + .milliseconds(90))
                let current = { @Sendable in check.context.isCurrent() && DispatchTime.now() < limit }
                guard let binding = ToolbarWindowBinding.capture(hit: raw, at: point, original: inventory.covering,
                                                                 until: limit, while: current) else { return .success(.direct(raw, selected)) }
                let env = CloseWindowEnvironment(target: binding.host, until: limit, canContinue: current)
                let originalKey = env.focusedWindow()
                guard inventory.visible.contains(binding.host), CloseWindowEnvironment.inputStamp() == input,
                      env.foregroundPID() == check.context.frontmostPID, current() else { return .failure(.changed) }
                return .success(.toolbar(binding, originalKey: originalKey))
            }
        }
        return {
            check.context.enter(.resolve)
            guard let captured = capture(), check.current() else {
                check.context.trace?.mark("capture.unavailable")
                return check.outcome(false, otherwise: .targetUnavailable)
            }
            switch captured {
            case .failure(.unavailable):
                check.context.trace?.mark("hit.unavailable")
                return check.outcome(false, otherwise: .targetUnavailable)
            case .failure(.changed):
                check.context.trace?.mark("hit.changed")
                return check.outcome(false, otherwise: .targetChanged)
            case .success(let route): return sendFocused(shortcut, to: route, input: input, check: check)
            }
        }
    }

    private func sendFocused(_ shortcut: KeyShortcut, to route: FocusedTarget, input: InputStamp,
                             check: DispatchCheck) -> GestureOutcome {
        let target = route.window
        guard ShortcutRoutingPlatform.permits(target), check.current() else {
            check.context.trace?.mark("target.denied")
            return check.outcome(false, otherwise: .targetUnavailable)
        }
        if let reason = ActionContext.windowOwnerDenial(target, excluded: check.context.excludedBundleIDs) {
            check.context.trace?.mark("owner.denied")
            return check.outcome(false, otherwise: reason)
        }
        if GestureAction.focusedShortcut(shortcut).isPointerClose {
            check.context.enter(.coordinator)
            return coordinator.close(target, capturedInput: input, check: check) {
                route.permitsRoute(check, coordinator: coordinator, input: input)
            }
        }
        check.context.enter(.coordinator)
        return coordinator.performWindowAction(check: check) {
            let window = PointerWindow(target: target, until: check.deadline, canContinue: check.current)
            let verifyRoute = {
                switch route {
                case .direct:
                    // The menu bar can legitimately belong to the origin while a
                    // nonactivating panel owns the keyboard. Recheck the actual surface.
                    return window.isFocused() && target.isOnScreen() || check.reject(.targetChanged)
                case .toolbar:
                    return route.permitsRoute(check, coordinator: coordinator, input: input, requireHostFocus: true)
                }
            }
            return Self.postFocusedShortcut(shortcut, check: check, focus: { current, allowed in
                guard route.permitsRoute(check, coordinator: coordinator, input: input) else { return false }
                return window.focus(while: current, permitsActivation: {
                    check.context.enter(.activation)
                    return allowed() && route.permitsRoute(check, coordinator: coordinator, input: input)
                }, beforeRetry: { miss in
                    check.permitsFocusRetry(miss, since: input) {
                        CloseWindowEnvironment(target: target, until: check.deadline, canContinue: check.current).targetPresence()
                    }
                }, willWrite: { _ in
                    check.context.trace?.mark("activation.write")
                })
            }, verifyRoute: verifyRoute, capturedInput: input,
               post: { ShortcutRoutingPlatform.post($0, recipient: target.pid) })
        }
    }

    /// Establish the recipient before claiming any modifiers. Once routed, only local
    /// cancellation and the original gesture deadline can interrupt the prepared chord.
    static func postFocusedShortcut(_ shortcut: KeyShortcut, check: DispatchCheck,
                                    heldFlags: () -> CGEventFlags = { CGEventSource.flagsState(.combinedSessionState) },
                                    focus: (_ isCurrent: () -> Bool, _ permitsActivation: () -> Bool) -> Bool,
                                    verifyRoute: (() -> Bool)? = nil,
                                    capturedInput: CloseWindowEnvironment.InputStamp? = nil,
                                    trusted: @escaping () -> Bool = { Accessibility.isTrusted },
                                    foreground: @escaping ActionContext.Foreground = ActionContext.foreground,
                                    keyboard: (CGKeyCode) -> ModifierState = ModifierState.current,
                                    post: (CGEvent) -> Void) -> GestureOutcome {
        guard check.allowed(trusted: trusted, foreground: foreground) else {
            return check.outcome(false, otherwise: .cancelled)
        }
        func permitsInput() -> Bool { check.allowed(trusted: trusted, foreground: foreground) }
        check.context.enter(.focus)
        let focused = focus(check.current, permitsInput)
        check.context.trace?.mark("focus.end")
        guard focused else { return check.outcome(false, otherwise: .focusFailed) }
        var verifiedInput: CloseWindowEnvironment.InputStamp?
        func readyToPost() -> Bool {
            check.context.enter(.verify)
            defer { check.context.trace?.mark("verify.end") }
            guard let verifyRoute else { return permitsInput() }
            let before = CloseWindowEnvironment.inputStamp()
            if let capturedInput, before.hasMouseChange(since: capturedInput) { return check.reject(.targetChanged) }
            guard verifyRoute(), permitsInput(), CloseWindowEnvironment.inputStamp() == before else { return check.reject(.targetChanged) }
            verifiedInput = before
            check.context.enter(.send)
            return check.current()
        }
        let sent = KeyboardEventSender.postShortcut(shortcut, heldFlags: heldFlags(), beforeModifiers: readyToPost, beforeKey: { ownsModifiers in
            guard ownsModifiers else { return readyToPost() }
            if let verifiedInput, CloseWindowEnvironment.inputStamp() != verifiedInput { return check.reject(.targetChanged) }
            return check.current()
        }, keyboard: keyboard, trace: check.context.trace, post: post)
        return check.outcome(sent, otherwise: .eventCreationFailed)
    }

    static func postPlainShortcut(_ shortcut: KeyShortcut, check: DispatchCheck,
                                  heldFlags: CGEventFlags = CGEventSource.flagsState(.combinedSessionState),
                                  trusted: @escaping @Sendable () -> Bool = { Accessibility.isTrusted },
                                  foreground: @escaping @Sendable () -> (pid_t?, String?) = ActionContext.foreground,
                                  keyboard: (CGKeyCode) -> ModifierState = ModifierState.current,
                                  validationQueue: DispatchQueue = recipientChecks,
                                  postEvent: (CGEvent) -> Void = ShortcutRoutingPlatform.postGlobal) -> GestureOutcome {
        let deadline = check.deadline
        check.context.enter(.verify)
        let sent = KeyboardEventSender.postShortcut(shortcut, heldFlags: heldFlags,
                                beforeModifiers: { check.allowed(trusted: trusted, foreground: foreground) },
                                beforeKey: { ownsModifiers in
                                    // Workspace notifications may still be queued even though the recipient changed.
                                    guard ownsModifiers else { return check.allowed(trusted: trusted, foreground: foreground) }
                                    let limit = min(deadline, .now() + .milliseconds(35))
                                    let read = captureBeforeDeadline(on: validationQueue, until: limit, while: check.current) {
                                        check.allowed(trusted: trusted, foreground: foreground)
                                    }
                                    guard let allowed = read() else { return check.reject(.timedOut) }
                                    return allowed && check.current()
                                }, keyboard: keyboard, trace: check.context.trace, post: postEvent)
        return check.outcome(sent, otherwise: .eventCreationFailed)
    }
}
