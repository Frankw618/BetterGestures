import ApplicationServices
import WindowFocusKit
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
        var role = kAXWindowRole
        var minimized = false
        var visible = true
        var hideOnFocusReread = false
        var evaluations = 0

        func evaluate(until deadline: DispatchTime = .distantFuture) -> WindowFocusResult {
            evaluations += 1
            var focusReads = 0
            let current = { DispatchTime.now() < deadline }
            let reader = WindowApplicationFocus<Window>(
                frontmost: { .value(true) },
                focusedElement: { .unavailable(.noValue) },
                focusedWindow: {
                    focusReads += 1
                    if self.hideOnFocusReread && focusReads == 2 { self.visible = false }
                    return .value(self.keyWindow)
                },
                role: { _ in .value(self.role) },
                subrole: { _ in .value(kAXSystemDialogSubrole) },
                modal: { _ in .value(true) },
                minimized: { _ in .value(self.minimized) })
            let resolver = WindowSurfaceResolver<Window>(
                role: { _ in
                    Issue.record("An absent system focused element has no surface to resolve")
                    return .unavailable(.noValue)
                },
                elementAttribute: { _, _ in
                    Issue.record("The no-value proof must not traverse a control hierarchy")
                    return .unavailable(.noValue)
                }, hasDirectChild: { _, _ in .unavailable(.unsupported) }, canContinue: current)
            return WindowFocus.evaluate(matches: { $0.element == self.target },
                systemFocus: { .unavailable(.noValue) }, resolver: resolver, applicationFocus: { absence in
                    reader.evaluate(absence: absence, targetMatch: { element, _ in element == self.target ? .numbered : nil },
                                    isOnScreen: { self.visible },
                                    sameElement: ==, canContinue: current)
                })
        }

        func selectSibling() {
            keyWindow = Window(id: 102, pid: target.pid)
        }
    }

    private func keyboardState(borrowed: Bool) -> KeyboardEventSender.ModifierState {
        .init(keyIsPhysicallyDown: borrowed, sessionFlags: .maskCommand,
              hardwareFlags: borrowed ? .maskCommand : [])
    }

    @Test(arguments: [false, true], [kAXWindowRole, kAXSheetRole])
    func aNumberedNoValueSurfaceReceivesTheChordAfterOneProof(borrowed: Bool, role: String) throws {
        let focus = FocusState()
        focus.role = role
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: focus.target.pid,
                                    requiresOriginalForeground: false, isCurrent: { true })
        var events: [CGEvent] = []
        let result = ShortcutRouter.postFocusedShortcut(try KeyShortcut(parsing: "cmd+w"),
            check: .init(context, .now() + .seconds(1)), heldFlags: { borrowed ? .maskCommand : [] },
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
        let result = try ShortcutRouter.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"),
            check: .init(context, .now() + .seconds(1)), heldFlags: { [] }, focus: { current, _ in
                WindowFocus.ensure(isCurrent: current, readFocus: { focus.evaluate() }, activate: { false }, wait: {})
            }, trusted: { true }, foreground: { (focus.target.pid, "receiver") },
            post: { _ in Issue.record("A sibling cannot inherit the target's chord") })
        #expect(result == .focusFailed)
        #expect(focus.evaluations == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func anUnavailableNumberedTargetStopsWithoutRaisingOrSending(minimized: Bool, beginsInSibling: Bool) throws {
        let focus = FocusState()
        if minimized { focus.minimized = true } else { focus.visible = false }
        if beginsInSibling { focus.selectSibling() }
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: focus.target.pid,
                                    requiresOriginalForeground: false, isCurrent: { true })
        var activations = 0
        let result = try ShortcutRouter.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"),
            check: .init(context, .now() + .seconds(1)), focus: { current, _ in
                WindowFocus.ensure(isCurrent: current, readFocus: { focus.evaluate() }, activate: {
                    activations += 1
                    focus.keyWindow = focus.target
                    return true
                }, wait: { Issue.record("A minimized or disappeared target must end the attempt") })
            }, trusted: { true }, foreground: { (focus.target.pid, "receiver") },
            post: { _ in Issue.record("An unavailable target cannot receive even a modifier event") })
        #expect(result == .focusFailed)
        #expect(activations == (beginsInSibling ? 1 : 0))
        #expect(focus.evaluations == activations + 1)
    }

    @Test func anExpiredGestureDoesNotReadFocusOrClaimCommand() throws {
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 7,
                                    requiresOriginalForeground: false, isCurrent: { true })
        let result = try ShortcutRouter.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"),
            check: .init(context, .now() - .milliseconds(1)), heldFlags: { [] }, focus: { _, _ in
                Issue.record("An expired gesture must not start focus reads")
                return false
            }, trusted: { true }, foreground: { (7, "receiver") },
            post: { _ in Issue.record("An expired gesture cannot claim Command") })
        #expect(result == .timedOut)
    }

    @Test func aWindowOrderedOffscreenDuringFocusRereadsReceivesNoEvents() throws {
        let focus = FocusState()
        focus.hideOnFocusReread = true
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: focus.target.pid, requiresOriginalForeground: false,
                                    isCurrent: { true })
        let outcome = try ShortcutRouter.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"),
            check: .init(context, .now() + .seconds(1)), focus: { current, _ in
                WindowFocus.ensure(isCurrent: current, readFocus: { focus.evaluate() }, activate: {
                    Issue.record("An offscreen target cannot be raised"); return false
                }, wait: {})
            }, trusted: { true }, post: { _ in Issue.record("The disappeared window cannot receive input") })
        #expect(outcome == .focusFailed && focus.evaluations == 1 && !focus.visible)
    }
}
