import GestureCore
import Testing

struct HeldThreeAnchorTipTapTests {
    private struct Trackpad {
        var recognizer: GestureRecognizer
        let anchors = [point(1, 0.35), point(2, 0.50), point(3, 0.65)]
        let left = point(4, 0.20)
        let right = point(5, 0.80)

        init(_ enabled: Set<Gesture> = Set(Gesture.allCases)) {
            recognizer = GestureRecognizer(enabledGestures: enabled)
        }

        mutating func frame(_ t: Double, _ points: [TouchPoint], held: Bool = true,
                            allowed: Bool = true) -> [RecognitionEvent] {
            recognizer.process(TouchFrame(timestamp: t, deviceID: 19, builtIn: true, touches: points),
                               physicalButtonHeld: held, permitsStationaryThreeAnchorTap: allowed)
        }
    }

    @Test func aMappedOutsideTapWorksWithOneMakingFrameAndNoPressureWhileStationary() {
        var pad = Trackpad()
        #expect(pad.frame(0, pad.anchors, held: false).isEmpty)
        #expect(pad.frame(0.2, pad.anchors, allowed: false).isEmpty)
        var light = pad.left
        light.phase = .making
        #expect(pad.frame(0.3, pad.anchors).isEmpty)
        #expect(pad.frame(0.4, pad.anchors + [light]).isEmpty)
        #expect(pad.frame(0.408, pad.anchors) == [.recognized(.threeAnchorTipTapLeft)])
        #expect(pad.frame(0.45, []).isEmpty)
    }

    @Test func repeatedHeldTapsSettleExactlyOnceWhenTheNextTapperLandsOnTheSameFrame() {
        var pad = Trackpad()
        #expect(pad.frame(0, pad.anchors).isEmpty)
        #expect(pad.frame(0.2, pad.anchors + [pad.left]).isEmpty)
        #expect(pad.frame(0.24, pad.anchors + [pad.right]) == [.recognized(.threeAnchorTipTapLeft)])
        #expect(pad.frame(0.28, pad.anchors) == [.recognized(.threeAnchorTipTapRight)])
        #expect(pad.frame(0.31, [], held: false).isEmpty)
    }

    @Test(arguments: [false, true])
    func anUnassignedSideCannotFireAndSmallerTipTapsTapsAndHoldsStaySuppressed(hasThreeAnchorMapping: Bool) {
        var assigned: Set<Gesture> = [.tipTapLeft, .twoAnchorTipTapLeft, .threeFingerTap, .fourFingerTap,
                                      .threeFingerHold, .fourFingerHold]
        if hasThreeAnchorMapping { assigned.insert(.threeAnchorTipTapRight) }
        var pad = Trackpad(assigned)
        for count in 1...3 {
            let anchors = Array(pad.anchors.prefix(count))
            let t = Double(count)
            #expect(pad.frame(t, anchors).isEmpty)
            #expect(pad.frame(t + 0.2, anchors + [pad.left]).isEmpty)
            #expect(pad.frame(t + 0.25, anchors).isEmpty)
            #expect(pad.frame(t + 0.8, anchors).isEmpty)
            #expect(pad.frame(t + 0.9, []).isEmpty)
        }
        #expect(pad.frame(4, pad.anchors).isEmpty)
        #expect(pad.frame(4.2, pad.anchors + [pad.right]).isEmpty)
        #expect(pad.frame(4.24, pad.anchors) == (hasThreeAnchorMapping ? [.recognized(.threeAnchorTipTapRight)] : []))
        #expect(pad.frame(4.25, []).isEmpty)
        #expect(pad.frame(5, pad.anchors + [pad.left]).isEmpty)
        #expect(pad.frame(5.8, pad.anchors + [pad.left]).isEmpty)
        #expect(pad.frame(5.9, []).isEmpty)
    }

    @Test(arguments: [true, false])
    func losingPermissionOrReleasingTheButtonCannotFinishAPreviousTap(release: Bool) {
        var pad = Trackpad()
        #expect(pad.frame(0, pad.anchors).isEmpty)
        #expect(pad.frame(0.2, pad.anchors + [pad.left]).isEmpty)
        #expect(pad.frame(0.23, pad.anchors, held: !release, allowed: false).isEmpty)
        #expect(pad.frame(0.3, pad.anchors).isEmpty)
        #expect(pad.frame(0.4, pad.anchors + [pad.right]).isEmpty)
        #expect(pad.frame(0.45, pad.anchors) == [.recognized(.threeAnchorTipTapRight)])
        #expect(pad.frame(0.5, []).isEmpty)
    }

    @Test func reopeningTheGateMidStrokeNeverAdoptsTheAlreadyDownFourthFinger() {
        var pad = Trackpad()
        #expect(pad.frame(0, pad.anchors).isEmpty)
        #expect(pad.frame(0.2, pad.anchors + [pad.left]).isEmpty)
        #expect(pad.frame(0.21, pad.anchors + [pad.left], allowed: false).isEmpty)
        #expect(pad.frame(0.22, pad.anchors + [pad.left]).isEmpty)
        #expect(pad.frame(0.24, pad.anchors).isEmpty)
        #expect(pad.frame(0.3, pad.anchors + [pad.right]).isEmpty)
        #expect(pad.frame(0.31, pad.anchors) == [.recognized(.threeAnchorTipTapRight)])
    }

    @Test func anOrdinaryCandidateCannotFinishOnTheFirstPermittedHeldFrame() {
        var pad = Trackpad()
        #expect(pad.frame(0, pad.anchors, held: false).isEmpty)
        #expect(pad.frame(0.2, pad.anchors + [pad.left], held: false).isEmpty)
        #expect(pad.frame(0.24, pad.anchors).isEmpty)
        #expect(pad.frame(0.26, [], held: false).isEmpty)
    }

    @Test func dragCancellationMovementHoverAndAmbiguityCannotIssueAShortcut() {
        var pad = Trackpad()
        #expect(pad.frame(0, pad.anchors).isEmpty)
        var hover = pad.left
        hover.phase = .hovering
        #expect(pad.frame(0.2, pad.anchors + [hover]).isEmpty)
        #expect(pad.frame(0.24, pad.anchors).isEmpty)
        #expect(pad.frame(0.3, pad.anchors + [pad.left]).isEmpty)
        pad.recognizer.physicalDrag(deviceID: 19)
        #expect(pad.frame(0.34, pad.anchors).isEmpty)
        #expect(pad.frame(0.4, pad.anchors + [pad.left]).isEmpty)
        let moved = point(pad.left.id, 0.29)
        guard case .rejected(.threeAnchorTipTapLeft, .tapperMoved)? = pad.frame(0.42, pad.anchors + [moved]).first else {
            Issue.record("A moving tapper was not rejected")
            return
        }
        #expect(pad.frame(0.44, pad.anchors).isEmpty)
        #expect(pad.frame(0.5, []).isEmpty)
        let uncertain = Array(pad.anchors.prefix(2)) + [point(7, 0.98, 0.04)]
        #expect(pad.frame(1, uncertain).isEmpty)
        #expect(pad.frame(1.2, uncertain + [pad.left]) == [.rejected(.threeAnchorTipTapLeft, reason: .ambiguousPalm)])
        #expect(pad.frame(1.24, uncertain).isEmpty)
    }

    @Test(arguments: [false, true])
    func aButtonPressCannotCarryAnOldHoldDeadlineIntoANewContactSession(allowed: Bool) {
        var pad = Trackpad([.threeFingerHold, .threeAnchorTipTapLeft])
        #expect(pad.frame(0, pad.anchors, held: false).isEmpty)
        #expect(pad.frame(0.2, pad.anchors, allowed: allowed).isEmpty)
        #expect(pad.frame(0.4, [], allowed: allowed).isEmpty)
        #expect(pad.frame(1, pad.anchors, held: false).isEmpty)
        #expect(pad.frame(1.55, pad.anchors, held: false) == [.recognized(.threeFingerHold)])
    }

    @Test func ordinaryButtonSuppressionStaysTheDefault() {
        var r = GestureRecognizer()
        let pad = Trackpad()
        func heldFrame(_ t: Double, _ points: [TouchPoint]) -> [RecognitionEvent] {
            r.process(TouchFrame(timestamp: t, deviceID: 19, builtIn: true, touches: points), physicalButtonHeld: true)
        }
        #expect(heldFrame(0, pad.anchors).isEmpty)
        #expect(heldFrame(0.2, pad.anchors + [pad.left]).isEmpty)
        #expect(heldFrame(0.24, pad.anchors).isEmpty)
        #expect(heldFrame(0.3, []).isEmpty)
    }
}

private func point(_ id: Int, _ x: Double, _ y: Double = 0.6) -> TouchPoint {
    TouchPoint(id: id, phase: .touching, x: x, y: y)
}
