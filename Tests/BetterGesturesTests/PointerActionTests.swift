import ApplicationServices
import CoreGraphics
import Foundation
import GestureCore
import IOKit.hidsystem
import Testing
import os
@testable import BetterGestures

struct PointerActionTests {
    @Test(arguments: [true, false])
    func clickBeforeFinalFocusReadCancelsBorrowedAndOwnedChords(borrowed: Bool) throws {
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 12, requiresOriginalForeground: false,
                                    isCurrent: { true })
        let now = CloseWindowEnvironment.inputStamp()
        let prior = CloseWindowEnvironment.InputStamp(leftDown: now.leftDown, rightDown: now.rightDown &- 1,
                                                     otherDown: now.otherDown, keyDown: now.keyDown)
        let result = try ShortcutRouter.postFocusedShortcut(KeyShortcut(parsing: "cmd+]"),
            check: .init(context, .now() + .seconds(1)), heldFlags: { borrowed ? .maskCommand : [] },
            focus: { _, _ in true }, verifyRoute: { true }, capturedInput: prior,
            trusted: { true }, post: { _ in Issue.record("A click preempted this chord") })
        #expect(result == .targetChanged)
    }

    @Test(arguments: [false, true])
    func aDetachedToolbarThatLosesItsHostAfterFocusingEmitsNoKey(holdingCommand: Bool) throws {
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 12, requiresOriginalForeground: false,
                                    isCurrent: { true })
        let check = DispatchCheck(context, .now() + .seconds(1))
        var focusEstablished = false
        var events: [CGEventType] = []
        let result = try ShortcutRouter.postFocusedShortcut(KeyShortcut(parsing: "cmd+t"), check: check,
            heldFlags: { holdingCommand ? .maskCommand : [] },
            focus: { _, _ in focusEstablished = true; return true },
            verifyRoute: { #expect(focusEstablished); return false },
            trusted: { true }, post: { events.append($0.type) })
        #expect(result == .targetChanged)
        #expect(events.isEmpty)
    }

    @Test func focusedShortcutsWithoutExclusionsCanRouteWithNoForegroundMetadata() throws {
        var reads = 0
        var sentKeys: [CGEventType] = []
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: nil, requiresOriginalForeground: false,
                                    isCurrent: { true })
        let outcome = try ShortcutRouter.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"),
            check: .init(context, .now() + .seconds(1)), heldFlags: { .maskCommand }, focus: { _, _ in true },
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
        let outcome = ShortcutRouter.postFocusedShortcut(try KeyShortcut(parsing: "cmd+w"),
            check: .init(context, .now() + .seconds(1)), heldFlags: { borrowed ? .maskCommand : [] }, focus: { current, _ in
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
        let outcome = ShortcutRouter.postFocusedShortcut(try KeyShortcut(parsing: "cmd+w"),
            check: .init(context, .now() + .seconds(1)), heldFlags: {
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
        let result = try ShortcutRouter.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"),
            check: .init(context, .now() + .seconds(1)), focus: { _, permitsActivation in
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
        let outcome = ShortcutRouter.postPlainShortcut(try KeyShortcut(parsing: "cmd+w"), check: DispatchCheck(context, .now() + .seconds(2)), heldFlags: [], trusted: {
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
        let result = ShortcutRouter.postPlainShortcut(try KeyShortcut(parsing: "cmd+w"), check: DispatchCheck(context, deadline),
            heldFlags: [], trusted: { true }, foreground: { (10, "original") },
            keyboard: { _ in .init(keyIsPhysicallyDown: false, sessionFlags: .maskCommand, hardwareFlags: []) },
            validationQueue: queue, postEvent: { edges.append($0.type) })
        #expect(result == .timedOut)
        #expect(DispatchTime.now() < deadline)
        #expect(edges == [.flagsChanged, .flagsChanged])
    }

    @Test(arguments: [CGEventType.flagsChanged, .keyDown])
    func revocationReleasesOnlyInputThatHasAlreadyStarted(after edge: CGEventType) throws {
        let shortcut = try KeyShortcut(parsing: "cmd+w")
        var permitted = true
        var posted: [CGEventType] = []
        let sent = KeyboardEventSender.postShortcut(shortcut, heldFlags: [], beforeModifiers: { permitted }, beforeKey: { _ in permitted },
                                              keyboard: { _ in .init(keyIsPhysicallyDown: false,
                                                                     sessionFlags: .maskCommand, hardwareFlags: []) }) {
            posted.append($0.type)
            if $0.type == edge { permitted = false }
        }
        #expect(sent == (edge == .keyDown))
        #expect(posted == (edge == .keyDown ? [.flagsChanged, .keyDown, .keyUp, .flagsChanged] : [.flagsChanged, .flagsChanged]))
    }

    @Test func commandClickCompletesOneTaggedMousePairWithoutSendingKeyboardEvents() throws {
        let current = OSAllocatedUnfairLock(initialState: true)
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 10, requiresOriginalForeground: true,
                                    isCurrent: { current.withLock { $0 } })
        let check = DispatchCheck(context, .now() + .seconds(1))
        // A display arranged to the left of the main display has negative global X coordinates.
        let point = CGPoint(x: -682, y: 195)
        var posted: [CGEvent] = []
        let outcome = CommandClickSender.postCommandClick(at: point, check: check, canClick: { true }) { event in
            posted.append(event)
            if event.type == .leftMouseDown { current.withLock { $0 = false } }
        }
        #expect(outcome == .sent)
        try #require(posted.map(\.type) == [.leftMouseDown, .leftMouseUp])
        for event in posted {
            #expect(event.location == point)
            #expect(event.flags == .maskCommand)
            #expect(event.getIntegerValueField(.mouseEventButtonNumber) == Int64(CGMouseButton.left.rawValue))
            #expect(event.getIntegerValueField(.mouseEventClickState) == 1)
            #expect(event.getIntegerValueField(.eventSourceUserData) == CommandClickSender.eventTag)
        }
        #expect(posted[0].timestamp <= posted[1].timestamp)
    }

    @Test(arguments: [GestureOutcome.cancelled, .targetChanged, .timedOut])
    func commandClickPostsNoInputWhenItsDispatchIsInvalid(_ reason: GestureOutcome) {
        let current = OSAllocatedUnfairLock(initialState: true)
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 10, requiresOriginalForeground: true,
                                    isCurrent: { current.withLock { $0 } })
        let deadline: DispatchTime = reason == .timedOut ? DispatchTime(uptimeNanoseconds: 1) : .now() + .seconds(1)
        let outcome = CommandClickSender.postCommandClick(at: .zero, check: .init(context, deadline), canClick: {
            #expect(reason != .timedOut)
            // A successful window lookup can finish just as the gesture is revoked.
            if reason == .cancelled { current.withLock { $0 = false } }
            return reason != .targetChanged
        }, post: { _ in Issue.record("Invalid dispatch must emit no input") })
        #expect(outcome == reason)
    }

    @Test func shortcutBorrowsHeldCommandAndReleasesOnlyTheShiftItPressed() throws {
        let shortcut = try KeyShortcut(parsing: "cmd+shift+t")
        let flags: CGEventFlags = [.maskCommand, .maskAlternate]
        var events: [CGEvent] = []
        let sent = KeyboardEventSender.postShortcut(shortcut, heldFlags: flags, keyboard: { key in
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
            #expect(KeyboardEventSender.postShortcut(shortcut, heldFlags: .maskCommand) { delivered.append($0.flags) })
            #expect(delivered == [intrinsic.union(.maskCommand), intrinsic.union(.maskCommand)])
        }
    }

    @Test func shortcutReleasesOwnedModifiersInReverseWithoutResurrectingThem() throws {
        let shortcut = try KeyShortcut(parsing: "ctrl+cmd+right")
        var posted: [CGEvent] = []
        let rightCommand = CGEventFlags(rawValue: UInt64(NX_DEVICERCMDKEYMASK))
        let leftControl = CGEventFlags(rawValue: UInt64(NX_DEVICELCTLKEYMASK))
        let external: CGEventFlags = [.maskShift, rightCommand, .maskCommand]
        #expect(KeyboardEventSender.postShortcut(shortcut, heldFlags: .maskShift, keyboard: { _ in
            .init(keyIsPhysicallyDown: false, sessionFlags: external.union([leftControl, .maskControl]), hardwareFlags: [])
        }, post: { posted.append($0) }))
        #expect(posted.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [59, 55, 124, 124, 55, 59])
        #expect(posted[2].flags == [.maskCommand, .maskControl, .maskNumericPad, .maskSecondaryFn])
        #expect(posted.suffix(2).map(\.flags) == [external.union(.maskControl), external])
    }

    @Test func physicalTakeoverAlsoPreventsAnArtificialReleaseForShortcuts() throws {
        let shortcut = try KeyShortcut(parsing: "cmd+t")
        var posted: [CGEventType] = []
        #expect(KeyboardEventSender.postShortcut(shortcut, heldFlags: [], keyboard: { _ in
            .init(keyIsPhysicallyDown: true, sessionFlags: .maskCommand, hardwareFlags: .maskCommand)
        }, post: { posted.append($0.type) }))
        #expect(posted == [.flagsChanged, .keyDown, .keyUp])
    }
}
