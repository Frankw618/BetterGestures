import Dispatch
import Testing
import os
@testable import BetterGestures

struct CloseFocusContinuityTests {
    @Test func aCancelledObserverRequestStopsWaitingAndDoesNotRunWhenMainResumes() throws {
        let busy = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let waiting = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let drained = DispatchSemaphore(value: 0)
        let valid = OSAllocatedUnfairLock(initialState: true)
        DispatchQueue.main.async {
            busy.signal()
            _ = release.wait(timeout: .now() + .seconds(4))
        }
        defer {
            valid.withLock { $0 = false }
            release.signal()
        }
        try #require(busy.wait(timeout: .now() + .seconds(2)) == .success)
        let request = CloseFocusContinuity.Request(deadline: .now() + .seconds(3)) {
            waiting.signal()
            return valid.withLock { $0 }
        }
        // The test blocks main while the observer starts. Avoid waiting for
        // unrelated simulated stalls on the global queue.
        DispatchQueue(label: "test.bettergestures.observer-request").async {
            let result: Bool? = request.onMain {
                Issue.record("A cancelled request must not arm or drain the observer")
                return true
            }
            #expect(result == nil)
            done.signal()
        }
        // One check before enqueuing and one from the blocked worker's wait.
        for _ in 0..<2 { try #require(waiting.wait(timeout: .now() + .seconds(1)) == .success) }
        valid.withLock { $0 = false }
        try #require(done.wait(timeout: .now() + .seconds(1)) == .success)
        DispatchQueue.main.async { drained.signal() }
        release.signal()
        try #require(drained.wait(timeout: .now() + .seconds(2)) == .success)
    }

    @MainActor @Test func aLateMainThreadResultCannotAuthorizeAContinuation() {
        let valid = OSAllocatedUnfairLock(initialState: true)
        let request = CloseFocusContinuity.Request(deadline: .now() + .seconds(2)) { valid.withLock { $0 } }
        let result: Int? = request.onMain {
            valid.withLock { $0 = false }
            return 1
        }
        #expect(result == nil)
    }

    typealias Window = PendingWindowShortcut.Window
    let originalTab = Window(id: 1, pid: 15)
    let survivingTab = Window(id: 2, pid: 15)
    let separateWindow = Window(id: 3, pid: 15)

    @Test func workspaceMayLagOnlyWhileArmingTheExactTarget() {
        var trail = CloseFocusTrail(target: originalTab)
        let origin = Window(id: 7, pid: 20)
        #expect(trail.permitsForeground(origin.pid, activatingFrom: origin.pid))
        #expect(trail.permitsForeground(originalTab.pid, activatingFrom: origin.pid))
        #expect(!trail.permitsForeground(nil, activatingFrom: origin.pid))
        #expect(!trail.permitsForeground(99, activatingFrom: origin.pid))
        #expect(!trail.permitsForeground(nil))
        // A verified whole close can hand off to a sibling before the
        // workspace catches up. No return or continuation while it still lags.
        trail.observe(.window(separateWindow))
        #expect(!trail.permitsForeground(origin.pid))
        #expect(trail.permitsForeground(originalTab.pid))
        #expect(trail.permitsCompletedClose(current: separateWindow))
        #expect(!trail.permitsCompletedClose(current: survivingTab))
        trail.interrupt()
        #expect(!trail.permitsForeground(origin.pid, activatingFrom: origin.pid))
        #expect(!trail.permitsForeground(originalTab.pid))
    }

    @Test func repeatedFocusOnTheSameWindowKeepsTheOrigin() {
        var trail = CloseFocusTrail(target: originalTab)
        trail.observe(.window(originalTab))
        trail.observe(.window(originalTab))
        let valid = trail.permits(verifiedSuccessor: nil)
        #expect(valid)
    }

    @Test func oneObservedTransitionCanBeAcceptedAfterTheSurvivingTabIsProven() {
        var trail = CloseFocusTrail(target: originalTab)
        trail.observe(.window(originalTab))
        trail.observe(.window(survivingTab))
        trail.observe(.window(survivingTab))
        let unknown = trail.permits(verifiedSuccessor: nil)
        let unrelated = trail.permits(verifiedSuccessor: separateWindow)
        let proven = trail.permits(verifiedSuccessor: survivingTab)
        #expect(!unknown)
        #expect(!unrelated)
        #expect(proven)
        #expect(trail.expected == survivingTab)
        let subsequent = trail.permits(verifiedSuccessor: nil)
        #expect(subsequent)
    }

    @Test func sameApplicationRoundTripBreaksContinuityEvenWhenTheFinalWindowMatches() {
        for finalWindow in [originalTab, survivingTab] {
            var trail = CloseFocusTrail(target: originalTab)
            trail.observe(.window(separateWindow))
            trail.observe(.window(finalWindow))
            let valid = trail.permits(verifiedSuccessor: finalWindow)
            #expect(!valid)
            #expect(!trail.permitsCompletedClose(current: finalWindow))
            #expect(!trail.permitsCompletedClose(current: nil))
            #expect(!trail.externallyInterrupted)
        }
    }

    @Test func unidentifiedWindowChangeCannotBeReconstructedFromCurrentFocus() {
        var trail = CloseFocusTrail(target: originalTab)
        trail.observe(.unknown)
        trail.observe(.window(survivingTab))
        let valid = trail.permits(verifiedSuccessor: survivingTab)
        #expect(!valid)
        #expect(!trail.permitsCompletedClose(current: nil))
        // A complete close can also leave an app with no focused window.
        #expect(!trail.externallyInterrupted)
    }

    @Test func workspaceInterruptionOrForeignWindowCannotBeUndone() {
        for workspaceChange in [false, true] {
            var trail = CloseFocusTrail(target: originalTab)
            if workspaceChange { trail.interrupt() }
            else { trail.observe(.window(Window(id: 9, pid: 7))) }
            trail.observe(.window(originalTab))
            let valid = trail.permits(verifiedSuccessor: originalTab)
            #expect(!valid)
            #expect(trail.externallyInterrupted)
        }
    }

    @Test func provenExitOnlyAcceptsItsActualKeyboardHandoff() {
        var sibling = CloseFocusTrail(target: originalTab)
        sibling.observe(.window(survivingTab))
        #expect(sibling.permitsCompletedClose(current: survivingTab))
        #expect(!sibling.permitsCompletedClose(current: separateWindow))
        #expect(!sibling.permitsCompletedClose(current: nil))

        var keyless = CloseFocusTrail(target: originalTab)
        keyless.observe(.desktop)
        #expect(keyless.permitsCompletedClose(current: nil))
        #expect(!keyless.permitsCompletedClose(current: survivingTab))

        sibling.observe(.desktop)
        #expect(!sibling.permitsCompletedClose(current: nil))
    }

    @Test func oneApplicationNoticeCanAccompanyAPositivelyProvenWholeClose() {
        for sample: CloseFocusTrail.Focus in [.desktop, .unknown, .window(originalTab)] {
            var trail = CloseFocusTrail(target: originalTab)
            trail.observeApplication(sample: sample)
            #expect(trail.permitsCompletedClose(current: nil))
            let carry = trail.permits(verifiedSuccessor: originalTab)
            #expect(!carry)
        }
        var sibling = CloseFocusTrail(target: originalTab)
        sibling.observeApplication(sample: .window(survivingTab))
        #expect(sibling.permitsCompletedClose(current: survivingTab))
        #expect(!sibling.permitsCompletedClose(current: nil))
        #expect(!sibling.permitsCompletedClose(current: separateWindow))
        let confirmedTab = sibling.permits(verifiedSuccessor: survivingTab)
        #expect(confirmedTab)
    }

    @Test func appLevelRoundTripCannotBeCollapsedIntoTheLatestSample() {
        var trail = CloseFocusTrail(target: originalTab)
        // Both callbacks reached us after the window had already switched back.
        trail.observeApplication(sample: .window(originalTab))
        trail.observeApplication(sample: .window(originalTab))
        #expect(!trail.permitsCompletedClose(current: originalTab))
        #expect(!trail.permitsCompletedClose(current: nil))
        let carry = trail.permits(verifiedSuccessor: survivingTab)
        #expect(!carry)

        var mixed = CloseFocusTrail(target: originalTab)
        mixed.observeApplication(sample: .unknown)
        mixed.observe(.window(survivingTab))
        #expect(!mixed.permitsCompletedClose(current: survivingTab))
    }

    @Test func callbackUsesItsFrozenWindowEvenWhenLiveAXWouldTimeOut() throws {
        let windows = [12: originalTab, 13: survivingTab, 14: separateWindow]
        var reads = 0
        func identity(_ element: Int) -> Window? {
            let notice = CloseFocusContinuity.identifyNotice(element, frozen: windows) { _ in
                reads += 1
                return .unavailable(.timedOut)
            }
            if case .window(let window) = notice { return window }
            return nil
        }
        var trail = CloseFocusTrail(target: originalTab)
        let third = try #require(identity(14))
        let sibling = try #require(identity(13))
        trail.observe(.window(third))
        trail.observe(.window(sibling))
        #expect(!trail.permitsCompletedClose(current: survivingTab))
        #expect(reads == 0)
    }

    @Test func unlistedTransientNotificationIsRetriedOnTheSameHandle() {
        var handles: [Int] = []
        let notice = CloseFocusContinuity.identifyNotice(99, frozen: [12: originalTab]) { handle in
            handles.append(handle)
            return handles.count == 1 ? .unavailable(.timedOut) : .value("AXWindow")
        }
        #expect(handles == [99, 99])
        if case .role(.value("AXWindow")) = notice {} else { Issue.record("The original notification was not resolved") }
        let stillUnknown = CloseFocusContinuity.identifyNotice(99, frozen: [12: originalTab]) { _ in
            .unavailable(.timedOut)
        }
        if case .role(.unavailable(.timedOut)) = stillUnknown {} else { Issue.record("An unreadable surface supplied a window identity") }
    }

    @Test func retirementOfTheNotifiedTargetPreservesEarlierTakeoverEvidence() {
        var direct = CloseFocusTrail(target: originalTab)
        direct.observeRetiredTarget()
        #expect(direct.permitsCompletedClose(current: nil))
        var selected = CloseFocusTrail(target: originalTab)
        selected.observe(.window(survivingTab))
        selected.observeRetiredTarget()
        #expect(!selected.permitsCompletedClose(current: survivingTab))
    }

    @Test func permanentContradictionStopsObservationBeforeAnyQueuedNoticeCanQueryAX() {
        let trail = OSAllocatedUnfairLock(initialState: CloseFocusTrail(target: originalTab))
        var reads = 0
        var retirements = 0
        func deliver(_ window: Window) {
            CloseFocusContinuity.processNotice(in: trail, read: {
                reads += 1
                trail.withLock { $0.observe(.window(window)) }
            }, retire: { retirements += 1 })
        }
        deliver(separateWindow)
        #expect(retirements == 0)
        deliver(originalTab)
        #expect(retirements == 1)
        deliver(originalTab)
        deliver(survivingTab)
        #expect(reads == 2)
        #expect(retirements == 1)
        let allowed = trail.withLock { $0.permits(verifiedSuccessor: survivingTab) }
        #expect(!allowed)
    }

    @Test func allIrreversibleAmbiguitiesRetireButLiveTransitionsKeepTheObserver() {
        func exercise(_ update: (inout CloseFocusTrail) -> Void, shouldRetire: Bool) {
            let trail = OSAllocatedUnfairLock(initialState: CloseFocusTrail(target: originalTab))
            var removed = false
            CloseFocusContinuity.processNotice(in: trail, read: {
                trail.withLockUnchecked { update(&$0) }
            }, retire: { removed = true })
            #expect(removed == shouldRetire)
            var nextRead = false
            CloseFocusContinuity.processNotice(in: trail, read: { nextRead = true }, retire: {})
            #expect(nextRead != shouldRetire)
        }
        exercise({ $0.observe(.unknown) }, shouldRetire: true)
        exercise({ $0.observeApplication(sample: .unknown); $0.observeApplication(sample: .unknown) }, shouldRetire: true)
        exercise({ $0.observe(.window(separateWindow)); $0.observeApplication(sample: .unknown) }, shouldRetire: true)
        exercise({ $0.observeApplication(sample: .window(separateWindow)); $0.observe(.window(survivingTab)) }, shouldRetire: true)
        exercise({ $0.observe(.window(separateWindow)); $0.observeRetiredTarget() }, shouldRetire: true)
        exercise({ $0.observeRetiredTarget() }, shouldRetire: false)
        exercise({ $0.observe(.window(survivingTab)) }, shouldRetire: false)
        exercise({ $0.observeApplication(sample: .unknown) }, shouldRetire: false)
        exercise({ $0.observe(.desktop) }, shouldRetire: false)
    }
}
