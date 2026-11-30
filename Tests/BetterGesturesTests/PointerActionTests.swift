import ApplicationServices
import CoreGraphics
import Foundation
import GestureCore
import IOKit.hidsystem
import Testing
import os
@testable import BetterGestures

struct PointerActionTests {
    @Test func focusedShortcutsWithoutExclusionsCanRouteWithNoForegroundMetadata() throws {
        var reads = 0
        var sentKeys: [CGEventType] = []
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: nil, requiresOriginalForeground: false,
                                    isCurrent: { true })
        let outcome = try ShortcutSender.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"), context: context,
            until: .now() + .seconds(1), heldFlags: { .maskCommand }, focus: { _, _ in true },
            trusted: { true }, foreground: { reads += 1; return (nil, nil) },
            post: { sentKeys.append($0.type) })
        #expect(outcome == .sent)
        #expect(sentKeys == [.keyDown, .keyUp])
        #expect(reads == 0)
    }

    @Test(arguments: [false, true])
    func foregroundMetadataIsRequiredForExclusionsOrPlainShortcuts(plain: Bool) {
        var reads = 0
        let context = ActionContext(excludedBundleIDs: plain ? [] : ["excluded"], frontmostPID: 7,
                                    requiresOriginalForeground: plain, isCurrent: { true })
        let denial = context.denial(trusted: { true }, foreground: { reads += 1; return (nil, nil) })
        #expect(denial == .targetUnavailable && reads == 1)
    }

    @Test(arguments: [false, true])
    func aCoveredButStillKeyPanelReceivesTheCompleteChordWithOneHitAndOneFocusRead(borrowed: Bool) async throws {
        let panel = PendingWindowShortcut.Window(id: 101, pid: 7)
        let sibling = PendingWindowShortcut.Window(id: 102, pid: 7)
        var stack = [panel, sibling]
        let hits = OSAllocatedUnfairLock(initialState: 0)
        let capture = PendingWindowShortcut.captureTarget(at: CGPoint(x: 150, y: 100), original: stack,
            until: .now() + .seconds(2), hit: { _ in hits.withLock { $0 += 1 }; return panel.id },
            info: { _, _ in [panel.windowRecord()] })
        let captured = await Task.detached { capture() }.value
        let target = try #require(captured).get()
        let resolver = WindowSurfaceResolver<UInt32>(role: { element in
            element == panel.id ? .value(kAXWindowRole) : .unavailable(.noValue)
        }, elementAttribute: { _, _ in
            Issue.record("An already-focused panel does not need attributes of the document under the cursor")
            return .unavailable(.noValue)
        }, hasDirectChild: { _, _ in Issue.record("Panel focus does not need child inspection"); return .unavailable(.unsupported) },
        canContinue: { true })
        // The original window remains key even though something now covers the original point.
        stack = [sibling, panel]
        var reads = 0
        var edges: [CGEventType] = []
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 99, requiresOriginalForeground: false,
                                    isCurrent: { true })
        let outcome = ShortcutSender.postFocusedShortcut(try KeyShortcut(parsing: "cmd+w"), context: context,
            until: .now() + .seconds(1), heldFlags: { borrowed ? .maskCommand : [] }, focus: { current, _ in
                WindowFocus.ensure(isCurrent: current, readFocus: {
                    WindowFocus.evaluate(matches: { $0.element == target.id }, systemFocus: {
                        reads += 1
                        return .value(panel.id)
                    }, resolver: resolver, applicationFocus: { _ in
                        Issue.record("A valid focused surface skips the application lookup")
                        return .different
                    })
                }, activate: { Issue.record("An already-key panel must not be raised"); return false }, wait: {})
            }, trusted: { true }, foreground: { (99, "other.frontmost") },
            keyboard: { _ in .init(keyIsPhysicallyDown: borrowed, sessionFlags: .maskCommand,
                                  hardwareFlags: borrowed ? .maskCommand : []) },
            post: { edges.append($0.type) })
        #expect(stack.first != target)
        #expect(outcome == .sent && reads == 1 && hits.withLock { $0 } == 1)
        #expect(edges == (borrowed ? [.keyDown, .keyUp] : [.flagsChanged, .keyDown, .keyUp, .flagsChanged]))
    }

    @Test(arguments: [false, true])
    func cancellingAfterRoutingReleasesOnlyOwnedModifiers(borrowed: Bool) throws {
        let current = OSAllocatedUnfairLock(initialState: true)
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 7, requiresOriginalForeground: false,
                                    isCurrent: { current.withLock { $0 } })
        var edges: [CGEventType] = []
        let outcome = ShortcutSender.postFocusedShortcut(try KeyShortcut(parsing: "cmd+w"), context: context,
            until: .now() + .seconds(1), heldFlags: {
                if borrowed { current.withLock { $0 = false } }
                return borrowed ? .maskCommand : []
            }, focus: { _, _ in true }, trusted: { true }, foreground: { (7, "test.app") },
            keyboard: { _ in .init(keyIsPhysicallyDown: borrowed, sessionFlags: .maskCommand,
                                  hardwareFlags: borrowed ? .maskCommand : []) }, post: { event in
                edges.append(event.type)
                current.withLock { $0 = false }
            })
        #expect(outcome == .cancelled)
        #expect(edges == (borrowed ? [] : [.flagsChanged, .flagsChanged]))
    }

    @Test func aNewForegroundExclusionDuringWindowLookupPreventsBackgroundActivation() throws {
        let context = ActionContext(excludedBundleIDs: ["excluded"], frontmostPID: 7,
                                    requiresOriginalForeground: false, isCurrent: { true })
        var foreground = "receiver"
        var raised = false
        let result = try ShortcutSender.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"), context: context,
            until: .now() + .seconds(1), focus: { _, permitsActivation in
                foreground = "excluded"
                guard permitsActivation() else { return false }
                raised = true
                return true
            }, trusted: { true }, foreground: { (7, foreground) },
            post: { _ in Issue.record("An excluded app must not receive any input") })
        #expect(result == .excludedApplication)
        #expect(!raised)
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
