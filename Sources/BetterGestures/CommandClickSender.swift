import AppKit
import WindowFocusKit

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
    var website: @Sendable (CGPoint, WindowIdentity, DispatchCheck) -> WebsiteClick.Observation = WebsiteClick.page
    var waitForWebsite: @Sendable () -> Void = {
        if !Thread.isMainThread { Thread.sleep(forTimeInterval: 0.015) }
    }
    var postPair: @Sendable (CGEvent, CGEvent) -> Bool = ShortcutRoutingPlatform.postClick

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
        if listed == nil, let bundle = target.foregroundBundleID, BrowserApplication(rawValue: bundle) != nil {
            return check.outcome(false, otherwise: .targetUnavailable)
        }
        if let reason = ActionContext.windowOwnerDenial(listed, excluded: excluded) { return check.outcome(false, otherwise: reason) }

        func stillTargetingWindow() -> Bool {
            let hit = capture(point, check)()
            guard hit == target, target.matchesStack(windows, stack(point)) else {
                return check.reject(.targetChanged)
            }
            return check.allowed(trusted: trusted, foreground: foreground)
        }

        // Share a single retry between discovery and confirmation. Preserve the
        // gesture's original deadline. No retry ever follows an emitted button.
        var retried = false
        func observation() -> WebsiteClick.Observation {
            guard let listed else { return .ordinary }
            let sample = website(point, listed, check)
            guard case .unavailable(let known) = sample, !retried, check.current(),
                  DispatchTime.now() + .milliseconds(15) < check.deadline else { return sample }
            retried = true
            waitForWebsite()
            guard check.current(), check.context.canCommandClick?() != false,
                  check.unchangedInput(since: input, read: inputStamp), stillTargetingWindow() else {
                return .targetChanged
            }
            let next = website(point, listed, check)
            if let known, next != .page(known) { return .targetChanged }
            return next
        }
        let page = observation()
        let middle: Bool
        switch page {
        case .ordinary: middle = false
        case .page(let url): middle = WebsiteClick.usesMiddleButton(url)
        case .unavailable: return check.outcome(false, otherwise: .targetUnavailable)
        case .targetChanged: return check.outcome(false, otherwise: .targetChanged)
        }
        return Self.postCommandClick(at: point, check: check, middle: middle, capturedInput: input, inputStamp: inputStamp, canClick: {
            check.context.enter(.verify)
            defer { check.context.trace?.mark("verify.end") }
            if middle, observation() != page { return check.reject(.targetChanged) }
            guard stillTargetingWindow() else { return false }
            return !retried || check.unchangedInput(since: input, read: inputStamp)
        }, postPair: postPair)
    }

    static func postCommandClick(at point: CGPoint, check: DispatchCheck,
                                 middle: Bool = false,
                                 capturedInput: CloseWindowEnvironment.InputStamp = CloseWindowEnvironment.inputStamp(),
                                 inputStamp: () -> CloseWindowEnvironment.InputStamp = CloseWindowEnvironment.inputStamp,
                                 canClick: () -> Bool,
                                 postPair: (CGEvent, CGEvent) -> Bool) -> GestureOutcome {
        guard check.current() else { return check.outcome(false, otherwise: .cancelled) }
        let button: CGMouseButton = middle ? .center : .left
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(mouseEventSource: source, mouseType: middle ? .otherMouseDown : .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: button),
              let up = CGEvent(mouseEventSource: source, mouseType: middle ? .otherMouseUp : .leftMouseUp,
                               mouseCursorPosition: point, mouseButton: button) else {
            return check.outcome(false, otherwise: .eventCreationFailed)
        }
        guard canClick(), check.context.canCommandClick?() != false,
              check.permitsPointerWrite(since: capturedInput, read: inputStamp) else {
            return check.outcome(false, otherwise: .targetChanged)
        }
        for event in [down, up] {
            event.flags = middle ? [] : .maskCommand
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.eventSourceUserData, value: eventTag)
        }
        check.context.enter(.send)
        check.context.trace?.mark("click.begin")
        let sent = postPair(down, up)
        check.context.trace?.mark("click.end")
        return sent ? .sent : .eventCreationFailed
    }
}
