import ApplicationServices
import CoreGraphics
import Dispatch
import GestureCore
import Testing
@testable import BetterGestures

struct NoValueShortcutDeliveryTests {
    private final class FocusState {
        typealias Window = PendingWindowShortcut.Window

        let target = Window(id: 101, pid: 7)
        var keyWindow = Window(id: 101, pid: 7)
        var evaluations = 0

        func evaluate(until deadline: DispatchTime = .distantFuture) -> WindowFocusResult {
            evaluations += 1
            let current = { DispatchTime.now() < deadline }
            let reader = WindowNoValueFocus<Window>(
                frontmost: { .value(true) },
                focusedElement: { .unavailable(.noValue) },
                focusedWindow: { .value(self.keyWindow) },
                subrole: { .value(kAXStandardWindowSubrole) },
                modal: { .value(false) },
                minimized: { .value(false) })
            let resolver = WindowSurfaceResolver<Window>(
                role: { _ in
                    Issue.record("An absent system focused element has no surface to resolve")
                    return .unavailable(.noValue)
                },
                elementAttribute: { _, _ in
                    Issue.record("The no-value proof must not traverse a control hierarchy")
                    return .unavailable(.noValue)
                }, canContinue: current)
            return WindowFocus.evaluate(matches: { $0.element == self.target }, isOrdinaryTarget: { true },
                systemFocus: { .unavailable(.noValue) }, resolver: resolver,
                legacyFocus: {
                    Issue.record("Missing controls must use the distinct no-value proof")
                    return .different
                }, noValueFocus: {
                    reader.evaluate(target: self.target, sameElement: ==, canContinue: current)
                })
        }

        func selectSibling() {
            keyWindow = Window(id: 102, pid: target.pid)
        }
    }

    private func keyboardState(borrowed: Bool) -> ShortcutSender.ModifierState {
        .init(keyIsPhysicallyDown: borrowed, sessionFlags: .maskCommand,
              hardwareFlags: borrowed ? .maskCommand : [])
    }

    @Test(arguments: [false, true])
    func anOrdinaryNoValueWindowReceivesTheChordAfterOneProof(borrowed: Bool) throws {
        let focus = FocusState()
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: focus.target.pid,
                                    requiresOriginalForeground: false, isCurrent: { true })
        var events: [CGEvent] = []
        let result = ShortcutSender.postFocusedShortcut(try KeyShortcut(parsing: "cmd+w"), context: context,
            until: .now() + .seconds(1), heldFlags: { borrowed ? .maskCommand : [] },
            focus: { _, _ in focus.evaluate() == .matched }, trusted: { true }, foreground: { (focus.target.pid, "receiver") },
            keyboard: { _ in keyboardState(borrowed: borrowed) }, post: { events.append($0) })

        #expect(result == .sent)
        #expect(focus.evaluations == 1)
        #expect(events.map(\.type) == (borrowed
            ? [.keyDown, .keyUp]
            : [.flagsChanged, .keyDown, .keyUp, .flagsChanged]))
        let keys = events.filter { $0.type == .keyDown || $0.type == .keyUp }
        #expect(keys.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [13, 13])
        #expect(keys.allSatisfy { $0.flags == .maskCommand })
        if !borrowed {
            #expect(events.first?.flags == .maskCommand)
            #expect(events.last?.flags.isEmpty == true)
        }
    }

    @Test func aNoValueWindowThatCannotBecomeKeyReceivesNoModifierOrMainKey() throws {
        let focus = FocusState()
        focus.selectSibling()
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: focus.target.pid,
                                    requiresOriginalForeground: false, isCurrent: { true })
        let result = try ShortcutSender.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"), context: context,
            until: .now() + .seconds(1), heldFlags: { [] }, focus: { current, _ in
                WindowFocus.ensure(isCurrent: current, readFocus: { focus.evaluate() }, activate: { false }, wait: {})
            }, trusted: { true }, foreground: { (focus.target.pid, "receiver") },
            post: { _ in Issue.record("A sibling cannot inherit the target's chord") })
        #expect(result == .focusFailed)
        #expect(focus.evaluations == 1)
    }

    @Test func anExpiredGestureDoesNotReadFocusOrClaimCommand() throws {
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 7,
                                    requiresOriginalForeground: false, isCurrent: { true })
        let result = try ShortcutSender.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"), context: context,
            until: .now() - .milliseconds(1), heldFlags: { [] }, focus: { _, _ in
                Issue.record("An expired gesture must not start focus reads")
                return false
            }, trusted: { true }, foreground: { (7, "receiver") },
            post: { _ in Issue.record("An expired gesture cannot claim Command") })
        #expect(result == .timedOut)
    }
}
