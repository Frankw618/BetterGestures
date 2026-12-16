import AppKit

/// The two hits use the same point and deadline. The second stack read follows
/// the final main-thread hit, including when that hit is slow.
struct CommandClickSender: Sendable {
    // Shared with the physical click filter so our generated press/release pass through together.
    static let eventTag: Int64 = 0x4247_434C_4943_4B

    var stack: @Sendable (CGPoint) -> [PendingWindowShortcut.Window]? = { PendingWindowShortcut.windows(at: $0) }
    var capture: @Sendable (CGPoint, DispatchCheck) -> (@Sendable () -> PointerClickTarget?) = {
        PointerClickTarget.capture(at: $0, until: $1.deadline, while: $1.current)
    }
    var trusted: @Sendable () -> Bool = { Accessibility.isTrusted }
    var foreground: @Sendable () -> (pid_t?, String?) = ActionContext.foreground
    var inputStamp: @Sendable () -> CloseWindowEnvironment.InputStamp = CloseWindowEnvironment.inputStamp
    var post: @Sendable (CGEvent) -> Void = ShortcutRoutingPlatform.postGlobal

    func prepare(point readPoint: () -> CGPoint?, check: DispatchCheck) -> ShortcutSender.Prepared {
        let input = inputStamp()
        // A drag can predate the input counters captured above. Do not
        // queue a click to be replayed once that other button is released.
        guard check.context.canCommandClick?() != false else { return { .targetChanged } }
        guard let point = readPoint(), check.current() else {
            check.context.trace?.mark("pointer.unavailable")
            return { check.outcome(false, otherwise: .targetUnavailable) }
        }
        check.context.trace?.mark("stack.begin")
        guard let windows = stack(point), check.current() else {
            check.context.trace?.mark("stack.unavailable")
            return { check.outcome(false, otherwise: .targetUnavailable) }
        }
        check.context.trace?.mark("stack.end")
        let original = capture(point, check)
        return { performCommandClick(at: point, windows: windows, original: original, input: input, check: check) }
    }

    private func performCommandClick(at point: CGPoint, windows: [PendingWindowShortcut.Window],
                                     original: @Sendable () -> PointerClickTarget?, input: CloseWindowEnvironment.InputStamp,
                                     check: DispatchCheck) -> GestureOutcome {
        check.context.enter(.resolve)
        guard check.allowed(trusted: trusted, foreground: foreground), let target = original(), check.current() else {
            check.context.trace?.mark("click.unavailable")
            return check.outcome(false, otherwise: .targetUnavailable)
        }
        let excluded = check.context.excludedBundleIDs
        if let bundle = target.foregroundBundleID, excluded.contains(bundle) { return .excludedApplication }
        let listed = windows.first { $0.id == target.window }
        if let reason = ActionContext.windowOwnerDenial(listed, excluded: excluded) { return check.outcome(false, otherwise: reason) }

        return Self.postCommandClick(at: point, check: check, capturedInput: input, inputStamp: inputStamp, canClick: {
            check.context.enter(.verify)
            defer { check.context.trace?.mark("verify.end") }
            let hit = capture(point, check)()
            guard hit == target, target.matchesStack(windows, stack(point)) else {
                return check.reject(.targetChanged)
            }
            return check.allowed(trusted: trusted, foreground: foreground)
        }, post: post)
    }

    static func postCommandClick(at point: CGPoint, check: DispatchCheck,
                                 capturedInput: CloseWindowEnvironment.InputStamp = CloseWindowEnvironment.inputStamp(),
                                 inputStamp: () -> CloseWindowEnvironment.InputStamp = CloseWindowEnvironment.inputStamp,
                                 canClick: () -> Bool,
                                 post: (CGEvent) -> Void = ShortcutRoutingPlatform.postGlobal) -> GestureOutcome {
        guard check.current() else { return check.outcome(false, otherwise: .cancelled) }
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else {
            return check.outcome(false, otherwise: .eventCreationFailed)
        }
        guard canClick(), check.context.canCommandClick?() != false,
              check.permitsPointerWrite(since: capturedInput, read: inputStamp) else {
            return check.outcome(false, otherwise: .targetChanged)
        }
        // Command belongs to this mouse pair only. Once down is posted, always send its up.
        check.context.enter(.send)
        check.context.trace?.mark("click.begin")
        for event in [down, up] {
            event.flags = .maskCommand
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.eventSourceUserData, value: eventTag)
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            post(event)
        }
        check.context.trace?.mark("click.end")
        return .sent
    }
}
