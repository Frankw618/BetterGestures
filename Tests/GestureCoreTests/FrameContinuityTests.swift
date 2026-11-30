import GestureCore
import Testing

struct FrameContinuityTests {
    private func sample(_ n: Int, _ t: Double, _ ids: [Int], device: UInt64 = 1) -> TouchFrame {
        TouchFrame(timestamp: t, frameID: n, deviceID: device, builtIn: true, touches: ids.map {
            TouchPoint(id: $0, phase: .touching, x: Double($0) * 0.15, y: 0.65)
        })
    }
    private let trio = [1, 2, 3]

    @Test(arguments: [false, true])
    func aReplacementStillRemovesTheOldContactWhenArrivalsAreNotTracked(buttonHeld: Bool) {
        var mappings: Set<Gesture> = [.threeFingerClick]
        if buttonHeld { mappings.insert(.twoAnchorTipTapRight) }
        var r = GestureRecognizer(enabledGestures: mappings)
        _ = r.process(sample(1, 1, trio), physicalButtonHeld: buttonHeld)
        _ = r.process(sample(2, 1.01, [2, 3, 4]), physicalButtonHeld: buttonHeld)
        #expect(r.click(deviceID: 1) == [.recognized(.threeFingerClick)])
    }

    @Test func unchangedIDsStillProcessEveryPointIncludingDuplicateSamples() {
        var r = GestureRecognizer(enabledGestures: [.threeFingerTap, .twoAnchorTipTapRight])
        _ = r.process(sample(1, 1, trio))
        var moved = sample(2, 1.04, [3, 2, 1, 1])
        moved.touches[2].x += 0.12 // The repeated final observation returns this ID to its original position.
        #expect(r.process(moved).isEmpty)
        let decision = r.process(sample(3, 1.08, []))
        guard case .rejected(.threeFingerTap, reason: .moved(let peak, limit: _))? = decision.first else {
            Issue.record("A duplicate observation concealed its contact's movement")
            return
        }
        #expect(peak > 0.11 && decision.count == 1)
        r.enabledGestures = []
        #expect(r.process(sample(4, 2, trio)).isEmpty)
        #expect(r.process(sample(5, 2.03, trio)).isEmpty)
        r.enabledGestures = [.threeFingerTap]
        #expect(r.process(sample(6, 2.06, trio)).isEmpty)
        #expect(r.process(sample(7, 2.09, [])) == [.recognized(.threeFingerTap)])
    }

    @Test func missingMovementAndFinalLiftCannotCommitATapAndOtherPadsRemainIndependent() {
        var r = GestureRecognizer(enabledGestures: [.threeFingerTap])
        _ = r.process(sample(100, 1, trio))
        _ = r.process(sample(900, 1, trio, device: 2))
        #expect(r.process(sample(127, 1.216, [])).isEmpty)
        #expect(r.process(sample(901, 1.22, [], device: 2)) == [.recognized(.threeFingerTap)])
        _ = r.process(sample(201, 2, trio))
        #expect(r.process(sample(202, 2.05, [])) == [.recognized(.threeFingerTap)])
    }

    @Test func anInterruptedChordCannotClickOrHoldButNewSteadyAnchorsCanSupportAnotherTipTap() {
        var r = GestureRecognizer(enabledGestures: [.threeFingerClick, .threeFingerHold, .threeFingerTap, .twoAnchorTipTapRight])
        _ = r.process(sample(1, 1, [1, 2]))
        _ = r.process(sample(2, 1.2, trio))
        #expect(r.process(sample(8, 1.25, trio)).isEmpty)
        #expect(r.click(deviceID: 1).isEmpty)
        #expect(r.process(sample(9, 1.85, trio)).isEmpty)
        #expect(r.process(sample(10, 1.9, [1, 2])).isEmpty)
        #expect(r.process(sample(11, 2.0, [1, 2, 4])).isEmpty)
        #expect(r.process(sample(12, 2.05, [1, 2])) == [.recognized(.twoAnchorTipTapRight)])
        #expect(r.process(sample(13, 2.06, [])).isEmpty)
        _ = r.process(sample(14, 3, trio))
        #expect(r.click(deviceID: 1) == [.recognized(.threeFingerClick)])
    }

    @Test func holdDurationDoesNotRequireAStreamOfEightMillisecondFramesOrFireTwiceAcrossALoss() {
        for unknownNumbers in [false, true] {
            var r = GestureRecognizer(enabledGestures: [.threeFingerHold])
            _ = r.process(sample(unknownNumbers ? 0 : 10, 1, trio))
            #expect(r.process(sample(unknownNumbers ? 0 : 11, 1.6, trio)) == [.recognized(.threeFingerHold)])
            #expect(r.process(sample(unknownNumbers ? 0 : 20, 2.2, trio)).isEmpty)
            #expect(r.process(sample(unknownNumbers ? 0 : 21, 2.8, trio)).isEmpty)
        }
    }

    @Test func hoverAndIdleSequenceJumpsCannotInterfereWithTheNextTouch() {
        var r = GestureRecognizer(enabledGestures: [.threeFingerTap])
        var hover = sample(11, 1, trio)
        for i in hover.touches.indices { hover.touches[i].phase = .hovering }
        #expect(hover.pressedIDs.isEmpty)
        _ = r.process(hover)
        _ = r.process(sample(400, 9, []))
        _ = r.process(sample(900, 20, trio))
        #expect(r.process(sample(901, 20.05, [])) == [.recognized(.threeFingerTap)])
    }

    @Test(arguments: [true, false])
    func aCompletedFirstTapRemainsIndependentOfADamagedSecondSession(singleMapped: Bool) {
        var enabled: Set<Gesture> = [.threeFingerDoubleTap]
        if singleMapped { enabled.insert(.threeFingerTap) }
        var r = GestureRecognizer(enabledGestures: enabled)
        _ = r.process(sample(1, 1, trio))
        #expect(r.process(sample(2, 1.04, [])).isEmpty)
        _ = r.process(sample(9, 1.10, trio)) // an idle gap before a second tap is normal
        #expect(r.process(sample(18, 1.18, [1, 2])).isEmpty)
        if singleMapped { #expect(r.pendingDeadlines()[1] == 1.04 + r.tuning.doubleTapWindow) }
        else { #expect(r.pendingDeadlines().isEmpty) }
        #expect(r.flush(deviceID: 1, time: 1.22).isEmpty)
        let original = r.flush(deviceID: 1, time: 1.30)
        #expect(original == (singleMapped ? [.recognized(.threeFingerTap)] : []))
        #expect(r.flush(deviceID: 1, time: 1.32).isEmpty)
        #expect(r.process(sample(19, 1.33, [])).isEmpty)
        _ = r.process(sample(20, 2.0, trio)); _ = r.process(sample(21, 2.04, []))
        _ = r.process(sample(22, 2.10, trio))
        #expect(r.process(sample(23, 2.14, [])) == [.recognized(.threeFingerDoubleTap)])
    }

    @Test func aBrokenClockDoesNotPairAcrossEpochsOrPoisonTheNextCleanSession() {
        for time in [0.5, .nan, .infinity] {
            var r = GestureRecognizer(enabledGestures: [.threeFingerTap, .threeFingerDoubleTap])
            _ = r.process(sample(1, 1, trio)); _ = r.process(sample(2, 1.04, []))
            _ = r.process(sample(3, 1.10, trio))
            #expect(r.process(sample(4, time, trio)).isEmpty)
            #expect(r.process(sample(5, 2, [])).isEmpty)
            #expect(r.pendingDeadlines().isEmpty)
            _ = r.process(sample(6, 2.1, trio)); _ = r.process(sample(7, 2.14, []))
            #expect(r.flush(deviceID: 1, time: 2.5) == [.recognized(.threeFingerTap)])
        }
    }

    @Test func anActiveDeviceCounterRestartRequiresARealLiftBeforeAnchorsCanBeReused() {
        var r = GestureRecognizer(enabledGestures: [.threeFingerClick, .twoAnchorTipTapRight])
        _ = r.process(sample(100, 1, [1, 2]))
        _ = r.process(sample(101, 1.2, trio))
        #expect(r.process(sample(4, 1.25, [1, 2])).isEmpty)
        _ = r.process(sample(5, 1.6, trio))
        #expect(r.click(deviceID: 1).isEmpty)
        #expect(r.process(sample(6, 1.65, [1, 2])).isEmpty)
        #expect(r.process(sample(7, 1.7, [])).isEmpty)
        _ = r.process(sample(8, 2, [1, 2]))
        _ = r.process(sample(9, 2.2, trio))
        #expect(r.process(sample(10, 2.25, [1, 2])) == [.recognized(.twoAnchorTipTapRight)])
    }

    @Test func aCompletedSingleFromBeforeAGapCannotFollowTheUserToAnotherApp() {
        var r = GestureRecognizer(enabledGestures: [.threeFingerTap, .threeFingerDoubleTap])
        _ = r.process(sample(1, 1, trio)); _ = r.process(sample(2, 1.04, []))
        _ = r.process(sample(3, 1.1, trio)); _ = r.process(sample(8, 1.18, [1, 2]))
        #expect(r.pendingDeadlines()[1] != nil)
        r.discardPendingTaps()
        #expect(r.pendingDeadlines().isEmpty)
        #expect(r.flush(deviceID: 1, time: 2).isEmpty)
    }

    @Test func aPalmIDCannotBeReusedAsAFingertipAcrossAnUnobservedLift() {
        var filter = CornerPalmFilter()
        var r = GestureRecognizer(enabledGestures: [.threeFingerTap, .threeFingerClick, .twoAnchorTipTapRight])
        let edge = TouchPoint(id: 7, phase: .touching, x: 0.98, y: 0.02)
        var first = sample(100, 1, []); first.touches = [edge]
        _ = r.process(filter.process(first).frame)
        var together = sample(101, 1.2, [1, 2]); together.touches.append(edge)
        let confirmed = filter.process(together)
        #expect(confirmed.frame.ignoredPalmID == 7)
        r.discardSolitaryPalm(7, on: 1)
        _ = r.process(confirmed.frame)
        var recycled = sample(125, 1.4, [1, 2])
        recycled.touches.append(TouchPoint(id: 7, phase: .touching, x: 0.64, y: 0.61))
        let ambiguous = filter.process(recycled).frame
        #expect(ambiguous.ignoredPalmID == nil)
        #expect(ambiguous.hasUncertainPalm)
        #expect(ambiguous.pressedIDs == [1, 2, 7])
        #expect(r.process(ambiguous).isEmpty)
        #expect(r.click(deviceID: 1).isEmpty)
        #expect(r.process(filter.process(sample(126, 1.5, [1, 2])).frame).isEmpty)
        #expect(r.process(filter.process(sample(127, 1.52, [])).frame).isEmpty)
        _ = r.process(filter.process(sample(128, 2, trio)).frame)
        #expect(r.process(filter.process(sample(129, 2.05, [])).frame) == [.recognized(.threeFingerTap)])
    }
}
