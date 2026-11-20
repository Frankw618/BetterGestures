import Foundation
import Testing
@testable import GestureCore

/// tiny script writer that mimics the trackpad's ~15ms frames.
private struct Script {
    var recognizer = GestureRecognizer()
    var time = 100.0
    var events: [RecognitionEvent] = []
    var device: UInt64 = 1

    /// sends the given contacts as a frame every 15ms for `duration`.
    mutating func hold(_ duration: Double, _ touches: TouchPoint...) {
        for _ in 0..<max(1, Int((duration / 0.015).rounded())) {
            frame(touches)
        }
    }

    mutating func frame(_ touches: [TouchPoint]) {
        events += recognizer.process(TouchFrame(timestamp: time, deviceID: device, touches: touches))
        time += 0.015
    }

    /// every finger lifts (empty frame).
    mutating func liftAll() { frame([]) }

    /// releases the pending single tap as if `after` seconds passed without a frame.
    mutating func flush(after: Double) {
        events += recognizer.flush(deviceID: device, time: time + after)
    }

    var recognized: [Gesture] {
        events.compactMap { if case .recognized(let g) = $0 { g } else { nil } }
    }

    var rejected: [Gesture] {
        events.compactMap { if case .rejected(let g, _) = $0 { g } else { nil } }
    }
}

private func touch(_ id: Int, _ x: Double, _ y: Double, _ phase: TouchPoint.Phase = .touching) -> TouchPoint {
    TouchPoint(id: id, phase: phase, x: x, y: y)
}

private let fourFingers = [touch(1, 0.2, 0.5), touch(2, 0.4, 0.6), touch(3, 0.6, 0.6), touch(4, 0.8, 0.5)]
private let fiveFingers = fourFingers + [touch(5, 0.5, 0.1)]

struct CornerTipTapTests {
    let anchors = [touch(1, 0.40, 0.65), touch(2, 0.55, 0.70)]
    let left = touch(3, 0.26, 0.55), right = touch(4, 0.65, 0.56)
    let corner = touch(7, 0.98, 0.05)

    enum Arrival: CaseIterable { case withAnchors, afterAnchors, withTapper, duringTap }
    @Test(arguments: Arrival.allCases, [false, true])
    func firstTapAndAlternatingRepeatsWorkInBothCorners(arrival: Arrival, mirror: Bool) {
        var r = GestureRecognizer()
        var events: [RecognitionEvent] = []
        @discardableResult
        func send(_ time: Double, _ points: [TouchPoint]) -> TouchFrame {
            let contacts = points.map { point in
                var p = point
                if mirror { p.x = 1 - p.x }
                return p
            }
            let frame = TouchFrame(timestamp: time, deviceID: 1, builtIn: true, touches: contacts)
            events += r.process(frame)
            return r.tipTapFrame(for: frame)
        }
        send(0, arrival == .withAnchors ? anchors + [corner] : anchors)
        if arrival == .afterAnchors { send(0.20, anchors + [corner]) }
        if arrival == .duringTap { send(0.24, anchors + [left]) }
        let active = send(0.26, anchors + [left, corner])
        #expect(active.ignoredPalmID == corner.id)
        #expect(active.touches.count == 4)
        #expect(active.pressedTouches.map(\.id) == [1, 2, 3])
        // The next tap can land in the very frame in which the first one lifts.
        let next = send(0.28, anchors + [right, corner])
        #expect(next.ignoredPalmID == corner.id)
        let released = send(0.31, anchors + [corner])
        #expect(released.ignoredPalmID == nil)
        send(0.32, [])
        let expected: [Gesture] = mirror ? [.twoAnchorTipTapRight, .twoAnchorTipTapLeft]
            : [.twoAnchorTipTapLeft, .twoAnchorTipTapRight]
        #expect(events == expected.map(RecognitionEvent.recognized))
    }

    enum Change: CaseIterable { case moved, lifted, changedID, secondCorner, tooNear }
    @Test(arguments: Change.allCases)
    func changingTheCornerCancelsOnlyThatAttempt(change: Change) {
        var r = GestureRecognizer()
        func frame(_ time: Double, _ points: [TouchPoint]) -> TouchFrame {
            TouchFrame(timestamp: time, builtIn: true, touches: points)
        }
        _ = r.process(frame(0, anchors))
        _ = r.process(frame(0.20, anchors + [left, corner]))
        var others = [left, corner]
        switch change {
        case .moved: others[1].y += 0.04
        case .lifted: others.removeLast()
        case .changedID: others[1].id = 10
        case .secondCorner: others.append(touch(8, 0.03, 0.06))
        case .tooNear: others[0].y = 0.34
        }
        let changed = frame(0.23, anchors + others)
        #expect(r.process(changed) == [.rejected(.twoAnchorTipTapLeft, reason: .cornerContactChanged)])
        #expect(r.tipTapFrame(for: changed).ignoredPalmID == nil)
        // Both anchors remain. A fresh normal tap can start again.
        #expect(r.process(frame(0.26, anchors)).isEmpty)
        #expect(r.process(frame(0.30, anchors + [right])).isEmpty)
        #expect(r.process(frame(0.34, anchors)) == [.recognized(.twoAnchorTipTapRight)])
    }

    @Test func aStableCornerMayLiftWithTheTapperWhenBothAnchorsRemain() {
        var r = GestureRecognizer()
        func send(_ time: Double, _ points: [TouchPoint]) -> [RecognitionEvent] {
            r.process(TouchFrame(timestamp: time, builtIn: true, touches: points))
        }
        #expect(send(0, anchors).isEmpty)
        #expect(send(0.20, anchors + [corner, left]).isEmpty)
        var atLift = anchors
        atLift[0].y += 0.024  // the usual isolated anchor deflection on tapper lift
        #expect(send(0.23, atLift) == [.recognized(.twoAnchorTipTapLeft)])
        #expect(send(0.25, []).isEmpty)
    }

    enum CornerIDChange: CaseIterable { case beforeTapperLift, withTapperLift, afterTapperLift }
    @Test(arguments: CornerIDChange.allCases, [false, true])
    func aReplacementPalmNeverFiresTheOppositeShortcut(change: CornerIDChange, mirror: Bool) {
        var r = GestureRecognizer()
        var events: [RecognitionEvent] = []
        func send(_ time: Double, _ points: [TouchPoint]) {
            let touches = points.map { point in
                var p = point
                if mirror { p.x = 1 - p.x }
                return p
            }
            events += r.process(TouchFrame(timestamp: time, builtIn: true, touches: touches))
        }
        var replacement = corner
        replacement.id = 8
        send(0, anchors)
        send(0.20, anchors + [left, corner])
        send(0.212, anchors + [left, corner])
        if change == .beforeTapperLift { send(0.216, anchors + [left, replacement]) }
        if change == .afterTapperLift { send(0.224, anchors + [corner]) }
        send(0.232, anchors + [replacement])
        // Another ID can replace that same corner before the hand lifts.
        replacement.id = 9
        send(0.240, anchors + [replacement])
        send(0.256, anchors)
        let attempted: Gesture = mirror ? .twoAnchorTipTapRight : .twoAnchorTipTapLeft
        let settled: RecognitionEvent = change == .afterTapperLift
            ? .recognized(attempted) : .rejected(attempted, reason: .cornerContactChanged)
        #expect(events == [settled])
        // With an observed gap, a new deliberate corner tap is still a real right/left tap.
        send(0.30, anchors + [replacement])
        send(0.33, anchors)
        #expect(events == [settled, .recognized(mirror ? .twoAnchorTipTapLeft : .twoAnchorTipTapRight)])
    }

    enum NewEdgeTouch: CaseIterable { case timeGap, skippedFrame, differentPosition }
    @Test(arguments: NewEdgeTouch.allCases)
    func aFreshTouchInTheSameCornerCanStillTap(reason: NewEdgeTouch) {
        var r = GestureRecognizer()
        func send(_ time: Double, _ index: Int, _ points: [TouchPoint]) -> [RecognitionEvent] {
            r.process(TouchFrame(timestamp: time, frameID: index, builtIn: true, touches: points))
        }
        #expect(send(0, 1, anchors).isEmpty)
        #expect(send(0.20, 2, anchors + [corner, left]).isEmpty)
        #expect(send(0.224, 3, anchors + [corner]) == [.recognized(.twoAnchorTipTapLeft)])
        var edge = corner
        edge.id = 10
        if reason == .differentPosition { edge.x -= 0.05 }
        let time = reason == .timeGap ? 0.420 : 0.232
        let index = reason == .skippedFrame ? 6 : 4
        #expect(send(time, index, anchors + [edge]).isEmpty)
        #expect(send(time + 0.032, index + 1, anchors) == [.recognized(.twoAnchorTipTapRight)])
    }

    @Test func cornerRemainsAvailableForAnIntentionalTapAndAnOrdinaryFourFingerGesture() {
        var r = GestureRecognizer()
        func send(_ time: Double, _ points: [TouchPoint]) -> [RecognitionEvent] {
            r.process(TouchFrame(timestamp: time, builtIn: true, touches: points))
        }
        #expect(send(0, anchors).isEmpty)
        #expect(send(0.20, anchors + [corner]).isEmpty)
        #expect(send(0.23, anchors) == [.recognized(.twoAnchorTipTapRight)])
        #expect(send(0.25, []).isEmpty)
        let all = anchors + [left, corner]
        #expect(send(1, all).isEmpty)
        #expect(send(1.05, []) == [.recognized(.fourFingerTap)])
        #expect(send(2, all).isEmpty)
        #expect(send(2.6, all) == [.recognized(.fourFingerHold)])
        #expect(send(2.7, []).isEmpty)
        #expect(send(3, all).isEmpty)
        let swiped = all.map { var point = $0; point.x -= 0.15; return point }
        #expect(send(3.05, swiped) == [.recognized(.fourFingerSwipeLeft)])
    }

    @Test func physicalPressAndDragRetainAllFourContactsDuringACandidate() {
        var r = GestureRecognizer()
        let all = TouchFrame(timestamp: 0.3, builtIn: true, touches: anchors + [left, corner])
        _ = r.process(TouchFrame(timestamp: 0, builtIn: true, touches: anchors))
        _ = r.process(all)
        #expect(r.tipTapFrame(for: all).pressedTouches.count == 3)
        #expect(r.click(deviceID: 0) == [.recognized(.fourFingerClick)])
        #expect(r.tipTapFrame(for: all).pressedTouches.count == 4)
        let resting = TouchFrame(timestamp: 0.4, builtIn: true, touches: anchors + [corner])
        #expect(r.process(resting, physicalButtonHeld: true).isEmpty)
        let later = TouchFrame(timestamp: 1, builtIn: true, touches: anchors + [right, corner])
        #expect(r.process(later, physicalButtonHeld: true).isEmpty)
        #expect(r.tipTapFrame(for: later).ignoredPalmID == nil)
    }

    @Test func unfilteredExternalPadKeepsFourContacts() {
        var r = GestureRecognizer()
        _ = r.process(TouchFrame(timestamp: 0, builtIn: false, touches: anchors))
        let four = TouchFrame(timestamp: 0.20, builtIn: false, touches: anchors + [left, corner])
        #expect(r.process(four).isEmpty)
        #expect(r.tipTapFrame(for: four) == four)
        #expect(r.process(TouchFrame(timestamp: 0.24, builtIn: false, touches: anchors + [corner])).isEmpty)
        #expect(r.process(TouchFrame(timestamp: 0.26, builtIn: false, touches: [])) == [.recognized(.fourFingerTap)])
    }
}

@Test func pressedContactsStayInFrameOrderWhenRawTouchesChange() {
    let making = touch(1, 0.2, 0.5, .making), touching = touch(2, 0.3, 0.5)
    let hover = touch(3, 0.4, 0.5, .hovering), lifted = touch(4, 0.5, 0.5, .breaking)
    var frame = TouchFrame(timestamp: 10, touches: [making, hover, touching, lifted])
    #expect(frame.pressedTouches == [making, touching])
    let original = frame
    frame.touches[0].phase = .leaving
    #expect(frame.pressedTouches == [touching])
    #expect(original.pressedTouches == [making, touching])
    frame.touches = []
    #expect(frame.pressedTouches.isEmpty)
}

struct FourFingerTapTests {
    @Test func quickStationaryTapIsRecognized() {
        var s = Script()
        s.frame(fourFingers)
        s.hold(0.1, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3])
        s.liftAll()
        #expect(s.recognized == [.fourFingerTap])
    }

    @Test func staggeredLandingWithinLimitIsRecognized() {
        var s = Script()
        s.frame([fourFingers[0]])
        s.frame(Array(fourFingers[0...1]))
        s.frame(Array(fourFingers[0...2]))
        s.hold(0.1, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3])
        s.frame(Array(fourFingers[2...3]))  // fingers lift one by one
        s.liftAll()
        #expect(s.recognized == [.fourFingerTap])
    }

    @Test func liftingThroughBreakingPhaseCountsAsLift() {
        var s = Script()
        s.hold(0.1, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3])
        s.frame(fourFingers.map { var t = $0; t.phase = .breaking; return t })
        #expect(s.recognized == [.fourFingerTap])
    }

    @Test func holdingTooLongIsRejected() {
        var s = Script()
        s.hold(0.4, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3])
        s.liftAll()
        #expect(s.recognized.isEmpty)
        #expect(s.rejected == [.fourFingerTap])
    }

    @Test func movingIsRejected() {
        var s = Script()
        s.hold(0.05, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3])
        s.hold(0.05, touch(1, 0.2, 0.6), touch(2, 0.4, 0.7), touch(3, 0.6, 0.7), touch(4, 0.8, 0.6))
        s.liftAll()
        #expect(s.recognized.isEmpty)
        #expect(s.rejected == [.fourFingerTap])
    }

    @Test func fiveFingerTapIsRecognized() {
        var s = Script()
        s.hold(0.1, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3], touch(5, 0.5, 0.1))
        s.liftAll()
        #expect(s.recognized == [.fiveFingerTap])
    }

    @Test func sixContactsAreIgnored() {
        var s = Script()
        s.hold(0.1, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3], touch(5, 0.5, 0.1), touch(6, 0.9, 0.1))
        s.liftAll()
        #expect(s.events.isEmpty)
    }

    @Test func hoveringContactsDoNotCount() {
        var s = Script()
        let palm = touch(9, 0.9, 0.05, .hovering)
        s.hold(0.1, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3], palm)
        s.hold(0.03, palm)  // palm edge still near; fingers lifted
        #expect(s.recognized == [.fourFingerTap])
    }
}

struct TipTapTests {
    let anchor = touch(1, 0.5, 0.5)

    @Test func tapRightOfRestingFinger() {
        var s = Script()
        s.hold(0.3, anchor)
        s.hold(0.1, anchor, touch(2, 0.7, 0.5))
        s.hold(0.1, anchor)
        #expect(s.recognized == [.tipTapRight])
    }

    @Test func tapLeftOfRestingFinger() {
        var s = Script()
        s.hold(0.3, anchor)
        s.hold(0.1, anchor, touch(2, 0.3, 0.55))
        s.hold(0.1, anchor)
        #expect(s.recognized == [.tipTapLeft])
    }

    @Test func repeatedTapsWhileAnchorRests() {
        var s = Script()
        s.hold(0.3, anchor)
        s.hold(0.1, anchor, touch(2, 0.7, 0.5))
        s.hold(0.1, anchor)
        s.hold(0.1, anchor, touch(3, 0.3, 0.5))
        s.hold(0.1, anchor)
        s.hold(0.1, anchor, touch(4, 0.7, 0.5))
        s.hold(0.1, anchor)
        s.liftAll()
        #expect(s.recognized == [.tipTapRight, .tipTapLeft, .tipTapRight])
    }

    @Test func liftingBothTogetherIsRejected() {
        // if the resting and tapping fingers lift in the same frame the intent is unclear; no trigger.
        var s = Script()
        s.hold(0.3, anchor)
        s.hold(0.1, anchor, touch(2, 0.7, 0.5))
        s.liftAll()
        #expect(s.recognized.isEmpty)
        #expect(s.rejected == [.tipTapRight])
    }

    @Test func simultaneousTwoFingerTapIsIgnored() {
        // the system's two-finger tap (secondary click); must not count as tiptap.
        var s = Script()
        s.frame([anchor])
        s.hold(0.1, anchor, touch(2, 0.7, 0.5))
        s.liftAll()
        #expect(s.events.isEmpty)
    }

    @Test func slowTapIsRejected() {
        var s = Script()
        s.hold(0.3, anchor)
        s.hold(0.5, anchor, touch(2, 0.7, 0.5))
        s.hold(0.1, anchor)
        #expect(s.recognized.isEmpty)
        #expect(s.rejected == [.tipTapRight])
    }

    @Test func movingAnchorIsRejected() {
        // two-finger scroll: first finger rests, second lands, then both move together.
        var s = Script()
        s.hold(0.3, anchor)
        s.frame([anchor, touch(2, 0.7, 0.5)])
        s.frame([touch(1, 0.5, 0.55), touch(2, 0.7, 0.55)])
        s.liftAll()
        #expect(s.recognized.isEmpty)
        #expect(s.rejected == [.tipTapRight])
    }

    @Test func movingTapperIsRejected() {
        var s = Script()
        s.hold(0.3, anchor)
        s.frame([anchor, touch(2, 0.7, 0.5)])
        s.frame([anchor, touch(2, 0.8, 0.5)])
        s.hold(0.1, anchor)
        #expect(s.recognized.isEmpty)
        #expect(s.rejected == [.tipTapRight])
    }

    @Test func anchorLiftingFirstIsRejected() {
        var s = Script()
        s.hold(0.3, anchor)
        s.hold(0.05, anchor, touch(2, 0.7, 0.5))
        s.hold(0.05, touch(2, 0.7, 0.5))
        s.liftAll()
        #expect(s.recognized.isEmpty)
        #expect(s.rejected == [.tipTapRight])
    }

    @Test func lateThirdFingerCancels() {
        // if the second tapping finger lands after the pair window, the tiptap is cancelled.
        var s = Script()
        s.hold(0.3, anchor)
        s.hold(0.1, anchor, touch(2, 0.7, 0.5))
        s.hold(0.05, anchor, touch(2, 0.7, 0.5), touch(3, 0.8, 0.5))
        s.hold(0.1, anchor)
        s.liftAll()
        #expect(s.recognized.isEmpty)
        // the session reached 3 fingers but lasted long because of the resting finger: the 3-finger tap is rejected too.
        #expect(s.rejected == [.tipTapRight, .threeFingerTap])
    }

    @Test(arguments: [0.1, 0.15])
    func lateThirdFingerCannotFallBackToQuickThreeFingerTap(minHold: Double) {
        var s = Script()
        s.recognizer.tuning.tipTapAnchorMinHold = minHold
        let second = touch(2, 0.7, 0.5), third = touch(3, 0.8, 0.5)
        s.hold(0.165, anchor)
        s.hold(0.09, anchor, second)
        s.frame([anchor, second, third])
        s.liftAll()
        #expect(s.events == [.rejected(.tipTapRight, reason: .extraFingerLanded)])
    }

    @Test func twoContactRejectionDoesNotDisqualifyLaterThreeFingerTap() {
        var s = Script()
        let second = touch(2, 0.7, 0.5)
        s.hold(0.165, anchor)
        s.frame([anchor, second])
        s.frame([second]) // first anchor lifted; the third finger was never involved
        s.frame([second, touch(3, 0.8, 0.5), touch(4, 0.9, 0.5)])
        s.liftAll()
        #expect(s.events == [.rejected(.tipTapRight, reason: .anchorLifted), .recognized(.threeFingerTap)])
    }

    @Test func devicesAreTrackedSeparately() {
        // a finger resting on the built-in trackpad doesn't make a tiptap with a tap on the magic trackpad.
        var s = Script()
        s.device = 1
        s.hold(0.3, anchor)
        s.device = 2
        s.hold(0.1, touch(2, 0.7, 0.5))
        s.liftAll()
        s.device = 1
        s.hold(0.1, anchor)
        #expect(s.events.isEmpty)
    }
}

struct TuningConfigTests {
    @Test func partialTuningKeepsDefaults() throws {
        let json = #"{"gestures": {}, "tuning": {"tipTapMaxDuration": 0.5}}"#
        let config = try JSONDecoder().decode(GestureConfig.self, from: Data(json.utf8))
        var expected = RecognizerTuning()
        expected.tipTapMaxDuration = 0.5
        #expect(config.tuning == expected)
    }

    @Test func missingTuningUsesDefaults() throws {
        let json = #"{"gestures": {"fourFingerTap": "cmd+w"}}"#
        let config = try JSONDecoder().decode(GestureConfig.self, from: Data(json.utf8))
        #expect(config.tuning == RecognizerTuning())
    }

    @Test func tuningChangesOutcome() {
        var tuning = RecognizerTuning()
        tuning.tapMaxDuration = 0.45
        var s = Script(recognizer: GestureRecognizer(tuning: tuning))
        s.hold(0.4, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3])
        s.liftAll()
        #expect(s.recognized == [.fourFingerTap])
    }
}

struct ThreeFingerTests {
    let start = [touch(1, 0.3, 0.5), touch(2, 0.5, 0.55), touch(3, 0.7, 0.5)]

    /// moves three fingers by (dx, dy) every frame for `steps` frames.
    fileprivate func move(_ s: inout Script, from touches: [TouchPoint], dx: [Double], dy: [Double], steps: Int) -> [TouchPoint] {
        var current = touches
        for _ in 0..<steps {
            for i in current.indices {
                current[i].x += dx[i]
                current[i].y += dy[i]
            }
            s.frame(current)
        }
        return current
    }

    fileprivate func swipe(from touches: [TouchPoint]? = nil, dx: Double, dy: Double) -> Script {
        let touches = touches ?? start
        var s = Script()
        s.frame(touches)
        let end = move(&s, from: touches, dx: touches.map { _ in dx }, dy: touches.map { _ in dy }, steps: 12)
        s.frame(end)
        s.liftAll()
        return s
    }

    @Test func tapIsRecognized() {
        var s = Script()
        s.hold(0.1, start[0], start[1], start[2])
        s.liftAll()
        #expect(s.recognized == [.threeFingerTap])
    }

    @Test func swipesInAllDirections() {
        #expect(swipe(dx: -0.02, dy: 0).recognized == [.threeFingerSwipeLeft])
        #expect(swipe(dx: 0.02, dy: 0).recognized == [.threeFingerSwipeRight])
        #expect(swipe(dx: 0, dy: 0.02).recognized == [.threeFingerSwipeUp])
        #expect(swipe(dx: 0, dy: -0.02).recognized == [.threeFingerSwipeDown])
    }

    @Test func swipeFiresOnceAndSuppressesTap() {
        let s = swipe(dx: 0.02, dy: 0)  // 0.24 travel: twice the threshold
        #expect(s.events == [.recognized(.threeFingerSwipeRight)])
    }

    @Test func swipeFiresBeforeLift() {
        var s = Script()
        s.frame(start)
        _ = move(&s, from: start, dx: [0.02, 0.02, 0.02], dy: [0, 0, 0], steps: 7)
        #expect(s.recognized == [.threeFingerSwipeRight])
    }

    @Test func shortMovementIsNeitherSwipeNorTap() {
        let s = swipe(dx: 0.005, dy: 0)  // 0.06: too much for a tap, too little for a swipe
        #expect(s.recognized.isEmpty)
        #expect(s.rejected == [.threeFingerTap])
    }

    @Test func diagonalIsRejected() {
        let s = swipe(dx: 0.02, dy: 0.018)
        #expect(s.recognized.isEmpty)
        #expect(s.rejected == [.threeFingerSwipeRight])
    }

    @Test func pinchIsNotASwipe() {
        var s = Script()
        s.frame(start)
        _ = move(&s, from: start, dx: [0.01, 0, -0.01], dy: [0, -0.005, 0], steps: 12)
        s.liftAll()
        #expect(s.recognized.isEmpty)
        #expect(!s.rejected.contains(.threeFingerSwipeRight))
    }

    @Test func oneStationaryFingerIsRejected() {
        // two fingers move, one stays: the average passes the threshold but the fingers don't agree.
        var s = Script()
        s.frame(start)
        _ = move(&s, from: start, dx: [0.025, 0.025, 0], dy: [0, 0, 0], steps: 12)
        s.liftAll()
        #expect(s.recognized.isEmpty)
        #expect(s.rejected == [.threeFingerSwipeRight])
    }

    @Test func measuresFromThirdFingerLanding() {
        // the first two fingers move first; measuring starts when the third lands.
        var s = Script()
        s.frame(Array(start[0...1]))
        let two = move(&s, from: Array(start[0...1]), dx: [0.02, 0.02], dy: [0, 0], steps: 5)
        s.frame(two + [start[2]])
        _ = move(&s, from: two + [start[2]], dx: [0.005, 0.005, 0.005], dy: [0, 0, 0], steps: 5)
        #expect(s.recognized.isEmpty)
    }

    @Test func fourFingerSwipesInAllDirections() {
        #expect(swipe(from: fourFingers, dx: -0.02, dy: 0).events == [.recognized(.fourFingerSwipeLeft)])
        #expect(swipe(from: fourFingers, dx: 0.02, dy: 0).events == [.recognized(.fourFingerSwipeRight)])
        #expect(swipe(from: fourFingers, dx: 0, dy: 0.02).events == [.recognized(.fourFingerSwipeUp)])
        #expect(swipe(from: fourFingers, dx: 0, dy: -0.02).events == [.recognized(.fourFingerSwipeDown)])
    }

    @Test func fiveFingerSwipesInAllDirections() {
        #expect(swipe(from: fiveFingers, dx: -0.02, dy: 0).events == [.recognized(.fiveFingerSwipeLeft)])
        #expect(swipe(from: fiveFingers, dx: 0.02, dy: 0).events == [.recognized(.fiveFingerSwipeRight)])
        #expect(swipe(from: fiveFingers, dx: 0, dy: 0.02).events == [.recognized(.fiveFingerSwipeUp)])
        #expect(swipe(from: fiveFingers, dx: 0, dy: -0.02).events == [.recognized(.fiveFingerSwipeDown)])
    }

    @Test func fiveFingerPinchIsNotASwipe() {
        var s = Script()
        s.frame(fiveFingers)
        _ = move(&s, from: fiveFingers, dx: [0.015, 0.008, 0, -0.008, -0.015], dy: [0, 0, 0, 0, 0.015], steps: 15)
        s.liftAll()
        #expect(s.recognized.isEmpty)
    }

    @Test func sixFingerMoveIsNotASwipe() {
        let six = fiveFingers + [touch(6, 0.9, 0.1)]
        let s = swipe(from: six, dx: 0.02, dy: 0)
        #expect(s.events.isEmpty)
    }

    @Test func liftingAfterFourFingerSwipeDoesNotFireAgain() {
        var s = Script()
        s.frame(fourFingers)
        let end = move(&s, from: fourFingers, dx: [0.02, 0.02, 0.02, 0.02], dy: [0, 0, 0, 0], steps: 12)
        // one finger lifts, the other three keep going.
        _ = move(&s, from: Array(end[0...2]), dx: [0.02, 0.02, 0.02], dy: [0, 0, 0], steps: 12)
        s.liftAll()
        #expect(s.events == [.recognized(.fourFingerSwipeRight)])
    }
}

struct TipTapVariantTests {
    let left = touch(1, 0.4, 0.5)
    let right = touch(2, 0.5, 0.52)

    @Test func twoAnchorsTapRight() {
        var s = Script()
        s.hold(0.3, left, right)
        s.hold(0.1, left, right, touch(3, 0.7, 0.5))
        s.hold(0.1, left, right)
        #expect(s.recognized == [.twoAnchorTipTapRight])
    }

    @Test func twoAnchorsTapLeft() {
        var s = Script()
        s.hold(0.3, left, right)
        s.hold(0.1, left, right, touch(3, 0.2, 0.5))
        s.hold(0.1, left, right)
        #expect(s.recognized == [.twoAnchorTipTapLeft])
    }

    @Test(arguments: [false, true], [false, true])
    func outsideTapMayEndWithOneRestingFinger(tapOnRight: Bool, keepRightAnchor: Bool) {
        var s = Script()
        let remaining = keepRightAnchor ? right : left
        s.hold(0.18, left, right)
        s.hold(0.06, left, right, touch(3, tapOnRight ? 0.7 : 0.2, 0.5))
        #expect(s.events.isEmpty)
        s.frame([remaining])
        let expected = RecognitionEvent.recognized(tapOnRight ? .twoAnchorTipTapRight : .twoAnchorTipTapLeft)
        #expect(s.events == [expected])
        s.liftAll()
        #expect(s.events == [expected])
    }

    @Test func sharedLiftRequiresAnOriginalStableAnchorAndNoReplacement() {
        let tapper = touch(3, 0.7, 0.5)
        for ending in [[], [right, tapper], [right, touch(4, 0.6, 0.5)], [touch(2, 0.57, 0.52)]] {
            var s = Script()
            s.hold(0.18, left, right)
            s.hold(0.06, left, right, tapper)
            s.frame(ending)
            s.liftAll()
            #expect(s.recognized.isEmpty)
            #expect(s.rejected.contains(.twoAnchorTipTapRight))
        }
    }

    @Test func sharedLiftStillRequiresAnOutsideTapWithinDurationAndMovementLimits() {
        for (x, seconds, displacement) in [(0.45, 0.06, 0.0), (0.7, 0.32, 0), (0.7, 0.06, 0.08)] {
            var s = Script()
            s.hold(0.18, left, right)
            s.frame([left, right, touch(3, x, 0.5)])
            s.hold(seconds, left, right, touch(3, x + displacement, 0.5))
            s.frame([right])
            s.liftAll()
            #expect(s.recognized.isEmpty)
        }
    }

    @Test func finalFrameAllowsOneSmallSupportingFingerDeflection() {
        // Replay the positions around the middle of three right taps in the build 17 trace.
        let a = touch(8, 0.375, 0.703), b = touch(10, 0.257, 0.584), tapper = touch(3, 0.434, 0.851)
        let shift = touch(8, 0.385, 0.728)
        var s = Script()
        s.hold(0.18, a, b)
        s.hold(0.08, a, b, tapper)
        s.frame([shift, b])
        #expect(s.events == [.recognized(.twoAnchorTipTapRight)])
        s.frame([a, b])
        s.liftAll()
        #expect(s.events == [.recognized(.twoAnchorTipTapRight)])
    }

    @Test func liftOffAllowanceDoesNotCoverEarlyOrCoordinatedMotion() {
        let tapper = touch(3, 0.7, 0.5), shifted = touch(1, left.x + 0.026, left.y)
        for ending in [[shifted, right, tapper], [shifted, touch(2, right.x + 0.023, right.y)],
                       [touch(1, left.x + 0.029, left.y), right], [shifted]] {
            var s = Script()
            s.hold(0.18, left, right)
            s.hold(0.06, left, right, tapper)
            s.frame(ending)
            s.liftAll()
            #expect(s.recognized.isEmpty)
            #expect(s.rejected.contains(.twoAnchorTipTapRight))
        }
    }

    @Test(arguments: [
        [Gesture.twoAnchorTipTapLeft, .twoAnchorTipTapLeft, .twoAnchorTipTapLeft],
        [Gesture.twoAnchorTipTapLeft, .twoAnchorTipTapRight, .twoAnchorTipTapLeft, .twoAnchorTipTapRight],
    ])
    func rapidTwoAnchorTipTapsFireOnceOnEachLift(_ gestures: [Gesture]) {
        var s = Script()
        s.recognizer.tuning.tipTapAnchorMinHold = 0.1
        s.hold(0.105, left, right)
        var expected: [RecognitionEvent] = []
        for gesture in gestures {
            let x = gesture == .twoAnchorTipTapLeft ? 0.2 : 0.7
            s.frame([left, right, touch(3, x, 0.5)])
            #expect(s.events == expected)
            s.frame([left, right])
            expected.append(.recognized(gesture))
            #expect(s.events == expected)
        }
        s.liftAll()
        #expect(s.events == expected)
    }

    @Test(arguments: [0.1, 0.15])
    func ambiguousTipTapCannotFallBackToThreeFingerTap(minHold: Double) {
        var s = Script()
        s.recognizer.tuning.tipTapAnchorMinHold = minHold
        let a = touch(1, 0.3, 0.5), b = touch(2, 0.7, 0.5)
        s.hold(0.18, a, b)
        s.frame([a, b, touch(3, 0.55, 0.6)])
        s.frame([a, b])
        s.liftAll()
        #expect(s.events == [.rejected(.twoAnchorTipTapRight, reason: .tappersOnBothSides)])

        s.frame([a])
        s.frame([a, b])
        s.frame([a, b, touch(3, 0.55, 0.6)])
        s.liftAll()
        #expect(s.recognized == [.threeFingerTap])
    }

    @Test(arguments: [0.1, 0.15])
    func continuousScrollCannotTriggerTipTapButSettledAnchorsCan(minHold: Double) {
        var s = Script()
        s.recognizer.tuning.tipTapAnchorMinHold = minHold
        func anchors(_ step: Int) -> [TouchPoint] {
            let y = 0.2 + Double(step) * 0.01
            return [touch(1, 0.4, y), touch(2, 0.5, y)]
        }
        let tapLeft = touch(3, 0.2, 0.4), tapRight = touch(3, 0.7, 0.4)
        for i in 0...20 { s.frame(anchors(i)) }
        s.frame(anchors(21) + [tapLeft])
        let settled = anchors(22)
        s.frame(settled)
        #expect(s.recognized.isEmpty)

        s.hold(minHold + 0.03, settled[0], settled[1])
        s.frame(settled + [tapLeft])
        s.frame(settled)
        s.frame(settled + [tapRight])
        s.frame(settled)
        s.liftAll()
        #expect(s.recognized == [.twoAnchorTipTapLeft, .twoAnchorTipTapRight])
    }

    @Test(arguments: [0.1, 0.15], [0.0, 0.0125])
    func recentMovementBetweenTheTwoTolerancesCannotTriggerEitherAction(minHold: Double, offset: Double) {
        var s = Script()
        s.recognizer.tuning.tipTapAnchorMinHold = minHold
        s.frame([left, right])
        s.hold(0.18, touch(1, left.x, left.y - offset), right)
        let shifted = touch(1, left.x, left.y - offset + 0.025)
        s.frame([shifted, right])
        s.frame([shifted, right, touch(3, 0.2, 0.5)])
        s.frame([shifted, right])
        s.liftAll()
        #expect(s.recognized.isEmpty)
    }

    @Test func rejectedTipTapAllowsAnotherTipTapWithoutLiftingAnchors() {
        var s = Script()
        s.hold(0.18, left, right)
        s.frame([left, right, touch(3, 0.45, 0.5)])
        s.frame([left, right])
        // Slight anchor jitter stays within the configured movement tolerance.
        let adjusted = touch(1, left.x, left.y + 0.005)
        s.frame([adjusted, right, touch(3, 0.2, 0.5)])
        s.frame([adjusted, right])
        s.liftAll()
        #expect(s.rejected.count == 1)
        #expect(s.recognized == [.twoAnchorTipTapLeft])
    }

    @Test func rejectedTipTapCanStillBecomeAThreeFingerSwipe() {
        var s = Script()
        s.hold(0.18, left, right)
        let fingers = [left, right, touch(3, 0.7, 0.5)]
        s.frame(fingers)
        s.frame(fingers.map { touch($0.id, $0.x + 0.04, $0.y) })
        s.frame(fingers.map { touch($0.id, $0.x + 0.14, $0.y) })
        s.liftAll()
        #expect(s.rejected == [.twoAnchorTipTapRight])
        #expect(s.recognized == [.threeFingerSwipeRight])
    }

    @Test(arguments: [false, true])
    func onlyARecognizedSwipeCancelsItsOverlappingTipTap(diagonal: Bool) {
        var s = Script()
        s.recognizer.tuning.swipeMinDistance = 0.03
        s.recognizer.tuning.tipTapAnchorMaxMovement = 0.05
        s.recognizer.tuning.tipTapMaxMovement = 0.05
        s.hold(0.18, left, right)
        let fingers = [left, right, touch(3, 0.7, 0.5)]
        s.frame(fingers)
        let shifted = fingers.map { touch($0.id, $0.x + 0.035, $0.y + (diagonal ? 0.025 : 0)) }
        let anchors = Array(shifted.prefix(2))
        s.frame(shifted)
        #expect(s.recognized == (diagonal ? [] : [.threeFingerSwipeRight]))
        #expect(s.rejected == (diagonal ? [.threeFingerSwipeRight] : []))
        s.frame(anchors)
        let firstGesture: Gesture = diagonal ? .twoAnchorTipTapRight : .threeFingerSwipeRight
        #expect(s.recognized == [firstGesture])
        s.frame(anchors + [touch(4, 0.2, 0.5)])
        s.frame(anchors)
        s.liftAll()
        #expect(s.recognized == [firstGesture, .twoAnchorTipTapLeft])
    }

    @Test func quickTwoAnchorTapIsNotAlsoAThreeFingerTap() {
        var s = Script()
        s.hold(0.18, left, right)
        s.hold(0.05, left, right, touch(3, 0.7, 0.5))
        s.hold(0.03, left, right)
        s.liftAll()
        #expect(s.events == [.recognized(.twoAnchorTipTapRight)])
    }

    @Test func twoFingersTapTogether() {
        var s = Script()
        s.hold(0.3, left)
        s.hold(0.1, left, touch(2, 0.6, 0.5), touch(3, 0.7, 0.5))
        s.hold(0.1, left)
        #expect(s.recognized == [.twoFingerTipTapRight])
    }

    @Test func twoFingersLandingOneFrameApart() {
        var s = Script()
        s.hold(0.3, left)
        s.frame([left, touch(2, 0.2, 0.5)])
        s.hold(0.1, left, touch(2, 0.2, 0.5), touch(3, 0.1, 0.5))
        s.hold(0.1, left)
        #expect(s.recognized == [.twoFingerTipTapLeft])
    }

    @Test func twoTappersThatNeverOverlapRemainIndependentTipTaps() {
        var s = Script()
        s.hold(0.18, left)
        s.frame([left, touch(2, 0.7, 0.5)])
        s.frame([left, touch(3, 0.8, 0.5)]) // finger 2 has already lifted
        #expect(s.recognized == [.tipTapRight])
        s.frame([left])
        s.liftAll()
        #expect(s.events == [.recognized(.tipTapRight), .recognized(.tipTapRight)])
    }

    @Test func tappersOnBothSidesAreRejected() {
        var s = Script()
        s.hold(0.3, left)
        s.hold(0.1, left, touch(2, 0.2, 0.5), touch(3, 0.7, 0.5))
        s.hold(0.1, left)
        #expect(s.recognized.isEmpty)
        #expect(s.rejected.count == 1)
    }
}

struct HoldTests {
    let three = [touch(1, 0.3, 0.5), touch(2, 0.5, 0.55), touch(3, 0.7, 0.5)]

    @Test func stillThreeFingersFireWhileHeld() {
        var s = Script()
        s.hold(0.6, three[0], three[1], three[2])
        #expect(s.recognized == [.threeFingerHold])
        s.hold(0.5, three[0], three[1], three[2])
        s.liftAll()
        #expect(s.events == [.recognized(.threeFingerHold)])
    }

    @Test func shortHoldIsATap() {
        var s = Script()
        s.hold(0.2, three[0], three[1], three[2])
        s.liftAll()
        #expect(s.recognized == [.threeFingerTap])
    }

    @Test func fourAndFiveFingersHold() {
        var four = Script()
        four.hold(0.6, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3])
        #expect(four.recognized == [.fourFingerHold])
        var five = Script()
        five.hold(0.6, fiveFingers[0], fiveFingers[1], fiveFingers[2], fiveFingers[3], fiveFingers[4])
        #expect(five.recognized == [.fiveFingerHold])
    }

    @Test func holdFiresForTheFingersDownAtTheTime() {
        // the fourth finger lands in time: the timer restarts and it's a 4-finger hold.
        var s = Script()
        s.hold(0.3, fourFingers[0], fourFingers[1], fourFingers[2])
        s.hold(0.6, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3])
        s.liftAll()
        #expect(s.events == [.recognized(.fourFingerHold)])
    }

    @Test func oneHoldPerSession() {
        // lifting a finger after a 4-finger hold doesn't fire a 3-finger hold too.
        var s = Script()
        s.hold(0.6, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3])
        s.hold(0.8, fourFingers[0], fourFingers[1], fourFingers[2])
        s.liftAll()
        #expect(s.events == [.recognized(.fourFingerHold)])
    }

    @Test func sixFingersDoNotHold() {
        var s = Script()
        s.hold(0.8, fiveFingers[0], fiveFingers[1], fiveFingers[2], fiveFingers[3], fiveFingers[4], touch(6, 0.9, 0.1))
        s.liftAll()
        #expect(s.recognized.isEmpty)
    }

    @Test func movingFingersDoNotHold() {
        var s = Script()
        var current = three
        for _ in 0..<40 {
            for i in current.indices { current[i].x += 0.0015 }
            s.frame(current)
        }
        s.liftAll()
        #expect(!s.recognized.contains(.threeFingerHold))
    }

    @Test func holdTracksPeakMovementUntilThoseFingersLift() {
        var s = Script()
        s.frame(three)
        s.frame([touch(1, three[0].x + 0.06, three[0].y), three[1], three[2]])
        s.hold(0.65, three[0], three[1], three[2])
        #expect(s.recognized.isEmpty)
        s.liftAll()
        s.hold(0.6, three[0], three[1], three[2])
        #expect(s.recognized == [.threeFingerHold])
    }
}

struct ClickTests {
    let three = [touch(1, 0.3, 0.5), touch(2, 0.5, 0.55), touch(3, 0.7, 0.5)]

    @Test func threeFingerClickReplacesTap() {
        var s = Script()
        s.hold(0.1, three[0], three[1], three[2])
        #expect(s.recognizer.click(deviceID: s.device) == [.recognized(.threeFingerClick)])
        s.hold(0.1, three[0], three[1], three[2])
        s.liftAll()
        #expect(s.events.isEmpty)  // same session doesn't count as a 3-finger tap
    }

    @Test func fourFingerClick() {
        var s = Script()
        s.hold(0.1, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3])
        #expect(s.recognizer.click(deviceID: s.device) == [.recognized(.fourFingerClick)])
    }

    @Test func fiveFingerClick() {
        var s = Script()
        s.hold(0.1, fiveFingers[0], fiveFingers[1], fiveFingers[2], fiveFingers[3], fiveFingers[4])
        #expect(s.recognizer.click(deviceID: s.device) == [.recognized(.fiveFingerClick)])
    }

    @Test func otherFingerCountsAreNormalClicks() {
        var s = Script()
        #expect(s.recognizer.click(deviceID: s.device).isEmpty)
        s.hold(0.1, three[0], three[1])
        #expect(s.recognizer.click(deviceID: s.device).isEmpty)
        s.hold(0.1, fiveFingers[0], fiveFingers[1], fiveFingers[2], fiveFingers[3], fiveFingers[4], touch(6, 0.9, 0.1))
        #expect(s.recognizer.click(deviceID: s.device).isEmpty)
    }

    @Test func clickPreventsLaterHold() {
        var s = Script()
        s.hold(0.1, three[0], three[1], three[2])
        _ = s.recognizer.click(deviceID: s.device)
        s.hold(0.8, three[0], three[1], three[2])
        s.liftAll()
        #expect(s.events.isEmpty)
    }

    @Test func clickOnlyConsumesTheIdentifiedTrackpadsContacts() {
        var s = Script()
        s.device = 2
        s.hold(0.1, touch(1, 0.5, 0.5))
        s.device = 1
        s.hold(0.1, three[0], three[1], three[2])
        #expect(s.recognizer.click(deviceID: 2).isEmpty)
        #expect(s.recognizer.click(deviceID: 3).isEmpty)
        s.liftAll()
        #expect(s.recognized == [.threeFingerTap])
    }

    @Test func physicalClickDoesNotChooseTheTrackpadWithMoreFingers() {
        var s = Script()
        s.frame(three)
        s.device = 2
        s.frame(fiveFingers)
        #expect(s.recognizer.click(deviceID: 1) == [.recognized(.threeFingerClick)])
        s.liftAll()
        s.device = 1
        s.liftAll()
        #expect(s.recognized == [.fiveFingerTap])
    }

    @Test func clickCancelsTipTapCandidate() {
        var s = Script()
        s.hold(0.3, three[0], three[1])
        s.frame([three[0], three[1], three[2]])  // two resting + one tapping: tiptap candidate
        _ = s.recognizer.click(deviceID: s.device)
        s.frame([three[0], three[1]])
        s.liftAll()
        #expect(s.events.isEmpty)
    }
}

struct DoubleTapTests {
    let three = [touch(1, 0.3, 0.5), touch(2, 0.5, 0.55), touch(3, 0.7, 0.5)]

    fileprivate func script() -> Script {
        var s = Script()
        s.recognizer.awaitedDoubleTaps = [.threeFingerDoubleTap]
        return s
    }

    @Test func twoQuickTapsAreADoubleTap() {
        var s = script()
        s.hold(0.1, three[0], three[1], three[2])
        s.liftAll()
        #expect(s.events.isEmpty)  // waiting for the second tap
        s.time += 0.1
        s.hold(0.1, three[0], three[1], three[2])
        s.liftAll()
        #expect(s.events == [.recognized(.threeFingerDoubleTap)])
    }

    @Test func singleTapIsReleasedAfterWindow() {
        var s = script()
        s.hold(0.1, three[0], three[1], three[2])
        s.liftAll()
        #expect(!s.recognizer.pendingDeadlines().isEmpty)
        s.flush(after: 0.1)
        #expect(s.events.isEmpty)
        s.flush(after: 0.3)
        #expect(s.events == [.recognized(.threeFingerTap)])
        #expect(s.recognizer.pendingDeadlines().isEmpty)
    }

    @Test func slowSecondTapGivesTwoSingles() {
        var s = script()
        s.hold(0.1, three[0], three[1], three[2])
        s.liftAll()
        s.time += 0.5
        s.hold(0.1, three[0], three[1], three[2])
        #expect(s.recognized == [.threeFingerTap])  // the first one is released as the second starts
        s.liftAll()
        s.flush(after: 0.3)
        #expect(s.recognized == [.threeFingerTap, .threeFingerTap])
    }

    @Test func flushWaitsForSecondTapInProgress() {
        var s = script()
        s.hold(0.1, three[0], three[1], three[2])
        s.liftAll()
        s.time += 0.1
        s.hold(0.1, three[0], three[1], three[2])
        s.flush(after: 0.3)  // second tap still in progress
        #expect(s.events.isEmpty)
        s.liftAll()
        #expect(s.events == [.recognized(.threeFingerDoubleTap)])
    }

    @Test func otherGestureReleasesPendingTap() {
        var s = script()
        s.hold(0.1, three[0], three[1], three[2])
        s.liftAll()
        s.time += 0.1
        s.hold(0.1, fourFingers[0], fourFingers[1], fourFingers[2], fourFingers[3])
        s.liftAll()
        #expect(s.recognized == [.threeFingerTap, .fourFingerTap])
    }

    @Test func fiveFingerDoubleTap() {
        let five = fourFingers + [touch(5, 0.5, 0.1)]
        var s = Script()
        s.recognizer.awaitedDoubleTaps = [.fiveFingerDoubleTap]
        s.hold(0.1, five[0], five[1], five[2], five[3], five[4])
        s.liftAll()
        s.time += 0.1
        s.hold(0.1, five[0], five[1], five[2], five[3], five[4])
        s.liftAll()
        #expect(s.events == [.recognized(.fiveFingerDoubleTap)])
    }

    @Test func movingSecondTouchReleasesPendingTapAtOnce() {
        var s = script()
        s.hold(0.1, three[0], three[1], three[2])
        s.liftAll()
        s.time += 0.1
        s.frame([touch(9, 0.5, 0.5)])
        #expect(s.recognizer.pendingDeadlines().isEmpty)  // no timer while a session is in progress
        s.frame([touch(9, 0.6, 0.5)])  // moving the cursor
        #expect(s.recognized == [.threeFingerTap])  // before the finger lifts
    }

    @Test func pendingTapComesBeforeSwipeOfNextTouch() {
        var s = script()
        s.hold(0.1, three[0], three[1], three[2])
        s.liftAll()
        s.time += 0.1
        s.frame(three)
        s.frame(three.map { var t = $0; t.x -= 0.2; return t })
        #expect(s.recognized == [.threeFingerTap, .threeFingerSwipeLeft])
    }

    @Test func clickReleasesPendingTapFirst() {
        var s = script()
        s.hold(0.1, three[0], three[1], three[2])
        s.liftAll()
        s.time += 0.1
        s.frame(three)
        #expect(s.recognizer.click(deviceID: s.device) == [.recognized(.threeFingerTap), .recognized(.threeFingerClick)])
    }

    @Test func notAwaitedMeansNoDelay() {
        var s = Script()
        s.hold(0.1, three[0], three[1], three[2])
        s.liftAll()
        #expect(s.recognized == [.threeFingerTap])
    }
}
