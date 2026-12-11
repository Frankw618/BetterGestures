import ApplicationServices
import Dispatch
import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

struct WindowRoutingCancellationTests {
    private func event(_ id: UInt64, action: GestureAction) -> TouchPipeline.Event {
        .init(id: id, date: Date(), gesture: .threeFingerTap, action: action, outcome: .pending,
              timing: .init(recognition: 0))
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
                    WindowGeometry.match(target, ownerPID: target.pid, windowNumber: nil) {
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
