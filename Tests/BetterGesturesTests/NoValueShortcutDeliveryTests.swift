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
                }, sameElement: ==, canContinue: current)
            return WindowFocus.evaluate(target: .init(element: target, kind: .window),
                systemFocus: { .unavailable(.noValue) }, resolver: resolver,
                legacyFocus: {
                    Issue.record("Missing controls must use the distinct no-value proof")
                    return .different
                }, noValueFocus: {
                    reader.evaluate(target: self.target, sameElement: ==, canContinue: current)
                })
        }

        var liveTarget: PointerClickTarget {
            .init(window: target.id, foregroundPID: target.pid, foregroundBundleID: "fixture.receiver")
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
    func aProvedNoValueWindowReceivesTheCompleteChord(borrowed: Bool) throws {
        let focus = FocusState()
        try #require(focus.evaluate() == .matched)
        var reason: GestureOutcome?
        var events: [CGEvent] = []

        let sent = ShortcutSender.postShortcut(try KeyShortcut(parsing: "cmd+w"),
            heldFlags: borrowed ? .maskCommand : [], beforeKey: { ownsModifiers in
                #expect(ownsModifiers == !borrowed)
                reason = ShortcutSender.focusedKeyFailure(target: focus.target, until: .now() + .seconds(1),
                    hasFocus: { focus.evaluate(until: $0) == .matched },
                    liveTarget: { _ in focus.liveTarget })
                return reason == nil
            }, keyboard: { _ in keyboardState(borrowed: borrowed) },
            post: { events.append($0) })

        #expect(sent && reason == nil)
        #expect(focus.evaluations == 2)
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

    @Test(arguments: [false, true])
    func aSiblingBecomingKeyInvalidatesTheEarlierNoValueProof(borrowed: Bool) throws {
        let focus = FocusState()
        try #require(focus.evaluate() == .matched)
        var reason: GestureOutcome?
        var events: [CGEvent] = []

        let sent = ShortcutSender.postShortcut(try KeyShortcut(parsing: "cmd+w"),
            heldFlags: borrowed ? .maskCommand : [], beforeKey: { _ in
                // Borrowed Command has no synthetic press at which to change the recipient.
                if borrowed { focus.selectSibling() }
                reason = ShortcutSender.focusedKeyFailure(target: focus.target, until: .now() + .seconds(1),
                    hasFocus: { focus.evaluate(until: $0) == .matched }, liveTarget: { _ in
                        Issue.record("A rejected key-window proof must stop before the pointer query")
                        return focus.liveTarget
                    })
                return reason == nil
            }, keyboard: { _ in keyboardState(borrowed: borrowed) }, post: { event in
                events.append(event)
                if event.type == .flagsChanged && event.flags.contains(.maskCommand) {
                    focus.selectSibling()
                }
            })

        #expect(!sent && reason == .focusFailed)
        #expect(focus.evaluations == 2)
        #expect(events.map(\.type) == (borrowed ? [] : [.flagsChanged, .flagsChanged]))
        if !borrowed {
            #expect(events.first?.flags == .maskCommand)
            #expect(events.last?.flags.isEmpty == true)
        }
    }

    @Test(arguments: [false, true])
    func anExpiredFinalBudgetCancelsANoValueShortcutAndReleasesOwnedCommand(borrowed: Bool) throws {
        let focus = FocusState()
        try #require(focus.evaluate() == .matched)
        var reason: GestureOutcome?
        var events: [CGEvent] = []

        let sent = ShortcutSender.postShortcut(try KeyShortcut(parsing: "cmd+w"),
            heldFlags: borrowed ? .maskCommand : [], beforeKey: { _ in
                reason = ShortcutSender.focusedKeyFailure(target: focus.target, until: .now() - .milliseconds(1),
                    hasFocus: { _ in
                        Issue.record("An expired final budget must not start AX reads")
                        return true
                    }, liveTarget: { _ in
                        Issue.record("An expired final budget must not query the pointer")
                        return focus.liveTarget
                    })
                return reason == nil
            }, keyboard: { _ in keyboardState(borrowed: borrowed) },
            post: { events.append($0) })

        #expect(!sent && reason == .timedOut)
        #expect(focus.evaluations == 1)
        #expect(events.map(\.type) == (borrowed ? [] : [.flagsChanged, .flagsChanged]))
        if !borrowed {
            #expect(events.first?.flags == .maskCommand)
            #expect(events.last?.flags.isEmpty == true)
        }
    }
}
