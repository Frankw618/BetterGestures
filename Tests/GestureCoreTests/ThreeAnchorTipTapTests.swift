import GestureCore
import Testing

struct ThreeAnchorTipTapTests {
    private let anchors = [point(1, 0.36), point(2, 0.48), point(3, 0.62)]
    private let outside = point(4, 0.78)
    private let edge = point(8, 0.02, 0.04)
    private let both: Set<Gesture> = [.threeAnchorTipTapLeft, .threeAnchorTipTapRight, .twoAnchorTipTapLeft,
                                      .twoAnchorTipTapRight, .tipTapLeft, .tipTapRight, .fourFingerTap]

    @Test(arguments: [true, false], [true, false])
    func staggeredAnchorsPromoteWithoutSendingTheEarlierCandidate(left: Bool, builtIn: Bool) {
        var r = GestureRecognizer(enabledGestures: both)
        let taps = left ? [point(4, 0.2), outside] : [outside, point(4, 0.2)]
        let expected: [Gesture] = left ? [.threeAnchorTipTapLeft, .threeAnchorTipTapRight]
                                        : [.threeAnchorTipTapRight, .threeAnchorTipTapLeft]
        func step(_ time: Double, _ points: [TouchPoint]) -> [RecognitionEvent] {
            r.process(TouchFrame(timestamp: time, builtIn: builtIn, touches: points))
        }
        for n in 1...3 { #expect(step(Double(n) * 0.20, Array(anchors.prefix(n))).isEmpty) }
        for i in taps.indices {
            let t = 0.8 + Double(i) * 0.1
            #expect(step(t, anchors + [taps[i]]).isEmpty)
            #expect(step(t + 0.03, anchors) == [.recognized(expected[i])])
        }
        #expect(step(1.01, []).isEmpty)
    }

    @Test func sameFrameTapperExchangeFinishesBothTapsExactlyOnce() {
        var r = GestureRecognizer(enabledGestures: both)
        _ = r.process(TouchFrame(timestamp: 0, touches: anchors))
        _ = r.process(TouchFrame(timestamp: 0.18, touches: anchors + [outside]))
        #expect(r.process(TouchFrame(timestamp: 0.21, touches: anchors + [point(5, 0.2)])) == [.recognized(.threeAnchorTipTapRight)])
        #expect(r.process(TouchFrame(timestamp: 0.24, touches: anchors)) == [.recognized(.threeAnchorTipTapLeft)])
        #expect(r.process(TouchFrame(timestamp: 0.27, touches: [])).isEmpty)
    }

    @Test(arguments: [true, false])
    func middleAndEarlyAnchorLiftCannotSendAFourFingerTap(between: Bool) {
        var r = GestureRecognizer(enabledGestures: both)
        let tapper = between ? point(4, 0.55) : outside
        _ = r.process(TouchFrame(timestamp: 0, touches: anchors))
        _ = r.process(TouchFrame(timestamp: 0.18, touches: anchors + [tapper]))
        let event = r.process(TouchFrame(timestamp: 0.22, touches: between ? anchors : Array(anchors.prefix(2))))
        #expect(event == [.rejected(.threeAnchorTipTapRight, reason: between ? .tapBetweenAnchors : .anchorLifted)])
        #expect(r.process(TouchFrame(timestamp: 0.24, touches: [])).isEmpty)
    }

    @Test func aFreshFourthContactCannotPromoteAnUnsettledThirdFinger() {
        var r = GestureRecognizer(enabledGestures: both)
        _ = r.process(TouchFrame(timestamp: 0, touches: Array(anchors.prefix(2))))
        _ = r.process(TouchFrame(timestamp: 0.17, touches: anchors))
        #expect(r.process(TouchFrame(timestamp: 0.20, touches: anchors + [outside]))
                == [.rejected(.twoAnchorTipTapRight, reason: .extraFingerLanded)])
        #expect(r.process(TouchFrame(timestamp: 0.24, touches: [])).isEmpty)
    }

    enum Mapping: CaseIterable { case onlyTwo, onlyThree, both }

    @Test(arguments: Mapping.allCases)
    func ambiguousFourContactsCannotFireEitherShortcutOrTheFourFingerTap(mapping: Mapping) {
        let leftPair = Array(anchors.prefix(2))
        let rests = leftPair + [edge]
        let taps = [point(4, 0.23), point(4, 0.68)]
        // The first position is inside the three anchors but outside the two central fingers.
        // The second is outside both groups and shares the same tapper for both interpretations.
        for p in taps {
            var enabled = both
            if mapping == .onlyThree { enabled.subtract([.twoAnchorTipTapRight, .twoAnchorTipTapLeft]) }
            if mapping == .onlyTwo { enabled.subtract([.threeAnchorTipTapRight, .threeAnchorTipTapLeft]) }
            var r = GestureRecognizer(enabledGestures: enabled)
            var filter = CornerPalmFilter()
            func step(_ time: Double, _ points: [TouchPoint]) -> [RecognitionEvent] {
                let result = filter.process(TouchFrame(timestamp: time, builtIn: true, touches: points))
                #expect(result.transition == .none)
                #expect(result.frame.ignoredPalmID == nil)
                return r.process(result.frame)
            }
            _ = step(0, rests)
            let decision = step(0.19, rests + [p])
            guard case .rejected(_, reason: .ambiguousPalm)? = decision.first else {
                Issue.record("Expected one ambiguous-palm diagnostic, got \(decision)")
                continue
            }
            #expect(decision.count == 1)
            #expect(step(0.22, rests).isEmpty)
            #expect(step(0.23, []).isEmpty)
        }
    }

    @Test(arguments: Mapping.allCases)
    func aLateEdgeCannotBeBothTheFourthTapperAndAPalmBesideAnEarlierTap(mapping: Mapping) {
        var enabled: Set<Gesture> = [.fourFingerTap]
        if mapping != .onlyThree { enabled.insert(.twoAnchorTipTapRight) }
        if mapping != .onlyTwo { enabled.insert(.threeAnchorTipTapLeft) }
        var r = GestureRecognizer(enabledGestures: enabled)
        var filter = CornerPalmFilter()
        func step(_ time: Double, _ touches: [TouchPoint]) -> [RecognitionEvent] {
            let sample = filter.process(TouchFrame(timestamp: time, builtIn: true, touches: touches))
            #expect(sample.frame.ignoredPalmID == nil)
            return r.process(sample.frame)
        }
        #expect(step(0, Array(anchors.prefix(2))).isEmpty)
        #expect(step(0.16, anchors).isEmpty)
        // The former tapper has now also rested long enough to be the third anchor.
        let result = step(0.32, anchors + [edge])
        guard case .rejected(_, reason: .ambiguousPalm)? = result.first else {
            Issue.record("Expected a single ambiguity diagnostic, got \(result)")
            return
        }
        #expect(result.count == 1)
        #expect(step(0.33, anchors).isEmpty)
        #expect(step(0.34, []).isEmpty)
    }

    @Test func unassignedThreeAnchorTapCannotFallBackToTwoAnchors() {
        var r = GestureRecognizer(enabledGestures: [.twoAnchorTipTapLeft, .twoAnchorTipTapRight, .fourFingerTap])
        _ = r.process(TouchFrame(timestamp: 0, touches: Array(anchors.prefix(2))))
        _ = r.process(TouchFrame(timestamp: 0.16, touches: anchors))
        #expect(r.process(TouchFrame(timestamp: 0.32, touches: anchors + [outside])).isEmpty)
        #expect(r.process(TouchFrame(timestamp: 0.33, touches: anchors)).isEmpty)
        #expect(r.process(TouchFrame(timestamp: 0.34, touches: [])).isEmpty)
    }

    @Test(arguments: [true, false])
    func confirmedPalmUsesOnlyTheActualTwoAnchorMapping(assignTwo: Bool) {
        var r = GestureRecognizer(enabledGestures: assignTwo ? both : [.threeAnchorTipTapLeft, .threeAnchorTipTapRight])
        var filter = CornerPalmFilter()
        let pair = Array(anchors.prefix(2))
        func step(_ time: Double, _ points: [TouchPoint]) -> [RecognitionEvent] {
            let (frame, transition) = filter.process(TouchFrame(timestamp: time, builtIn: true, touches: points))
            if case .confirmedSolitaryPalm(let id) = transition { r.discardSolitaryPalm(id, on: frame.deviceID) }
            return r.process(frame)
        }
        #expect(step(0, [edge]).isEmpty)
        #expect(step(0.18, [edge] + pair).isEmpty)
        #expect(step(0.38, [edge] + pair + [outside]).isEmpty)
        #expect(step(0.42, [edge] + pair) == (assignTwo ? [.recognized(.twoAnchorTipTapRight)] : []))
    }

    @Test func ordinaryFourFingerTapAloneStillRequiresAnOrdinaryTap() {
        var r = GestureRecognizer(enabledGestures: [.fourFingerTap])
        func step(_ time: Double, _ points: [TouchPoint]) -> [RecognitionEvent] {
            r.process(TouchFrame(timestamp: time, touches: points))
        }
        #expect(step(0, anchors).isEmpty)
        #expect(step(0.18, anchors + [outside]).isEmpty)
        #expect(step(0.22, anchors).isEmpty)
        #expect(step(0.24, []).isEmpty)
        #expect(step(1, anchors + [outside]).isEmpty)
        #expect(step(1.05, []) == [.recognized(.fourFingerTap)])
    }

    @Test(arguments: [true, false])
    func provenTemporaryPalmCanSpanRepeatedTapsWhileBothOriginalAnchorsStayDown(sameFrame: Bool) {
        let pair = Array(anchors.prefix(2))
        var r = GestureRecognizer(enabledGestures: both)
        func step(_ time: Double, _ points: [TouchPoint]) -> [RecognitionEvent] {
            r.process(TouchFrame(timestamp: time, builtIn: true, touches: points))
        }
        #expect(step(0, pair).isEmpty)
        // Edge and tapper arrive together. A three-anchor interpretation is impossible.
        #expect(step(0.2, pair + [edge, outside]).isEmpty)
        let newTap = point(5, 0.23)
        let firstLift = sameFrame ? pair + [edge, newTap] : pair + [edge]
        #expect(step(0.37, firstLift) == [.recognized(.twoAnchorTipTapRight)])
        if !sameFrame { #expect(step(0.40, pair + [edge, newTap]).isEmpty) }
        #expect(step(0.43, pair + [edge]) == [.recognized(.twoAnchorTipTapLeft)])
    }

    @Test func losingPalmEvidenceBetweenTapsCannotRedirectTheNextShortcut() {
        let pair = Array(anchors.prefix(2))
        var r = GestureRecognizer(enabledGestures: both)
        func step(_ time: Double, _ points: [TouchPoint]) -> [RecognitionEvent] {
            r.process(TouchFrame(timestamp: time, builtIn: true, touches: points))
        }
        #expect(step(0, pair).isEmpty)
        #expect(step(0.2, pair + [edge, outside]).isEmpty)
        #expect(step(0.24, pair + [edge]) == [.recognized(.twoAnchorTipTapRight)])

        // No fingers land and no tap is pending. Moving the old edge and returning
        // to its original position must still revoke its earlier identification.
        var shifted = edge
        shifted.x += 0.03
        #expect(step(0.30, pair + [shifted]).isEmpty)
        #expect(step(0.34, pair + [edge]).isEmpty)
        #expect(step(0.55, pair + [edge, outside]) == [.rejected(.threeAnchorTipTapRight, reason: .ambiguousPalm)])
        #expect(step(0.59, pair + [edge]).isEmpty)
    }

    @Test(arguments: [0.05, 0.42])
    func survivingSideContactNeedsNewSolitaryRestAndASeparateInwardGroup(restTime: Double) {
        var f = CornerPalmFilter()
        let side = point(8, 0.98, 0.66)
        let pair = Array(anchors.prefix(2))
        func sample(_ time: Double, _ touches: [TouchPoint]) -> TouchFrame {
            f.process(TouchFrame(timestamp: time, builtIn: true, touches: touches)).frame
        }
        #expect(sample(0, pair + [side]).ignoredPalmID == nil)
        #expect(sample(0.2, [pair[1], side]).ignoredPalmID == nil)
        #expect(sample(0.21, [side]).ignoredPalmID == nil)
        #expect(sample(0.21 + restTime, [side, pair[1]]).ignoredPalmID == nil)
        let newGroup = sample(0.22 + restTime, [side] + pair)
        #expect(newGroup.ignoredPalmID == (restTime > 0.1 ? side.id : nil))
    }

    @Test func fourSimultaneousTouchesRemainAnOrdinaryTapAndPhysicalPressRetainsAllFour() {
        var r = GestureRecognizer(enabledGestures: both.union([.fourFingerClick]))
        let four = anchors + [outside]
        #expect(r.process(TouchFrame(timestamp: 0, touches: four)).isEmpty)
        #expect(r.process(TouchFrame(timestamp: 0.08, touches: [])) == [.recognized(.fourFingerTap)])
        _ = r.process(TouchFrame(timestamp: 1, touches: anchors))
        _ = r.process(TouchFrame(timestamp: 1.18, touches: four))
        #expect(r.click(deviceID: 0) == [.recognized(.fourFingerClick)])
        #expect(r.process(TouchFrame(timestamp: 1.22, touches: anchors), physicalButtonHeld: true).isEmpty)
        #expect(r.process(TouchFrame(timestamp: 1.24, touches: [])).isEmpty)
    }
}

private func point(_ id: Int, _ x: Double, _ y: Double = 0.65) -> TouchPoint {
    TouchPoint(id: id, phase: .touching, x: x, y: y)
}
