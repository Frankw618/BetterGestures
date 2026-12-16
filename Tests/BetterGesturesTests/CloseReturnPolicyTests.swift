import ApplicationServices
import Dispatch
import Testing
import os
@testable import BetterGestures

struct CloseReturnPolicyTests {
    @Test(arguments: [0, 1, 2])
    func expiryWhileCheckingPermissionCannotCountAnUnattemptedWrite(index: Int) {
        typealias Step = PointerWindow.ActivationWrite
        var writes = [Step]()
        var allowed = true
        let completed = Step.perform(permits: { step in
            if step == Step.allCases[index] { allowed = false }
            return true
        }, prepare: { _ in allowed }, write: { writes.append($0); return .success })
        #expect(!completed)
        #expect(writes == Array(Step.allCases.prefix(index)))
        #expect(Policy.canRetryDialogRead(.unconfirmed, writes: writes.count,
            before: .now() + .seconds(1), now: .now()) == (index == 0))
    }

    typealias Policy = CloseReturnPolicy
    let a = Policy.Window(id: 3, pid: 9)
    let b1 = Policy.Window(id: 1, pid: 7)
    let b2 = Policy.Window(id: 2, pid: 7)

    @Test func vanishedWindowStopsBeforePromotingItsOwnerButUnsupportedPanelAttributesDoNot() {
        typealias Write = PointerWindow.ActivationWrite
        for failure in [AXError.invalidUIElement, .apiDisabled, .attributeUnsupported, .actionUnsupported,
                        .notImplemented, .noValue, .cannotComplete] {
            for failedStep in Write.allCases {
                var writes: [Write] = []
                let completed = Write.perform(permits: { _ in true }, write: { step in
                    writes.append(step)
                    return step == failedStep ? failure : .success
                })
                if failure == .invalidUIElement || failure == .apiDisabled {
                    #expect(!completed)
                    #expect(writes.last == failedStep)
                } else {
                    #expect(completed)
                    #expect(writes == Write.allCases)
                }
            }
        }
    }

    @Test func lateClickOrKeyWhileReadingTheOriginCancelsEvenWhenItStillLooksFocused() {
        typealias Stamp = CloseWindowEnvironment.InputStamp
        let before = Stamp(leftDown: 0, rightDown: 0, otherDown: 0, keyDown: 0)
        for after in [Stamp(leftDown: 1, rightDown: 0, otherDown: 0, keyDown: 0),
                      Stamp(leftDown: 0, rightDown: 0, otherDown: 0, keyDown: 1)] {
            let context = ActionContext(excludedBundleIDs: [], frontmostPID: a.pid,
                                        requiresOriginalForeground: false, isCurrent: { true })
            let check = DispatchCheck(context, .now() + .seconds(1))
            let activated = PointerWindow.ActivationWrite.perform(permits: { _ in
                CloseWindowCoordinator.unchangedInput(since: before, check: check, read: { after })
            }, write: { _ in
                Issue.record("User intervention should cancel the first AX write")
                return .success
            })
            #expect(!activated)
            #expect(check.outcome(false, otherwise: .focusFailed) == .targetChanged)
        }
    }

    @Test func deviceOwnershipIsReadAfterTheLastPreparationOfEachActivationStep() {
        typealias Write = PointerWindow.ActivationWrite
        for step in Write.allCases {
            let local = OSAllocatedUnfairLock(initialState: true)
            var context = ActionContext(excludedBundleIDs: [], frontmostPID: a.pid,
                                        requiresOriginalForeground: false, isCurrent: { true })
            context.localDeviceIsCurrent = { local.withLock { $0 } }
            let check = DispatchCheck(context, .now() + .seconds(1))
            var writes = [Write]()
            let activated = Write.perform(permits: { _ in true }, prepare: { preparing in
                if preparing == step { local.withLock { $0 = false } }
                return true
            }, permitsWrite: check.permitsLocalInput, write: { writes.append($0); return .success })
            #expect(!activated)
            #expect(writes == Array(Write.allCases.prefix { $0 != step }))
            #expect(check.outcome(false, otherwise: .focusFailed) == .cancelled)
        }
    }

    @Test func retiringTheReturnWhileValidatingAnInheritedTabNeverSkipsTheFreshTargetCheck() {
        for retireAt in [0, 1, 2, 3] {
            for targetStillFocused in [false, true] {
                let enabled = OSAllocatedUnfairLock(initialState: retireAt != 0)
                let context = ActionContext(excludedBundleIDs: [], frontmostPID: b2.pid,
                                            requiresOriginalForeground: false, returnEnabled: { enabled.withLock { $0 } },
                                            isCurrent: { true })
                var checks = 0
                let permitted = Policy.permitsDelivery(context, validateChain: {
                    if retireAt == 1 { enabled.withLock { $0 = false } }
                    return context.returnIsCurrent()
                }, verifyRecipient: {
                    checks += 1
                    if retireAt == 2 { enabled.withLock { $0 = false } }
                    return targetStillFocused
                }, chainStillValid: {
                    if retireAt == 3 { enabled.withLock { $0 = false } }
                    return context.returnIsCurrent()
                })
                #expect(checks == 1)
                #expect(permitted == targetStillFocused)
            }
        }
    }

    @Test func aLiveButContradictoryObserverOrRetiredActionStillCancelsDelivery() {
        for invalidateAt in [0, 1, 2] {
            let current = OSAllocatedUnfairLock(initialState: true)
            let context = ActionContext(excludedBundleIDs: [], frontmostPID: b2.pid,
                                        requiresOriginalForeground: false, isCurrent: { current.withLock { $0 } })
            let permitted = Policy.permitsDelivery(context, validateChain: { invalidateAt != 0 }, verifyRecipient: {
                if invalidateAt == 1 { current.withLock { $0 = false } }
                return true
            }, chainStillValid: { invalidateAt != 2 })
            #expect(!permitted)
        }
    }

    @Test func visibleWindowOrSurvivingTabKeepsFocusInBothApplications() {
        for origin in [a, b1] {
            #expect(Policy.decide(target: b2, origin: origin, current: b2, front: 7,
                effect: .unchanged, clicked: false, pressedKey: false, expired: false) == .wait)
            #expect(Policy.decide(target: b2, origin: origin, current: b2, front: 7,
                effect: .unchanged, clicked: false, pressedKey: false, expired: true) == .endOnVisibleTarget(.targetStillVisible))
            #expect(Policy.decide(target: b2, origin: origin, current: b2, front: 7,
                effect: .tabChanged, clicked: false, pressedKey: false, expired: false) == .endOnVisibleTarget(.targetStillVisible))
        }
    }

    @Test func withdrawnWindowNeedsACorroboratedSuccessorBeforeTheDeadline() {
        for origin in [a, b1] {
            #expect(Policy.decide(target: b2, origin: origin, current: nil, front: 7,
                effect: .closed, clicked: false, pressedKey: false, confirmedKeyless: true, expired: false) == .restore)
            #expect(Policy.decide(target: b2, origin: origin, current: nil, front: 7,
                effect: .closed, clicked: false, pressedKey: false, expired: false) == .wait)
            #expect(Policy.decide(target: b2, origin: origin, current: nil, front: 7,
                effect: .closed, clicked: false, pressedKey: false, confirmedKeyless: true, expired: true) == .finish(.unconfirmed))
        }
        #expect(Policy.decide(target: b2, origin: a, current: b1, front: 7,
            effect: .closed, clicked: false, pressedKey: false, expired: false) == .restore)
        #expect(Policy.decide(target: b2, origin: a, current: b1, front: nil,
            effect: .closed, clicked: false, pressedKey: false, expired: false) == .wait)
    }

    @Test func aLaggingWorkspaceDelaysOnlyTheReturnUntilTheReceiverIsInFront() {
        var trail = CloseFocusTrail(target: b2)
        #expect(trail.permitsForeground(a.pid, activatingFrom: a.pid))
        trail.observe(.window(b1))
        func decide(front: pid_t, clicked: Bool = false, expired: Bool = false) -> Policy.Decision {
            Policy.decide(target: b2, origin: a, current: b1, front: front,
                          effect: .closed, clicked: clicked, pressedKey: false, expired: expired)
        }
        #expect(!trail.permitsForeground(a.pid))
        #expect(decide(front: a.pid) == .wait)
        #expect(decide(front: a.pid, expired: true) == .finish(.unconfirmed))
        #expect(decide(front: a.pid, clicked: true) == .finish(.userChanged))
        #expect(trail.permitsForeground(b1.pid) && trail.permitsCompletedClose(current: b1))
        #expect(decide(front: b1.pid) == .restore)
        #expect(decide(front: 100) == .finish(.userChanged))
    }

    @Test(arguments: [false, true])
    func typingOrClickingInVisibleTargetEndsThisJobButCanRetainOrigin(clicked: Bool) {
        for effect: CloseWindowEnvironment.Effect in [.unchanged, .tabChanged] {
            #expect(Policy.decide(target: b2, origin: a, current: b2, front: b2.pid, effect: effect,
                clicked: clicked, pressedKey: !clicked, expired: false) == .endOnVisibleTarget(.userChanged))
        }
        for effect: CloseWindowEnvironment.Effect in [.closed, .unavailable] {
            #expect(Policy.decide(target: b2, origin: a, current: b2, front: b2.pid, effect: effect,
                clicked: clicked, pressedKey: !clicked, expired: false) == .finish(.userChanged))
        }
    }

    @Test func promptAndUserSelectionTakePriorityOverAnAutomaticReturn() {
        #expect(Policy.decide(target: b2, origin: a, current: b2, front: 7,
            effect: .dialog, clicked: false, pressedKey: false, expired: true) == .finish(.prompt))
        #expect(Policy.decide(target: b2, origin: a, current: b1, front: 7,
            effect: .unchanged, clicked: true, pressedKey: false, expired: false) == .finish(.userChanged))
        #expect(Policy.decide(target: b2, origin: a, current: b1, front: 7,
            effect: .unchanged, clicked: false, pressedKey: true, expired: false) == .finish(.userChanged))
        #expect(Policy.decide(target: b2, origin: a, current: nil, front: 99,
            effect: .closed, clicked: false, pressedKey: false, expired: false) == .finish(.userChanged))
    }

    @Test(arguments: [true, nil] as [Bool?])
    func dialogAppearingAfterInspectionPreventsTheFirstReturnWrite(newState: Bool?) {
        let decision = Policy.decide(target: b2, origin: a, current: b2, front: b2.pid,
            effect: .closed, clicked: false, pressedKey: false, expired: false)
        #expect(decision == .restore)

        var liveDialog: Bool? = false
        var writes = 0
        let result = CloseWindowEnvironment.focusForReturn(readDialog: { liveDialog }) { dialogAllowsWrite in
            WindowFocus.ensure(isCurrent: { true }, readFocus: { .different }, activate: {
                liveDialog = newState
                guard dialogAllowsWrite() else { return false }
                writes += 1
                return false
            }, wait: {})
        }
        #expect(writes == 0)
        #expect(result == (newState == true ? .prompt : .unconfirmed))
    }

    @Test(arguments: [1, 2], [true, nil] as [Bool?])
    func dialogChangingMidReturnStopsTheRemainingAXWrites(afterWrites: Int, dialog: Bool?) {
        typealias Write = PointerWindow.ActivationWrite
        var writes: [Write] = []
        let result = CloseWindowEnvironment.focusForReturn(readDialog: {
            writes.count >= afterWrites ? dialog : false
        }) { allowed in
            Write.perform(permits: { _ in allowed() }, write: { writes.append($0); return .success })
        }
        let expected: [Write] = afterWrites == 1 ? [.makeMain] : [.makeMain, .makeFrontmost]
        #expect(writes == expected)
        #expect(result == (dialog == true ? .prompt : .unconfirmed))
    }

    @Test(arguments: [1, 2])
    func sheetOnTheCloseTargetStillStopsWritesAfterTheOriginBecomesFocused(afterWrites: Int) {
        typealias Write = PointerWindow.ActivationWrite
        var focused = b2
        var writes: [Write] = []
        var inspected: [Policy.Window] = []
        let result = CloseWindowEnvironment.focusForReturn(readDialog: {
            CloseWindowEnvironment.hasDialog(in: [focused], state: { window in
                inspected.append(window)
                return window == b2 && writes.count == afterWrites
            }, additionalTarget: { .value(b2) })
        }) { allowed in
            Write.perform(permits: { _ in allowed() }, write: { step in
                writes.append(step)
                if step == .makeMain { focused = b1 }
                return .success
            })
        }
        #expect(result == .prompt)
        #expect(writes == (afterWrites == 1 ? [.makeMain] : [.makeMain, .makeFrontmost]))
        #expect(inspected == (afterWrites == 1 ? [b2, b1, b2] : [b2, b1, b2, b1, b2]))
    }

    @Test func withdrawnTargetAndUnreadableTargetHaveDifferentDialogOutcomes() {
        for windows in [[], [b1]] {
            let withdrawn = CloseWindowEnvironment.hasDialog(in: windows, state: { _ in false },
                                                             additionalTarget: { .value(nil) })
            #expect(withdrawn == false)
            let unknown = CloseWindowEnvironment.hasDialog(in: windows, state: { _ in false },
                                                           additionalTarget: { .unavailable(.timedOut) })
            #expect(unknown == nil)
        }
        var resolvedTarget = false
        let focusedPrompt = CloseWindowEnvironment.hasDialog(in: [b1], state: { _ in true }, additionalTarget: {
            resolvedTarget = true
            return .unavailable(.noValue)
        })
        #expect(focusedPrompt == true)
        #expect(!resolvedTarget)
    }

    @Test func returnDialogReadIsLazyAndFreshForEachWrite() {
        var reads = 0
        func readDialog() -> Bool? { reads += 1; return false }
        let alreadyKey = CloseWindowEnvironment.focusForReturn(readDialog: readDialog) { dialogAllowsWrite in
            WindowFocus.ensure(isCurrent: { true }, readFocus: { .matched },
                               activate: dialogAllowsWrite, wait: {})
        }
        #expect(alreadyKey == .restored)
        #expect(reads == 0)
        let activated = CloseWindowEnvironment.focusForReturn(readDialog: readDialog) { dialogAllowsWrite in
            PointerWindow.ActivationWrite.perform(permits: { _ in dialogAllowsWrite() }, write: { _ in .success })
        }
        #expect(activated == .restored)
        #expect(reads == 3)
    }

    @Test func windowWithdrawalCanSettleBeforeTheFirstReturnWrite() {
        let deadline = DispatchTime(uptimeNanoseconds: 500_000_000)
        var writes: [PointerWindow.ActivationWrite] = []
        func attempt(target: WindowRead<Policy.Window?>, now: UInt64) -> CloseFocusResult? {
            let result = CloseWindowEnvironment.focusForReturn(readDialog: {
                CloseWindowEnvironment.hasDialog(in: [b1], state: { _ in false }, additionalTarget: { target })
            }) { allowed in
                PointerWindow.ActivationWrite.perform(permits: { _ in allowed() }, write: { writes.append($0); return .success })
            }
            if Policy.canRetryDialogRead(result, writes: writes.count, before: deadline,
                                         now: DispatchTime(uptimeNanoseconds: now)) { return nil }
            return result
        }
        // The old target has already left AX, but its Quartz window is still visible.
        #expect(attempt(target: .unavailable(.noValue), now: 180_000_000) == nil)
        #expect(writes.isEmpty)
        // Once Quartz confirms withdrawal, the sibling has no dialog and a single return can proceed.
        #expect(attempt(target: .value(nil), now: 250_000_000) == .restored)
        #expect(writes == [.makeMain, .makeFrontmost, .raise])
    }

    @Test func knownSheetStillWinsWhenPreviouslyFocusedSiblingIsUnreadable() {
        func dialog(_ targetState: Bool?) -> Bool? {
            CloseWindowEnvironment.hasDialog(in: [b1], state: { window in
                window == b2 ? targetState : nil
            }, additionalTarget: { .value(b2) })
        }
        #expect(dialog(true) == true)
        #expect(dialog(false) == nil)
        #expect(dialog(nil) == nil)
    }

    @Test func unknownDialogNeverReplaysWritesOrExtendsTheReturnJob() {
        let deadline = DispatchTime(uptimeNanoseconds: 500)
        let early = DispatchTime(uptimeNanoseconds: 180)
        for writes in 1...3 {
            #expect(!Policy.canRetryDialogRead(.unconfirmed, writes: writes, before: deadline, now: early))
        }
        for result: CloseFocusResult in [.prompt, .userChanged, .restored, .restoreFailed, .originalUnavailable] {
            #expect(!Policy.canRetryDialogRead(result, writes: 0, before: deadline, now: early))
        }
        #expect(!Policy.canRetryDialogRead(.unconfirmed, writes: 0, before: deadline, now: deadline))
        #expect(!Policy.canRetryDialogRead(.unconfirmed, writes: 0, before: nil, now: early))
    }

    @Test(arguments: [true, false]) func returnRechecksDeadlineAndInputAfterForegroundLookup(expire: Bool) {
        let deadline: UInt64 = 500
        var now: UInt64 = 490
        var originalInput = true
        let allowed = Policy.permitsReturn(while: { now < deadline && originalInput }) {
            if expire { now = deadline } else { originalInput = false }
            return true
        }
        #expect(!allowed)
    }
}
