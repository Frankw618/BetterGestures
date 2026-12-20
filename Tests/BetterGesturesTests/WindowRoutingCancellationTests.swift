import ApplicationServices
import WindowFocusKit
import Dispatch
import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

struct WindowRoutingCancellationTests {
    @Test func anIdleContinuationDoesNotKeepTheCompletedGestureAlive() {
        final class Marker: Sendable {}
        weak var retained: Marker?
        let valid: @Sendable () -> Bool
        do {
            let marker = Marker()
            retained = marker
            let action = ActionContext(excludedBundleIDs: [], frontmostPID: 10, requiresOriginalForeground: false,
                closeCompletion: { _ in withExtendedLifetime(marker) {} }, isCurrent: { true })
            valid = action.isCurrent
        }
        #expect(valid())
        #expect(retained == nil)
    }

    @Test func accessibilityLossRetiresEveryOlderActionAndOnlyThoseActions() {
        let access = AccessibilityRevocations()
        func action() -> ActionContext {
            ActionContext(excludedBundleIDs: [], frontmostPID: 10, requiresOriginalForeground: false,
                          revocations: access, isCurrent: { true })
        }
        let first = action(), overlapping = action()
        for status in [AXError.success, .noValue, .attributeUnsupported, .invalidUIElement, .cannotComplete] {
            #expect(access.observe(status) == status)
            #expect(first.isCurrent() && overlapping.isCurrent())
        }
        access.observe(.apiDisabled, current: false)
        #expect(first.isCurrent())
        access.observe(.apiDisabled)
        let fresh = action()
        for prior in [first, overlapping] {
            #expect(!prior.isCurrent())
            #expect(prior.denial(trusted: { true }) == .permissionDenied)
            let check = DispatchCheck(prior, .now() + .seconds(1))
            #expect(!check.current())
            #expect(check.outcome(false, otherwise: .focusFailed) == .permissionDenied)
        }
        #expect(fresh.denial(trusted: { true }) == nil)
        #expect(fresh.isCurrent())
    }

    @Test func revocationAfterAModifierStillReleasesOurModifierWithoutTheActionKey() {
        let access = AccessibilityRevocations()
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 10, requiresOriginalForeground: false,
                                    revocations: access, isCurrent: { true })
        var edges = [CGEventType]()
        let result = ShortcutRouter.postFocusedShortcut(.init(modifiers: .command, keyCode: 17),
            check: .init(context, .now() + .seconds(1)), heldFlags: { [] },
            focus: { _, _ in true }, verifyRoute: { true }, trusted: { true },
            keyboard: { _ in .init(keyIsPhysicallyDown: false, sessionFlags: .maskCommand, hardwareFlags: []) },
            post: { event in
                edges.append(event.type)
                if edges.count == 1 { access.observe(.apiDisabled) }
            })
        #expect(result == .permissionDenied)
        #expect(edges == [.flagsChanged, .flagsChanged])
    }

    private func event(_ id: UInt64, action: GestureAction) -> TouchPipeline.Event {
        .init(id: id, date: Date(), gesture: .threeFingerTap, action: action, outcome: .pending,
              timing: .init(recognition: 0))
    }

    @Test func turningReturnOffThenOnDoesNotSwallowAnAlreadyQueuedClose() throws {
        let action = GestureAction.focusedShortcut(.commandW)
        let sent = OSAllocatedUnfairLock(initialState: 0)
        let done = DispatchSemaphore(value: 0)
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(1), captureAction: { original, context, _ in
            #expect(original == action && context.isCurrent())
            #expect(!context.returnIsCurrent())
            return { sent.withLock { $0 += 1 }; return .sent }
        }, logger: DebugLogger())
        dispatcher.setEventHandler { event in
            #expect(event.outcome == .sent && event.timing.focusReturn == nil)
            done.signal()
        }
        let work = dispatcher.reserve(event(1, action: action), action: action, recognizedAt: .now(),
                                      excludedBundleIDs: [], debug: false)
        dispatcher.updateCloseReturn(false)
        dispatcher.updateCloseReturn(true)
        work()
        try #require(done.wait(timeout: .now() + 1) == .success)
        #expect(sent.withLock { $0 } == 1)
    }

    @Test func aReturnBetweenReservationAndCaptureUsesTheOriginalRecognitionTime() throws {
        let action = GestureAction.focusedShortcut(.commandW)
        let recognized = DispatchTime.now()
        let returned = OSAllocatedUnfairLock<DispatchTime?>(initialState: nil)
        let outcome = OSAllocatedUnfairLock<GestureOutcome?>(initialState: nil)
        let delivered = DispatchSemaphore(value: 0)
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(2), captureAction: { _, context, _ in
            guard let time = returned.withLock({ $0 }) else { return { .cancelled } }
            #expect(context.recognizedAt == recognized)
            #expect(context.frontmostPID == 7)
            let restore = (from: pid_t(7), to: pid_t(9), time: time)
            let accepted = CloseWindowCoordinator.acceptsForeground(9, context: context, lastReturn: restore)
            #expect(!CloseWindowCoordinator.acceptsForeground(11, context: context, lastReturn: restore))
            let stale = (from: pid_t(7), to: pid_t(9), time: recognized - .milliseconds(1))
            #expect(!CloseWindowCoordinator.acceptsForeground(9, context: context, lastReturn: stale))
            return { accepted ? .sent : .targetChanged }
        }, logger: DebugLogger())
        dispatcher.setEventHandler { event in
            outcome.withLock { $0 = event.outcome }
            delivered.signal()
        }
        dispatcher.updateForeground(7)
        let capture = dispatcher.reserve(event(1, action: action), action: action, recognizedAt: recognized,
                                         excludedBundleIDs: [], debug: false)
        // B returns to A after reservation, but before this action finishes its window capture.
        returned.withLock { $0 = .now() }
        dispatcher.updateForeground(9)
        capture()
        try #require(delivered.wait(timeout: .now() + .seconds(1)) == .success)
        #expect(outcome.withLock { $0 } == .sent)
    }

    @Test func closeCompletionCanArriveBeforeThePreparedActionReturns() throws {
        let action = GestureAction.focusedShortcut(.commandW)
        let delivered = DispatchSemaphore(value: 0)
        let events = OSAllocatedUnfairLock(initialState: [TouchPipeline.Event]())
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(1), captureAction: { _, context, _ in
            return {
                context.closeCompletion?(.close(.restored))
                return .pending
            }
        }, logger: DebugLogger())
        dispatcher.setEventHandler { event in
            events.withLock { $0.append(event) }
            delivered.signal()
        }
        dispatcher.reserve(event(1, action: action), action: action, recognizedAt: .now(),
                           excludedBundleIDs: [], debug: false)()
        try #require(delivered.wait(timeout: .now() + .seconds(1)) == .success)
        let recorded = events.withLock { $0 }
        #expect(recorded.map(\.outcome) == [.close(.restored)])
        #expect(recorded.first?.timing.focusReturn == 0)
    }

    @Test func directChordRetiresAnEarlierFocusReturnButNotANewerClose() throws {
        let earlier = OSAllocatedUnfairLock<ActionContext?>(initialState: nil)
        let results = OSAllocatedUnfairLock(initialState: [UInt64: GestureOutcome]())
        let done = DispatchGroup()
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(2), captureAction: { action, context, _ in
            return {
                if action.isPointerClose {
                    guard context.isCurrent() else { return .cancelled }
                    if earlier.withLock({ $0 == nil }) {
                        earlier.withLock { $0 = context }
                        return .pending
                    }
                    return .close(.alreadyFocused)
                }
                guard let close = earlier.withLock({ $0 }) else { return .cancelled }
                #expect(!close.isCurrent())
                close.closeCompletion?(.close(.userChanged))
                return .sent
            }
        }, logger: DebugLogger())
        dispatcher.setEventHandler { event in
            results.withLock { $0[event.id] = event.outcome }
            done.leave()
        }
        let actions: [GestureAction] = [.focusedShortcut(.commandW), .shortcut(.commandW), .focusedShortcut(.commandW)]
        let captures = actions.enumerated().map { i, action in
            done.enter()
            return dispatcher.reserve(event(UInt64(i + 1), action: action), action: action,
                                      recognizedAt: .now(), excludedBundleIDs: [], debug: false)
        }
        // Even when a later callback finishes first, the chords stay ordered.
        for capture in captures.reversed() { capture() }
        try #require(done.wait(timeout: .now() + 3) == .success)
        #expect(results.withLock { $0 } == [1: .close(.userChanged), 2: .sent, 3: .close(.alreadyFocused)])
        earlier.withLock { $0 = nil }
    }

    @Test func cancelledUnreadyReservationDoesNotBlockTheNextAction() throws {
        let action = GestureAction.focusedShortcut(try KeyShortcut(parsing: "cmd+w"))
        let delivered = DispatchGroup()
        let outcomes = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
        let captures = OSAllocatedUnfairLock(initialState: 0)
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(3), captureAction: { _, _, _ in
            captures.withLock { $0 += 1 }
            return { .sent }
        }, logger: DebugLogger())
        dispatcher.setEventHandler { event in
            outcomes.withLock { $0.append(event.outcome) }
            delivered.leave()
        }
        delivered.enter()
        let old = dispatcher.reserve(event(1, action: action), action: action, recognizedAt: .now(), excludedBundleIDs: [], debug: false)
        dispatcher.invalidateActions()
        delivered.enter()
        dispatcher.reserve(event(2, action: action), action: action, recognizedAt: .now(), excludedBundleIDs: [], debug: false)()
        // The original capture is still unavailable while the next action finishes.
        #expect(delivered.wait(timeout: .now() + .seconds(1)) == .success)
        old()
        try #require(delivered.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(outcomes.withLock { $0 } == [.cancelled, .sent])
        #expect(captures.withLock { $0 } == 1)
    }

    @Test func cancelledMainThreadCaptureDoesNotBlockAnAlreadyReadyAction() throws {
        let blocked = DispatchSemaphore(value: 0)
        let unblock = DispatchSemaphore(value: 0)
        let waiting = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { blocked.signal(); _ = unblock.wait(timeout: .now() + .seconds(4)) }
        defer { unblock.signal() }
        try #require(blocked.wait(timeout: .now() + .seconds(2)) == .success)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let outcomes = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
        let delivered = DispatchGroup()
        let target = PendingWindowShortcut.Window(id: 4, pid: 1)
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(3), captureAction: { action, context, deadline in
            guard case .focusedShortcut = action else { return { .sent } }
            let capture = PendingWindowShortcut.captureTarget(at: .zero, original: [target], until: deadline,
                while: context.isCurrent, hit: { _ in reads.withLock { $0 += 1 }; return target.id },
                info: { _, _ in [target.windowRecord()] })
            return {
                waiting.signal()
                return capture() == nil && !context.isCurrent() ? .cancelled : .targetUnavailable
            }
        }, logger: DebugLogger())
        dispatcher.setEventHandler { event in outcomes.withLock { $0.append(event.outcome) }; delivered.leave() }
        let key = try KeyShortcut(parsing: "cmd+w")
        let old = GestureAction.focusedShortcut(key)
        delivered.enter()
        dispatcher.reserve(event(1, action: old), action: old, recognizedAt: .now(), excludedBundleIDs: [], debug: false)()
        try #require(waiting.wait(timeout: .now() + .seconds(1)) == .success)
        dispatcher.invalidateActions()
        delivered.enter()
        let fresh = GestureAction.shortcut(key)
        dispatcher.reserve(event(2, action: fresh), action: fresh, recognizedAt: .now(), excludedBundleIDs: [], debug: false)()
        try #require(delivered.wait(timeout: .now() + .seconds(1)) == .success)
        #expect(outcomes.withLock { $0 } == [.cancelled, .sent])
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { drained.signal() }
        unblock.signal()
        try #require(drained.wait(timeout: .now() + .seconds(1)) == .success)
        #expect(reads.withLock { $0 } == 0)
    }

    @Test func cancellationDuringRelativeWindowInventorySkipsTheFullFallback() {
        let window = PendingWindowShortcut.Window(id: 4, pid: 1)
        var current = true
        var queries = 0
        let result = PendingWindowShortcut.verifiedTarget(at: .zero, original: [window], hit: window.id,
            canContinue: { current }, info: { _, _ in queries += 1; current = false; return nil })
        #expect(result == .failure(.unavailable) && queries == 1)
    }

    @Test func cancelledFocusCannotStartAnotherQueryOrClaimAModifier() throws {
        let current = OSAllocatedUnfairLock(initialState: true)
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 7, requiresOriginalForeground: false,
                                    isCurrent: { current.withLock { $0 } })
        let check = DispatchCheck(context, .now() + .seconds(1))
        var attributes = 0
        let result = try ShortcutRouter.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"), check: check,
            focus: { allowed, _ in
                let resolver = WindowSurfaceResolver<Int>(role: { _ in .value(kAXTextFieldRole) },
                    elementAttribute: { _, _ in
                        attributes += 1
                        current.withLock { $0 = false }
                        return .unavailable(.unsupported)
                    }, hasDirectChild: { _, _ in Issue.record("Unexpected reverse lookup"); return .value(false) },
                    canContinue: check.current)
                return WindowFocus.ensure(isCurrent: allowed, readFocus: {
                    WindowFocus.evaluate(matches: { _ in true }, systemFocus: { .value(1) }, resolver: resolver,
                                         applicationFocus: { _ in Issue.record("Unexpected fallback"); return .different })
                }, activate: { Issue.record("Cancelled focus cannot raise a window"); return false }, wait: {})
            }, trusted: { true }, post: { _ in Issue.record("Cancelled focus cannot send") })
        #expect(attributes == 1 && result == .cancelled)
    }

    @Test func onlyTheRecoveredUnnumberedSurfaceReceivesTheShortcut() throws {
        let target = PendingWindowShortcut.Window(id: 100, pid: 7)
        let sheet = 2, mother = 1
        var focused = mother, reads = 0, activations = 0, polls = 0
        var proof = WindowGeometryProof<Int>.unread
        var posted: [(Int, CGEventType)] = []
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: target.pid, requiresOriginalForeground: false,
                                    isCurrent: { true })
        let result = try ShortcutRouter.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"),
            check: .init(context, .now() + .seconds(1)), heldFlags: { [] }, focus: { current, allowed in
                WindowFocus.ensure(isCurrent: current, readFocus: {
                    WindowGeometry.match(target, ownerPID: target.pid, windowNumber: .unavailable(.noValue)) {
                        proof.matches(focused) { reads += 1; return activations == 0 ? nil : sheet }
                    } == .uniqueGeometry ? .matched : .different
                }, activate: {
                    guard allowed() else { return false }
                    activations += 1
                    proof.activationAttempted(on: sheet)
                    return true
                }, wait: { polls += 1; focused = sheet })
            }, trusted: { true }, keyboard: { _ in .init(keyIsPhysicallyDown: false, sessionFlags: [], hardwareFlags: []) },
            post: { posted.append((focused, $0.type)) })
        #expect(result == .sent && reads == 2 && activations == 1 && polls == 1)
        #expect(posted.map(\.0) == [sheet, sheet, sheet, sheet])
        #expect(posted.map(\.1) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
    }
}

extension WindowRoutingCancellationTests {
    @Test func mouseTakeoverDuringAnUnsettledActivationDoesNotHoldTheNextAction() {
        let initial = CloseWindowEnvironment.InputStamp(leftDown: 2, rightDown: 0, otherDown: 0, keyDown: 1)
        let changed = CloseWindowEnvironment.InputStamp(leftDown: 3, rightDown: 0, otherDown: 0, keyDown: 1)
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 9, requiresOriginalForeground: false, isCurrent: { true })
        let check = DispatchCheck(context, .now() + .milliseconds(500))
        var reads = 0, activations = 0, waits = 0
        let outcome = ShortcutRouter.postFocusedShortcut(.commandW, check: check, heldFlags: { [] },
            focus: { current, _ in
                WindowFocus.ensure(isCurrent: current, readFocus: {
                    reads += 1
                    // The old target may become key after the physical click.
                    return reads >= 3 ? .matched : .different
                }, activate: { activations += 1; return true }, beforeRetry: {
                    check.permitsFocusRetry($0, since: initial, input: { changed }, trusted: { true },
                                            presence: { Issue.record("Lost gesture must not query windows"); return .unknown })
                }, wait: { waits += 1 })
            }, trusted: { true }, post: { _ in Issue.record("A retired activation must never post") })
        #expect(outcome == .targetChanged)
        #expect(reads == 2 && activations == 1 && waits == 0)
    }

    @Test func focusPollingStopsOnPermissionLossAndKeepsTypingSeparateFromMouseTakeover() {
        let prior = CloseWindowEnvironment.InputStamp(leftDown: 0, rightDown: 1, otherDown: 1, keyDown: 0)
        let typing = CloseWindowEnvironment.InputStamp(leftDown: 0, rightDown: 1, otherDown: 1, keyDown: 2)
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 7, requiresOriginalForeground: false, isCurrent: { true })
        let check = DispatchCheck(context, .now() + .seconds(1))
        var tries = 0
        let result = WindowFocus.ensure(isCurrent: check.current, readFocus: { .unavailable(.noValue) },
            activate: { true }, beforeRetry: { reason in
                check.permitsFocusRetry(reason, since: prior, input: { typing }, trusted: { tries == 0 },
                                        presence: { Issue.record("Premature window query"); return .unknown })
            }, wait: { tries += 1 })
        #expect(!result && tries == 1)
        #expect(check.outcome(false, otherwise: .focusFailed) == .permissionDenied)
        #expect(context.routeTiming(at: .now()).focusPolls == 1)
    }

    @Test(arguments: [CloseWindowPresence.visible, .unknown, .offscreen, .destroyed])
    func onlyConfirmedDestructionCanShortenTheFocusWait(presence: CloseWindowPresence) {
        let stamp = CloseWindowEnvironment.InputStamp(leftDown: 0, rightDown: 0, otherDown: 0, keyDown: 2)
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 7, requiresOriginalForeground: false, isCurrent: { true })
        let check = DispatchCheck(context, .now() + .seconds(1))
        var waits = 0, lookups = 0, activations = 0
        let completed = WindowFocus.ensure(isCurrent: check.current, readFocus: {
            waits >= 9 ? .matched : .different
        }, activate: { activations += 1; return true }, beforeRetry: { reason in
            check.permitsFocusRetry(reason, since: stamp, input: { stamp }, trusted: { true }) {
                lookups += 1
                return presence
            }
        }, wait: { waits += 1 })
        #expect(activations == 1)
        #expect(context.routeTiming(at: .now()).lastPresence == presence)
        if presence == .destroyed {
            #expect(!completed && waits == 2 && lookups == 1)
            #expect(check.outcome(false, otherwise: .focusFailed) == .targetUnavailable)
        } else {
            #expect(completed && waits == 9 && lookups == 2)
        }
    }
}
