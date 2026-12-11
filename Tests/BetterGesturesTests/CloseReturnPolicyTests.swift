import Dispatch
import Testing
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
        }, prepare: { _ in allowed }, write: { writes.append($0) })
        #expect(!completed)
        #expect(writes == Array(Step.allCases.prefix(index)))
        #expect(Policy.canRetryDialogRead(.unconfirmed, writes: writes.count,
            before: .now() + .seconds(1), now: .now()) == (index == 0))
    }

    typealias Policy = CloseReturnPolicy
    let a = Policy.Window(id: 3, pid: 9)
    let b1 = Policy.Window(id: 1, pid: 7)
    let b2 = Policy.Window(id: 2, pid: 7)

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
            Write.perform(permits: { _ in allowed() }, write: { writes.append($0) })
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
            PointerWindow.ActivationWrite.perform(permits: { _ in dialogAllowsWrite() }, write: { _ in })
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
                PointerWindow.ActivationWrite.perform(permits: { _ in allowed() }, write: { writes.append($0) })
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
