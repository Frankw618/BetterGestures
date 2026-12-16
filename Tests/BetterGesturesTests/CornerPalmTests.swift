import Dispatch
import GestureCore
import Testing
import os
@testable import BetterGestures

struct CornerPalmTests {
    private typealias Gesture = GestureCore.Gesture
    let palm = TouchPoint(id: 7, phase: .touching, x: 0.98, y: 0.05)
    let left = TouchPoint(id: 3, phase: .touching, x: 0.35, y: 0.72)
    let right = TouchPoint(id: 4, phase: .touching, x: 0.48, y: 0.74)
    let tap = TouchPoint(id: 5, phase: .touching, x: 0.23, y: 0.64)

    private func frame(_ time: Double, _ points: [TouchPoint], builtIn: Bool = true, mirrored: Bool = false) -> TouchFrame {
        let touches = mirrored ? points.map { var point = $0; point.x = 1 - point.x; return point } : points
        return TouchFrame(timestamp: time, deviceID: 1, builtIn: builtIn, touches: touches)
    }

    @Test(arguments: [true, false])
    func motionSharesOnlyTheConfirmedPalmProjection(builtIn: Bool) {
        let pipeline = TouchPipeline()
        let motion = PointerMotion()
        motion.configure(enabled: true)
        var samples: [PointerMotion.Activity?] = []
        var moving = left
        moving.x -= 0.002
        for input in [frame(0, [palm], builtIn: builtIn), frame(0.2, [palm, left], builtIn: builtIn),
                      frame(0.21, [palm, moving], builtIn: builtIn)] {
            _ = pipeline.prepare(input) { filtered in
                // The observer runs outside the touch lock, before any queued capture.
                #expect(pipeline.latestFrames()[1] == filtered)
                samples.append(motion.activity(in: filtered))
            }
        }
        #expect(samples == [nil, nil, builtIn ? .pointer : .gesture])
        #expect(pipeline.latestFrames()[1]?.touches.count == 2)
        pipeline.beginDeviceDrain()
        _ = pipeline.prepare(frame(0.25, [moving])) { _ in Issue.record("Late motion during drain") }
    }

    @Test func nonLeadingMotionOnlyPostponesAndALiftCannotAuthorizeTransfer() {
        let motion = PointerMotion()
        motion.configure(enabled: true)
        #expect(motion.activity(in: frame(0, [left, right])) == nil)
        var moving = right
        moving.x += 0.0002
        #expect(motion.activity(in: frame(0.01, [left, moving])) == nil)
        moving.x += 0.0002
        #expect(motion.activity(in: frame(0.02, [left, moving])) == .gesture)
        #expect(motion.activity(in: frame(0.03, [moving, left])) == nil)
        #expect(motion.activity(in: frame(0.04, [right])) == .gesture)
        #expect(motion.activity(in: frame(0.05, [moving])) == .pointer)
        #expect(motion.activity(in: frame(0.06, [right, right])) == nil)
        #expect(motion.activity(in: frame(0.07, [moving])) == nil)
    }

    @Test(arguments: [false, true])
    func firstTapWorksWithRestingPalmAndLiveRetainsTheRawContact(mirrored: Bool) {
        let reported = OSAllocatedUnfairLock(initialState: [Gesture]())
        let finished = DispatchSemaphore(value: 0)
        let pipeline = TouchPipeline()
        pipeline.apply(.init(enabled: true, previewing: true, bindings: GestureConfig.default.resolve().bindings))
        pipeline.setEventHandler { event in
            reported.withLock { $0.append(event.gesture) }
            finished.signal()
        }
        func send(_ time: Double, _ points: [TouchPoint]) {
            pipeline.handle(frame(time, points, mirrored: mirrored))
        }
        send(0, [palm])
        send(0.2, [palm, left])
        send(0.25, [palm])
        #expect(pipeline.latestEventID() == 0)
        #expect((pipeline.latestFrames()[1]?.pressedTouches.count ?? 0) == 0)
        send(0.3, [palm, left, right])
        send(0.5, [palm, left, right, tap])
        let live = pipeline.latestFrames()[1]
        #expect(live?.ignoredPalmID == palm.id)
        #expect(live?.touches.count == 4)
        #expect(live?.pressedTouches.map(\.id) == [left.id, right.id, tap.id])
        send(0.56, [palm, left, right])
        send(0.6, [palm])
        #expect(pipeline.latestEventID() == 1)
        #expect(finished.wait(timeout: .now() + 2) == .success)
        #expect(reported.withLock { $0 } == [mirrored ? .twoAnchorTipTapRight : .twoAnchorTipTapLeft])
        send(0.7, [])
        send(1, [palm, left])
        #expect((pipeline.latestFrames()[1]?.pressedTouches.count ?? 0) == 2)
        #expect(pipeline.latestFrames()[1]?.ignoredPalmID == nil)
    }

    @Test func liveShowsTheTipTapPalmAndPhysicalClicksKeepTheirOriginalCount() throws {
        let pipeline = TouchPipeline(hardwareButtonDown: { _ in true })
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [.twoAnchorTipTapLeft: .commandClick, .fourFingerClick: .commandClick]))
        pipeline.handle(frame(0, [left, right]))
        pipeline.handle(frame(0.24, [left, right, tap, palm]))
        let displayed = try #require(pipeline.liveSnapshot().frames[1])
        #expect(displayed.ignoredPalmID == palm.id)
        #expect(displayed.pressedTouches.map(\.id) == [left.id, right.id, tap.id])
        #expect(pipeline.latestFrames()[1]?.pressedTouches.count == 4)

        let press = TrackpadPress(device: 1, button: .left, id: 1, generation: pipeline.clickDeviceGeneration)
        let events = OSAllocatedUnfairLock(initialState: [Gesture]())
        let reported = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            events.withLock { $0.append(event.gesture) }
            reported.signal()
        }
        #expect(pipeline.handlePress(press, .down))
        #expect(reported.wait(timeout: .now() + 2) == .success)
        #expect(events.withLock { $0 } == [.fourFingerClick])
        #expect(pipeline.liveSnapshot().frames[1]?.ignoredPalmID == nil)
        #expect(pipeline.liveSnapshot().heldButtons == [1: [.left]])
        _ = pipeline.handlePress(press, .up)
    }

    @Test func twoFingersBesideAKnownPalmCannotOwnAThreeFingerDrag() {
        let clock = OSAllocatedUnfairLock(initialState: 1.0)
        let releases = OSAllocatedUnfairLock(initialState: [TrackpadPress]())
        let pipeline = TouchPipeline(hardwareButtonDown: { _ in true }, uptime: { clock.withLock { $0 } })
        pipeline.apply(.init(enabled: true, optimizeThreeFingerDrag: true))
        pipeline.setDragReleaseHandler { p in releases.withLock { $0.append(p) } }
        func send(_ t: Double, _ points: [TouchPoint]) {
            clock.withLock { $0 = t }
            pipeline.handle(frame(t, points))
        }
        send(1, [palm])
        send(1.20, [palm, left])
        send(1.208, [palm, left, right])
        send(1.216, [palm, left, right])
        #expect(pipeline.latestFrames()[1]?.ignoredPalmID == palm.id)
        let press = TrackpadPress(device: 1, button: .left, id: 1, generation: 0, downUptime: 1.216)
        #expect(!pipeline.handlePress(press, .down))
        #expect(!pipeline.handlePress(press, .drag))
        send(1.224, [palm, left])
        #expect(releases.withLock { $0.isEmpty })
    }

    @Test func nearbyAnchorRetainsItsOriginalHoldAndLateCornerTapperCounts() {
        var filter = CornerPalmFilter()
        var recognizer = GestureRecognizer()
        let neighbor = TouchPoint(id: 2, phase: .touching, x: 0.85, y: 0.10)
        let innerTap = TouchPoint(id: 1, phase: .touching, x: 0.74, y: 0.18)
        let samples = [frame(0, [palm]), frame(0.20, [palm, neighbor]), frame(0.24, [palm]),
                       frame(0.30, [palm, neighbor]), frame(0.47, [palm, neighbor, innerTap]),
                       frame(0.51, [palm, neighbor]), frame(0.55, []), frame(1, [left, right]),
                       frame(1.2, [left, right, palm]), frame(1.25, [left, right])]
        let events = samples.flatMap { raw -> [RecognitionEvent] in
            let result = filter.process(raw)
            #expect(result.frame == raw)
            return recognizer.process(result.frame)
        }
        let recognized: [Gesture] = events.compactMap { if case .recognized(let gesture) = $0 { gesture } else { nil } }
        #expect(recognized == [.tipTapLeft, .twoAnchorTipTapLeft, .twoAnchorTipTapRight])
    }

    @Test(arguments: [3, 4, 5])
    func legitimateSimultaneousMultifingerTapIncludingCornerKeepsOriginalCount(count: Int) {
        var filter = CornerPalmFilter()
        var recognizer = GestureRecognizer()
        let fingers = [palm, left, right, tap, TouchPoint(id: 6, phase: .touching, x: 0.57, y: 0.74)]
        let raw = frame(0, Array(fingers.prefix(count)))
        #expect(filter.process(raw).frame == raw)
        _ = recognizer.process(raw)
        let lifted = filter.process(frame(0.1, [])).frame
        #expect(recognizer.process(lifted) == [.recognized([Gesture.threeFingerTap, .fourFingerTap, .fiveFingerTap][count - 3])])
    }

    @Test(arguments: [3, 4, 5])
    func firstMultifingerTapStartsWhenTheRealFingersLand(count: Int) {
        let pipeline = TouchPipeline()
        let taps: [Gesture] = [.threeFingerTap, .fourFingerTap, .fiveFingerTap]
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [taps[count - 3]: .commandClick]))
        let reported = OSAllocatedUnfairLock(initialState: [Gesture]())
        let finished = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            if event.recognized { reported.withLock { $0.append(event.gesture) } }
            finished.signal()
        }
        let realFingers = (0..<count).map {
            TouchPoint(id: $0, phase: .touching, x: 0.20 + 0.08 * Double($0), y: 0.70)
        }
        pipeline.handle(frame(0, [palm]))
        pipeline.handle(frame(1, realFingers + [palm]))
        pipeline.handle(frame(1.05, [palm]))
        #expect(pipeline.latestEventID() == 1)
        #expect(finished.wait(timeout: .now() + 2) == .success)
        #expect(reported.withLock { $0 } == [[Gesture.threeFingerTap, .fourFingerTap, .fiveFingerTap][count - 3]])
        #expect((pipeline.latestFrames()[1]?.pressedTouches.count ?? 0) == 0)
    }

    @Test func clickCountsOnlyEffectiveFingersAndExternalTrackpadIsUnfiltered() {
        for builtIn in [false, true] {
            let pipeline = TouchPipeline()
            pipeline.apply(.init(enabled: true, previewing: true, bindings: [.threeFingerClick: .commandClick]))
            pipeline.handle(frame(0, [palm], builtIn: builtIn))
            pipeline.handle(frame(0.2, [palm, left, right], builtIn: builtIn))
            let press = TrackpadPress(device: 1, button: .left, id: 1, generation: pipeline.clickDeviceGeneration)
            #expect((pipeline.latestFrames()[1]?.pressedTouches.count ?? 0) == (builtIn ? 2 : 3))
            #expect(pipeline.handlePress(press, .down) == !builtIn)
            _ = pipeline.handlePress(press, .up)
        }
    }

    @Test func realThreeFingerClickWithPalmUsesThreeFingerBinding() throws {
        let action = try GestureAction(parsing: "cmd+t")
        let pipeline = TouchPipeline { _, _, _ in { .sent } }
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerClick: action]))
        pipeline.handle(frame(0, [palm]))
        pipeline.handle(frame(0.2, [palm, left, right, tap]))
        #expect((pipeline.latestFrames()[1]?.pressedTouches.count ?? 0) == 3)
        let press = TrackpadPress(device: 1, button: .left, id: 3, generation: pipeline.clickDeviceGeneration)
        #expect(pipeline.handlePress(press, .down))
        _ = pipeline.handlePress(press, .up)
        pipeline.handle(frame(0.25, [palm]))
        #expect(pipeline.latestEventID() == 1)
    }

    @Test func threeFingerHoldIgnoresTheStationaryPalm() {
        var filter = CornerPalmFilter()
        var recognizer = GestureRecognizer()
        let fingers = [left, right, tap]
        _ = recognizer.process(filter.process(frame(0, [palm])).frame)
        let start = filter.process(frame(0.2, fingers + [palm]))
        #expect(start.transition == .confirmedSolitaryPalm(palm.id))
        recognizer.discardSolitaryPalm(palm.id, on: 1)
        _ = recognizer.process(start.frame)
        let decision = recognizer.process(filter.process(frame(0.8, fingers + [palm])).frame)
        #expect(decision == [.recognized(.threeFingerHold)])
        #expect(recognizer.process(filter.process(frame(0.9, [palm])).frame).isEmpty)
    }

    @Test func solePalmAcrossModeChangeDoesNotCarryOldFingersOrReleaseAHeldButton() {
        let pipeline = TouchPipeline(hardwareButtonDown: { _ in true })
        pipeline.apply(.init(enabled: true, bindings: GestureConfig.default.resolve().bindings))
        pipeline.handle(frame(0, [palm]))
        pipeline.apply(.init(enabled: true, previewing: true, bindings: GestureConfig.default.resolve().bindings))
        pipeline.handle(frame(0.2, [palm, left, right]))
        pipeline.handle(frame(0.40, [palm, left, right, tap]))
        pipeline.handle(frame(0.45, [palm, left, right]))
        #expect(pipeline.latestEventID() == 1)
        pipeline.handle(frame(0.5, [palm]))
        let press = TrackpadPress(device: 1, button: .left, id: 4, generation: pipeline.clickDeviceGeneration)
        #expect(!pipeline.handlePress(press, .down))
        pipeline.handle(frame(0.6, [palm]))
        pipeline.handle(frame(0.7, [palm, left, right]))
        pipeline.handle(frame(0.9, [palm, left, right, tap]))
        pipeline.handle(frame(0.94, [palm, left, right]))
        #expect(pipeline.latestEventID() == 1)
        _ = pipeline.handlePress(press, .up)
        pipeline.handle(frame(1, [palm, left, right, tap]))
        pipeline.handle(frame(1.04, [palm, left, right]))
        #expect(pipeline.latestEventID() == 2)
    }

    @Test func confirmingAPalmBetweenTwoSingleTapsDeliversEachTapOnLift() {
        let pipeline = TouchPipeline()
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [.threeFingerTap: .commandClick]))
        let reported = OSAllocatedUnfairLock(initialState: [Gesture]())
        let finished = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            reported.withLock { $0.append(event.gesture) }
            finished.signal()
        }
        let fingers = [left, right, tap]
        pipeline.handle(frame(0, fingers))
        pipeline.handle(frame(0.04, []))
        pipeline.handle(frame(0.06, [palm]))
        pipeline.handle(frame(0.18, fingers + [palm]))
        pipeline.handle(frame(0.22, [palm]))
        #expect(finished.wait(timeout: .now() + 2) == .success)
        #expect(finished.wait(timeout: .now() + 2) == .success)
        #expect(reported.withLock { $0 } == [.threeFingerTap, .threeFingerTap])
    }

    @Test func adjacentCornerIDReplacementCannotTapButAFreshEdgeTouchCan() {
        let pipeline = TouchPipeline()
        pipeline.apply(.init(enabled: true, previewing: true, bindings: GestureConfig.default.resolve().bindings))
        var replacement = palm
        replacement.id = 9
        replacement.x -= 0.004
        pipeline.handle(frame(0, [palm]))
        pipeline.handle(frame(0.2, [palm, left, right]))
        pipeline.handle(frame(0.4, [palm, left, right]))
        pipeline.handle(frame(0.408, [replacement, left, right]))
        #expect(pipeline.latestFrames()[1]?.ignoredPalmID == replacement.id)
        pipeline.handle(frame(0.416, [left, right]))
        #expect(pipeline.latestEventID() == 0)
        pipeline.handle(frame(0.5, [replacement, left, right]))
        #expect(pipeline.latestFrames()[1]?.ignoredPalmID == nil)
        pipeline.handle(frame(0.54, [left, right]))
        #expect(pipeline.latestEventID() == 1)
    }

    @Test func ambiguousExistingOrNonconsecutiveCornerContactsAreNotInherited() {
        var neighbor = palm
        neighbor.id = 8
        neighbor.x -= 0.003
        var other = palm
        other.id = 9
        other.y += 0.004
        for (before, after, id, time) in [
            ([palm, left], [left, neighbor, other], 52, 0.208),
            ([palm, left, neighbor], [left, neighbor], 52, 0.208),
            ([palm, left], [left, neighbor], 54, 0.208),
            ([palm, left], [left, neighbor], 52, 0.260)
        ] {
            var filter = CornerPalmFilter()
            _ = filter.process(frame(0, [palm]))
            _ = filter.process(frame(0.18, [palm, left]))
            var previous = frame(0.2, before)
            previous.frameID = 51
            #expect(filter.process(previous).frame.ignoredPalmID == palm.id)
            var next = frame(time, after)
            next.frameID = id
            let effective = filter.process(next).frame
            #expect(effective.ignoredPalmID == nil)
            #expect(effective.pressedIDs == next.pressedIDs)
            #expect(effective.hasUncertainPalm == (id != previous.frameID + 1))
        }
    }

    @Test(arguments: [false, true])
    func disjointPreviousGestureFinishesOnceWhenNewSolitaryCornerLands(physicalClick: Bool) {
        let pipeline = TouchPipeline()
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [.threeFingerTap: .commandClick, .threeFingerClick: .commandClick, .twoAnchorTipTapLeft: .commandClick]))
        let observed = OSAllocatedUnfairLock(initialState: [Gesture]())
        let finished = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            if event.recognized { observed.withLock { $0.append(event.gesture) } }
            finished.signal()
        }
        pipeline.handle(frame(0, [left, right, tap]))
        if physicalClick {
            let press = TrackpadPress(device: 1, button: .left, id: 5, generation: pipeline.clickDeviceGeneration)
            _ = pipeline.handlePress(press, .down)
            _ = pipeline.handlePress(press, .up)
        }
        pipeline.handle(frame(0.05, [palm]))
        #expect(pipeline.latestEventID() == 1)
        pipeline.handle(frame(0.2, [palm, left, right]))
        #expect(pipeline.latestFrames()[1]?.ignoredPalmID == palm.id)
        pipeline.handle(frame(0.4, [palm, left, right, tap]))
        pipeline.handle(frame(0.45, [palm, left, right]))
        #expect(pipeline.latestEventID() == 2)
        for _ in 0..<2 { #expect(finished.wait(timeout: .now() + 2) == .success) }
        #expect(observed.withLock { $0 } == [physicalClick ? .threeFingerClick : .threeFingerTap, .twoAnchorTipTapLeft])
    }

    @Test(arguments: [false, true])
    func bottomAndSidePalmsSupportTheFirstThreeFingerTap(mirror: Bool) {
        // The first point is the bottom contact in the reported Live screenshot.
        for (x, y) in [(0.911, 0.001), (0.52, 0.025), (0.98, 0.50)] {
            let edge = TouchPoint(id: 10, phase: .touching, x: x, y: y)
            let pipeline = TouchPipeline()
            pipeline.apply(.init(enabled: true, previewing: true, bindings: [.threeFingerTap: .commandClick]))
            pipeline.handle(frame(0, [edge], mirrored: mirror))
            pipeline.handle(frame(0.18, [left, right, tap, edge], mirrored: mirror))
            #expect(pipeline.liveSnapshot().frames[1]?.ignoredPalmID == edge.id)
            #expect(pipeline.latestFrames()[1]?.pressedTouches.map(\.id) == [left.id, right.id, tap.id])
            pipeline.handle(frame(0.22, [edge], mirrored: mirror))
            #expect(pipeline.latestEventID() == 1)
        }
    }

    @Test(arguments: [false, true])
    func staggeredFingertipsAfterAPrerestingEdgeKeepTheFirstRealTapUnlessPhysicallyPressed(physicalClick: Bool) {
        let edge = TouchPoint(id: 10, phase: .touching, x: 0.911, y: 0.001)
        let pipeline = TouchPipeline(hardwareButtonDown: { _ in true })
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [.threeFingerTap: .commandClick]))
        pipeline.handle(frame(0, [edge]))
        pipeline.handle(frame(1, [edge, left]))
        #expect(pipeline.latestFrames()[1]?.ignoredPalmID == nil)
        if physicalClick {
            let press = TrackpadPress(device: 1, button: .left, id: 5, generation: pipeline.clickDeviceGeneration)
            #expect(!pipeline.handlePress(press, .down))
            _ = pipeline.handlePress(press, .up)
        }
        pipeline.handle(frame(1.01, [edge, left, right]))
        #expect(pipeline.latestFrames()[1]?.ignoredPalmID == edge.id)
        pipeline.handle(frame(1.02, [edge, left, right, tap]))
        pipeline.handle(frame(1.06, [edge]))
        #expect(pipeline.latestEventID() == (physicalClick ? 0 : 1))
    }

    @Test(arguments: [false, true])
    func staggeredTapRetainsTheFirstFingertipsDurationAndMaximumTravel(checkMovement: Bool) {
        let edge = TouchPoint(id: 10, phase: .touching, x: 0.911, y: 0.001)
        let pipeline = TouchPipeline()
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [.threeFingerTap: .commandClick]))
        let rejected = OSAllocatedUnfairLock(initialState: false)
        let reported = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            rejected.withLock { $0 = !event.recognized && event.gesture == .threeFingerTap }
            reported.signal()
        }
        pipeline.handle(frame(0, [edge]))
        pipeline.handle(frame(1, [edge, left]))
        var earlier = left
        if checkMovement { earlier.x += 0.05 }
        pipeline.handle(frame(1.02, [edge, earlier]))
        let groupTime = checkMovement ? 1.04 : 1.4
        pipeline.handle(frame(groupTime, [edge, left, right, tap]))
        #expect(pipeline.latestFrames()[1]?.ignoredPalmID == edge.id)
        pipeline.handle(frame(groupTime + 0.04, [edge]))
        #expect(reported.wait(timeout: .now() + 2) == .success)
        #expect(rejected.withLock { $0 })
    }

    @Test func aReplacedOrMovingFirstFingerCannotAuthorizeRebasingAMixedTap() {
        let edge = TouchPoint(id: 10, phase: .touching, x: 0.911, y: 0.001)
        let nearEdge = TouchPoint(id: left.id, phase: .touching, x: 0.87, y: 0.14)
        for next in [[right], [nearEdge]] {
            var filter = CornerPalmFilter()
            _ = filter.process(frame(0, [edge]))
            _ = filter.process(frame(1, [edge, left]))
            _ = filter.process(frame(1.01, [edge] + next))
            let frameWithGroup = filter.process(frame(1.02, [edge, left, right, tap]))
            #expect(frameWithGroup.transition != .confirmedPreexistingPalm(palm: edge.id, firstFinger: left.id))
            #expect(frameWithGroup.transition != .confirmedPreexistingPalm(palm: edge.id, firstFinger: right.id))
        }
    }

    @Test(arguments: [false, true])
    func groupEvidenceIsContinuousAcrossTheLegacyCornerBoundary(mirror: Bool) {
        for (x, y, group) in [
            (0.91, 0.01, [(0.83, 0.55), (0.88, 0.61)]),
            (0.93, 0.01, [(0.83, 0.55), (0.88, 0.61)]),
            (0.98, 0.11, [(0.55, 0.23), (0.61, 0.27)]),
            (0.98, 0.13, [(0.55, 0.23), (0.61, 0.27)])
        ] {
            var filter = CornerPalmFilter()
            let edge = TouchPoint(id: 10, phase: .touching, x: x, y: y)
            let tips = group.enumerated().map { index, xy in
                TouchPoint(id: index, phase: .touching, x: xy.0, y: xy.1)
            }
            _ = filter.process(frame(0, [edge], mirrored: mirror))
            let one = filter.process(frame(0.15, [edge, tips[0]], mirrored: mirror))
            #expect(one.frame.ignoredPalmID == nil)
            let both = filter.process(frame(0.18, [edge] + tips, mirrored: mirror))
            #expect(both.frame.ignoredPalmID == edge.id)
        }
    }

    @Test func lateStationaryEdgeCorrectsClickCountWithoutCreatingACommandClickOnLift() {
        let edge = TouchPoint(id: 10, phase: .touching, x: 0.911, y: 0.001)
        let fingers = [left, right, tap]
        for pressDuringOverlap in [false, true] {
            let pipeline = TouchPipeline(hardwareButtonDown: { _ in true })
            pipeline.apply(.init(enabled: true, previewing: true, bindings: [
                .threeFingerClick: .commandClick, .threeFingerTap: .commandClick
            ]))
            pipeline.handle(frame(0, fingers))
            pipeline.handle(frame(0.15, fingers + [edge]))
            pipeline.handle(frame(0.20, fingers + [edge]))
            #expect(pipeline.latestFrames()[1]?.pressedTouches.count == 4)
            pipeline.handle(frame(0.26, fingers + [edge]))
            #expect(pipeline.latestFrames()[1]?.pressedTouches.count == 3)
            if pressDuringOverlap {
                let press = TrackpadPress(device: 1, button: .left, id: 6, generation: pipeline.clickDeviceGeneration)
                #expect(pipeline.handlePress(press, .down))
                _ = pipeline.handlePress(press, .up)
            }
            pipeline.handle(frame(0.28, []))
            #expect(pipeline.latestEventID() == (pressDuringOverlap ? 1 : 0))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func anEdgeLiftingAfterAConfirmedOrAmbiguousTapCannotIssueAnOppositeTipTap(mirror: Bool, confirmed: Bool) throws {
        let edge = TouchPoint(id: 10, phase: .touching, x: 0.911, y: 0.001)
        let actions = try [
            Gesture.twoAnchorTipTapLeft: GestureAction(parsing: "focus+cmd+w"),
            .twoAnchorTipTapRight: GestureAction(parsing: "focus+cmd+t"),
            .threeFingerTap: .commandClick
        ]
        let pipeline = TouchPipeline()
        pipeline.apply(.init(enabled: true, previewing: true, bindings: actions))
        let events = OSAllocatedUnfairLock(initialState: [Gesture]())
        let reported = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            if event.recognized { events.withLock { $0.append(event.gesture) } }
            reported.signal()
        }
        // All three landing together give no evidence that the outside one is a palm.
        // A solitary edge that rested before the fingertips provides independent evidence.
        if confirmed { pipeline.handle(frame(0, [edge], mirrored: mirror)) }
        pipeline.handle(frame(0.20, [edge, left, right], mirrored: mirror))
        pipeline.handle(frame(0.39, [edge, left, right, tap], mirrored: mirror))
        #expect(pipeline.latestFrames()[1]?.ignoredPalmID == (confirmed ? edge.id : nil))
        pipeline.handle(frame(0.43, [edge, left, right], mirrored: mirror))
        #expect(reported.wait(timeout: .now() + 2) == .success)
        var driftedEdge = edge
        driftedEdge.x = 0.60
        driftedEdge.y = 0.20
        pipeline.handle(frame(0.44, [driftedEdge, left, right], mirrored: mirror))
        #expect(pipeline.latestFrames()[1]?.ignoredPalmID == (confirmed ? edge.id : nil))
        pipeline.handle(frame(0.45, [left, right], mirrored: mirror))
        pipeline.handle(frame(0.47, []))
        #expect(pipeline.latestEventID() == 1)
        #expect(events.withLock { $0 } == (confirmed ? [mirror ? .twoAnchorTipTapRight : .twoAnchorTipTapLeft] : []))
    }

    @Test func shortDeliberateSideTapAndOrdinaryFourFingerChordRemainAvailable() {
        let edge = TouchPoint(id: 10, phase: .touching, x: 0.98, y: 0.55)
        var filter = CornerPalmFilter()
        var recognizer = GestureRecognizer()
        func send(_ time: Double, _ touches: [TouchPoint]) -> [RecognitionEvent] {
            let result = filter.process(frame(time, touches))
            #expect(result.frame.ignoredPalmID == nil)
            return recognizer.process(result.frame)
        }
        #expect(send(0, [left, right]).isEmpty)
        #expect(send(0.20, [left, right, edge]).isEmpty)
        #expect(send(0.25, [left, right]) == [.recognized(.twoAnchorTipTapRight)])
        #expect(send(0.28, []).isEmpty)
        let simultaneous = [left, right, tap, edge]
        #expect(send(1, simultaneous).isEmpty)
        #expect(send(1.15, simultaneous).isEmpty)
        #expect(send(1.18, []) == [.recognized(.fourFingerTap)])
    }

    @Test func sidePalmNeedsACompactGroupAwayFromTheEdge() {
        let edge = TouchPoint(id: 10, phase: .touching, x: 0.02, y: 0.48)
        let nearby = TouchPoint(id: 11, phase: .touching, x: 0.15, y: 0.51)
        let spread = TouchPoint(id: 12, phase: .touching, x: 0.81, y: 0.18)
        let boundary = TouchPoint(id: 13, phase: .touching, x: 0.07, y: 0.5)
        for (contact, others) in [(edge, [right]), (edge, [nearby, right]),
                                  (edge, [left, spread]), (boundary, [left, right])] {
            var filter = CornerPalmFilter()
            _ = filter.process(frame(0, [contact]))
            let raw = frame(0.20, [contact] + others)
            #expect(filter.process(raw).frame == raw)
        }
    }

    @Test func distantContactRequiresBothSeparationAxesAndAnAlreadyRestingCorner() {
        var displaced = palm
        displaced.y += 0.045
        let broadXOnly = TouchPoint(id: 3, phase: .touching, x: 0.30, y: 0.12)
        let broadYOnly = TouchPoint(id: 3, phase: .touching, x: 0.91, y: 0.72)
        for (time, location, other) in [(0.08, palm, left), (0.2, displaced, left),
                                        (0.2, palm, broadXOnly), (0.2, palm, broadYOnly)] {
            var filter = CornerPalmFilter()
            _ = filter.process(frame(0, [palm]))
            let raw = frame(time, [location, other])
            #expect(filter.process(raw).frame == raw)
        }
    }
}
