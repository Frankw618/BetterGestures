import CoreGraphics
import Foundation
import GestureCore
import IOKit.hidsystem
import Testing
import os
@testable import BetterGestures

struct PointerActionTests {
    @Test(arguments: [false, true])
    func aFocusedPanelReceivesItsKeyWhileAnotherProcessIsFrontmost(borrowed: Bool) throws {
        let target = PendingWindowShortcut.Window(id: 101, pid: 7)
        var reason: GestureOutcome?
        var edges: [CGEventType] = []
        let sent = ShortcutSender.postShortcut(try KeyShortcut(parsing: "cmd+w"),
            heldFlags: borrowed ? .maskCommand : [], beforeKey: { ownsModifiers in
                #expect(ownsModifiers == !borrowed)
                reason = ShortcutSender.focusedKeyFailure(target: target, until: .now() + .seconds(1),
                    hasFocus: { _ in true }, liveTarget: { _ in
                        PointerClickTarget(window: target.id, foregroundPID: 99, foregroundBundleID: "other.frontmost")
                    })
                return reason == nil
            }, keyboard: { _ in .init(keyIsPhysicallyDown: borrowed, sessionFlags: .maskCommand,
                                      hardwareFlags: borrowed ? .maskCommand : []) },
            post: { edges.append($0.type) })
        #expect(sent && reason == nil)
        #expect(edges == (borrowed ? [.keyDown, .keyUp] : [.flagsChanged, .keyDown, .keyUp, .flagsChanged]))
    }

    @Test(arguments: [false, true])
    func aPanelLosingFocusStillCancelsAndReleasesOnlyOwnedModifiers(borrowed: Bool) throws {
        let target = PendingWindowShortcut.Window(id: 101, pid: 7)
        var reason: GestureOutcome?
        var edges: [CGEventType] = []
        let sent = ShortcutSender.postShortcut(try KeyShortcut(parsing: "cmd+w"),
            heldFlags: borrowed ? .maskCommand : [], beforeKey: { _ in
                reason = ShortcutSender.focusedKeyFailure(target: target, until: .now() + .seconds(1),
                    hasFocus: { _ in false }, liveTarget: { _ in
                        Issue.record("A failed focus proof must stop before reading the pointer target")
                        return PointerClickTarget(window: target.id, foregroundPID: 99, foregroundBundleID: "other.frontmost")
                    })
                return reason == nil
            }, keyboard: { _ in .init(keyIsPhysicallyDown: borrowed, sessionFlags: .maskCommand,
                                      hardwareFlags: borrowed ? .maskCommand : []) },
            post: { edges.append($0.type) })
        #expect(!sent && reason == .focusFailed)
        #expect(edges == (borrowed ? [] : [.flagsChanged, .flagsChanged]))
    }

    @Test(arguments: [GestureOutcome.targetChanged, .permissionDenied, .excludedApplication])
    func plainKeyRechecksSystemStateAfterClaimingCommand(denial: GestureOutcome) throws {
        let context = ActionContext(excludedBundleIDs: ["excluded"], frontmostPID: 10,
                                    requiresOriginalForeground: true, isCurrent: { true })
        let claimed = OSAllocatedUnfairLock(initialState: false)
        var edges: [CGEventType] = []
        let outcome = ShortcutSender.postPlainShortcut(try KeyShortcut(parsing: "cmd+w"), context: context,
            until: .now() + .seconds(2), heldFlags: [], trusted: {
                !(denial == .permissionDenied && claimed.withLock { $0 })
            }, foreground: {
                guard claimed.withLock({ $0 }) else { return (10, "original") }
                return (denial == .targetChanged ? 20 : 10, denial == .excludedApplication ? "excluded" : "original")
            }, keyboard: { _ in .init(keyIsPhysicallyDown: false, sessionFlags: .maskCommand, hardwareFlags: []) },
            postEvent: { event in
                edges.append(event.type)
                claimed.withLock { $0 = true } // The workspace notification hasn't arrived.
            })
        #expect(outcome == denial)
        #expect(edges == [.flagsChanged, .flagsChanged])
    }

    @Test(arguments: [false, true])
    func coveringTheTargetDuringTheFinalAXFocusReadCancelsTheKey(borrowed: Bool) throws {
        let original = PendingWindowShortcut.Window(id: 101, pid: 7)
        var hit: CGWindowID = original.id
        var reason: GestureOutcome?
        var edges: [CGEventType] = []
        let sent = ShortcutSender.postShortcut(try KeyShortcut(parsing: "cmd+w"), heldFlags: borrowed ? .maskCommand : [],
            beforeKey: { ownsModifiers in
                #expect(ownsModifiers == !borrowed)
                reason = ShortcutSender.focusedKeyFailure(target: original, until: .now() + .seconds(1), hasFocus: { _ in
                    hit = 202 // Another window covers the point; the intended AX window still has keyboard focus.
                    return true
                }, liveTarget: { _ in PointerClickTarget(window: hit, foregroundPID: original.pid, foregroundBundleID: "original") })
                return reason == nil
            }, keyboard: { _ in .init(keyIsPhysicallyDown: false, sessionFlags: .maskCommand, hardwareFlags: []) },
            post: { edges.append($0.type) })
        #expect(!sent && reason == .targetChanged)
        #expect(edges == (borrowed ? [] : [.flagsChanged, .flagsChanged]))
    }

    @Test func aStalledFinalRecipientCheckReleasesCommandBeforeTheOverallDeadline() throws {
        let queue = DispatchQueue(label: "PointerActionTests.blocked-recipient")
        let unblock = DispatchSemaphore(value: 0)
        queue.async { _ = unblock.wait(timeout: .now() + .seconds(2)) }
        defer { unblock.signal() }
        var edges: [CGEventType] = []
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 10, requiresOriginalForeground: true, isCurrent: { true })
        let deadline = DispatchTime.now() + .seconds(4)
        let result = ShortcutSender.postPlainShortcut(try KeyShortcut(parsing: "cmd+w"), context: context, until: deadline,
            heldFlags: [], trusted: { true }, foreground: { (10, "original") },
            keyboard: { _ in .init(keyIsPhysicallyDown: false, sessionFlags: .maskCommand, hardwareFlags: []) },
            validationQueue: queue, postEvent: { edges.append($0.type) })
        #expect(result == .timedOut)
        #expect(DispatchTime.now() < deadline)
        #expect(edges == [.flagsChanged, .flagsChanged])
    }

    @Test func revokingActionDuringCommandLeadCancelsMouseButReleasesCommand() throws {
        let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: []))
        var permitted = true
        var posted: [CGEventType] = []
        let sent = ShortcutSender.postCommandClick(events, permitsInput: { permitted }, pause: { _ in permitted = false },
                                                  keyboard: { _ in .init(keyIsPhysicallyDown: false,
                                                                         sessionFlags: .maskCommand, hardwareFlags: []) },
                                                  post: { posted.append($0.type) })
        #expect(!sent)
        #expect(posted == [.flagsChanged, .flagsChanged])
    }

    @Test(arguments: [CGEventType.flagsChanged, .keyDown])
    func revocationReleasesOnlyInputThatHasAlreadyStarted(after edge: CGEventType) throws {
        let shortcut = try KeyShortcut(parsing: "cmd+w")
        var permitted = true
        var posted: [CGEventType] = []
        let sent = ShortcutSender.postShortcut(shortcut, heldFlags: [], beforeModifiers: { permitted }, beforeKey: { _ in permitted },
                                              keyboard: { _ in .init(keyIsPhysicallyDown: false,
                                                                     sessionFlags: .maskCommand, hardwareFlags: []) }) {
            posted.append($0.type)
            if $0.type == edge { permitted = false }
        }
        #expect(sent == (edge == .keyDown))
        #expect(posted == (edge == .keyDown ? [.flagsChanged, .keyDown, .keyUp, .flagsChanged] : [.flagsChanged, .flagsChanged]))
    }

    @Test func commandClickHoldsCommandAcrossOneClickAtThePointer() throws {
        // A display arranged to the left of the main display has negative global X coordinates.
        let point = CGPoint(x: -682, y: 195)
        let events = try #require(ShortcutSender.commandClickEvents(at: point, heldFlags: []))
        try #require(events.map(\.type) == [.flagsChanged, .leftMouseDown, .leftMouseUp, .flagsChanged])
        #expect(events[0].getIntegerValueField(.keyboardEventKeycode) == 55)
        #expect(events[0].flags == .maskCommand)
        #expect(events[3].getIntegerValueField(.keyboardEventKeycode) == 55)
        #expect(events[3].flags.isEmpty)
        for event in events[1...2] {
            #expect(event.location == point)
            #expect(event.flags == .maskCommand)
            #expect(event.getIntegerValueField(.mouseEventButtonNumber) == Int64(CGMouseButton.left.rawValue))
            #expect(event.getIntegerValueField(.mouseEventClickState) == 1)
            #expect(event.getIntegerValueField(.eventSourceUserData) == ShortcutSender.commandClickEventTag)
        }
    }

    @Test func commandClickLeavesAnAlreadyHeldCommandKeyDown() throws {
        let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: .maskCommand))
        #expect(events.map(\.type) == [.leftMouseDown, .leftMouseUp])
        #expect(events.map(\.flags) == [.maskCommand, .maskCommand])
    }

    @Test func commandClickPreservesOtherModifiersOnTheKeyboard() throws {
        let held: CGEventFlags = [.maskShift, .maskAlphaShift]
        let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: held))
        // The action is still a Command-only click, even when Shift is held on the keyboard.
        #expect(events.map(\.flags) == [held.union(.maskCommand), .maskCommand, .maskCommand, held])
    }

    @Test func generatedCommandLeadsTheClickAndReleasesWithCurrentKeyboardFlags() throws {
        let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: .maskShift))
        var clock: CGEventTimestamp = 100
        var pauses: [TimeInterval] = []
        var posted: [CGEvent] = []
        ShortcutSender.postCommandClick(events, pause: { seconds in
            pauses.append(seconds)
            clock += CGEventTimestamp(seconds * 1_000_000_000)
        }, keyboard: { _ in
            // Shift was released and the right Command and Option keys were pressed during the lead.
            .init(keyIsPhysicallyDown: false, sessionFlags: [.maskCommand, .maskAlternate],
                  hardwareFlags: [.maskCommand, .maskAlternate])
        }, now: { clock }, post: { posted.append($0) })

        #expect(pauses == [0.080])
        #expect(posted.map(\.type) == [.flagsChanged, .leftMouseDown, .leftMouseUp, .flagsChanged])
        #expect(posted.map(\.timestamp) == [100, 80_000_100, 80_000_100, 80_000_100])
        #expect(posted.map(\.flags) == [[.maskShift, .maskCommand], .maskCommand, .maskCommand,
                                      [.maskCommand, .maskAlternate]])
    }

    @Test func physicalCommandHasNoLeadAndNoArtificialRelease() throws {
        let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: .maskCommand))
        var posted: [CGEventType] = []
        ShortcutSender.postCommandClick(events, pause: { _ in Issue.record("Unexpected delay") }, keyboard: { _ in
            Issue.record("Unexpected release")
            return .init(keyIsPhysicallyDown: true, sessionFlags: .maskCommand, hardwareFlags: .maskCommand)
        }, post: { posted.append($0.type) })
        #expect(posted == [.leftMouseDown, .leftMouseUp])
    }

    @Test func leftCommandPressedDuringTheLeadStaysDown() throws {
        let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: []))
        var posted: [CGEventType] = []
        ShortcutSender.postCommandClick(events, pause: { _ in }, keyboard: { _ in
            .init(keyIsPhysicallyDown: true, sessionFlags: .maskCommand, hardwareFlags: .maskCommand)
        },
                                       post: { posted.append($0.type) })
        #expect(posted == [.flagsChanged, .leftMouseDown, .leftMouseUp])
    }

    @Test func windowChangeDuringCommandLeadCancelsMousePairAndRestoresSoftwareHeldShift() throws {
        let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: .maskShift))
        var stillHitsOriginal = true
        var posted: [CGEvent] = []
        let sent = ShortcutSender.postCommandClick(events, canClick: { stillHitsOriginal },
                                                  pause: { _ in stillHitsOriginal = false },
                                                  keyboard: { _ in .init(keyIsPhysicallyDown: false,
                                                                         sessionFlags: [.maskShift, .maskCommand],
                                                                         hardwareFlags: []) },
                                                  post: { posted.append($0) })
        #expect(!sent)
        #expect(posted.map(\.type) == [.flagsChanged, .flagsChanged])
        #expect(posted.map(\.flags) == [[.maskShift, .maskCommand], .maskShift])
    }

    @Test func replacementWhileQueuedDoesNotSendAnyInputOrDelay() throws {
        let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: []))
        let sent = ShortcutSender.postCommandClick(events, canClick: { false },
                                                  pause: { _ in Issue.record("Unexpected delay") },
                                                  post: { _ in Issue.record("Unexpected input") })
        #expect(!sent)
    }

    @Test(arguments: [false, true])
    func replacementWhilePreparingClickCancelsWithEitherCommandState(ownsCommand: Bool) throws {
        let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: ownsCommand ? [] : .maskCommand))
        var originalWindow = true
        var posted = [CGEventType]()
        func prepare() -> [CGEvent] {
            originalWindow = false
            return events
        }
        let sent = ShortcutSender.postCommandClick(prepare(), canClick: { originalWindow }, pause: { _ in },
            keyboard: { _ in .init(keyIsPhysicallyDown: false, sessionFlags: .maskCommand, hardwareFlags: []) },
            post: { posted.append($0.type) })
        #expect(!sent)
        #expect(posted == (ownsCommand ? [.flagsChanged, .flagsChanged] : []))
    }

    @Test func shortRemainingBudgetAllowsOnlyAClickThatNeedsNoLead() throws {
        let deadline = DispatchTime(uptimeNanoseconds: 100_000_000)
        for flags: CGEventFlags in [[], .maskCommand] {
            let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: flags))
            var posted: [CGEventType] = []
            let sent = ShortcutSender.postCommandClick(events, deadline: deadline,
                                                      pause: { _ in Issue.record("Unexpected delay") },
                                                      now: { 21_000_000 }, post: { posted.append($0.type) })
            #expect(sent == flags.contains(.maskCommand))
            #expect(posted == (sent ? [.leftMouseDown, .leftMouseUp] : []))
        }
    }

    @Test func shortcutBorrowsHeldCommandAndReleasesOnlyTheShiftItPressed() throws {
        let shortcut = try KeyShortcut(parsing: "cmd+shift+t")
        let flags: CGEventFlags = [.maskCommand, .maskAlternate]
        var events: [CGEvent] = []
        let sent = ShortcutSender.postShortcut(shortcut, heldFlags: flags, keyboard: { key in
            #expect(key == 56)
            return .init(keyIsPhysicallyDown: false, sessionFlags: flags.union(.maskShift), hardwareFlags: [])
        }, post: { events.append($0) })
        #expect(sent)
        #expect(events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
        #expect(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [56, 17, 17, 56])
        #expect(events.map(\.flags) == [flags.union(.maskShift), [.maskCommand, .maskShift],
                                      [.maskCommand, .maskShift], flags])
    }

    @Test func recordedKeypadAndExtendedFunctionKeysKeepTheirFlagsOnBothEdges() {
        let cases: [(UInt16, CGEventFlags)] = [
            (18, []), (83, .maskNumericPad), (95, .maskNumericPad),
            (64, .maskSecondaryFn), (79, .maskSecondaryFn), (80, .maskSecondaryFn), (90, .maskSecondaryFn),
            (123, [.maskNumericPad, .maskSecondaryFn]),
        ]
        for (code, intrinsic) in cases {
            let shortcut = KeyShortcut(modifiers: .command, keyCode: code)
            var delivered: [CGEventFlags] = []
            #expect(ShortcutSender.postShortcut(shortcut, heldFlags: .maskCommand) { delivered.append($0.flags) })
            #expect(delivered == [intrinsic.union(.maskCommand), intrinsic.union(.maskCommand)])
        }
    }

    @Test func shortcutReleasesOwnedModifiersInReverseWithoutResurrectingThem() throws {
        let shortcut = try KeyShortcut(parsing: "ctrl+cmd+right")
        var posted: [CGEvent] = []
        let rightCommand = CGEventFlags(rawValue: UInt64(NX_DEVICERCMDKEYMASK))
        let leftControl = CGEventFlags(rawValue: UInt64(NX_DEVICELCTLKEYMASK))
        let external: CGEventFlags = [.maskShift, rightCommand, .maskCommand]
        #expect(ShortcutSender.postShortcut(shortcut, heldFlags: .maskShift, keyboard: { _ in
            .init(keyIsPhysicallyDown: false, sessionFlags: external.union([leftControl, .maskControl]), hardwareFlags: [])
        }, post: { posted.append($0) }))
        #expect(posted.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [59, 55, 124, 124, 55, 59])
        #expect(posted[2].flags == [.maskCommand, .maskControl, .maskNumericPad, .maskSecondaryFn])
        #expect(posted.suffix(2).map(\.flags) == [external.union(.maskControl), external])
    }

    @Test func physicalTakeoverAlsoPreventsAnArtificialReleaseForShortcuts() throws {
        let shortcut = try KeyShortcut(parsing: "cmd+t")
        var posted: [CGEventType] = []
        #expect(ShortcutSender.postShortcut(shortcut, heldFlags: [], keyboard: { _ in
            .init(keyIsPhysicallyDown: true, sessionFlags: .maskCommand, hardwareFlags: .maskCommand)
        }, post: { posted.append($0.type) }))
        #expect(posted == [.flagsChanged, .keyDown, .keyUp])
    }
}
