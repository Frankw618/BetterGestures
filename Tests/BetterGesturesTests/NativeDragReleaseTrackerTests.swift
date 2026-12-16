import GestureCore
import Testing
@testable import BetterGestures

struct NativeDragReleaseTrackerTests {
    private let fingers = [2, 5, 8]
    private func time(_ frame: Int) -> Double { 1 + Double(frame - 1) * 0.008 }

    private func frame(_ number: Int, _ ids: [Int], builtIn: Bool = true) -> TouchFrame {
        let points = ids.map { TouchPoint(id: $0, phase: .touching, x: Double($0) / 12, y: 0.65) }
        return TouchFrame(timestamp: time(number), frameID: number, deviceID: 1, builtIn: builtIn, touches: points)
    }

    private func press(_ id: UInt64 = 13, device: UInt64 = 1, down: Double? = 1.025) -> TrackpadPress {
        TrackpadPress(device: device, button: .left, id: id, generation: 1, downUptime: down, eventUptime: down)
    }

    private func restingTrio() -> NativeDragReleaseTracker {
        var tracker = NativeDragReleaseTracker()
        for n in 1...4 { _ = tracker.observe(frame(n, fingers), at: time(n)) }
        return tracker
    }

    private func nativeDrag() -> NativeDragReleaseTracker {
        var tracker = restingTrio()
        _ = tracker.observe(press(), phase: .down, at: 1.026)
        _ = tracker.observe(press(), phase: .drag, at: 1.030)
        return tracker
    }

    @Test(arguments: [[2, 5], [2, 8], [5, 8], [2], [5], [8], []])
    func firstLossOfAnyOriginalFingerEndsADragEvenWithNoTouchMovementBeforeDown(remaining: [Int]) {
        var tracker = nativeDrag()
        #expect(tracker.observe(frame(5, remaining), at: time(5)) == press())
        #expect(tracker.observe(frame(6, remaining), at: time(6)) == nil)
        #expect(tracker.canRelease(press(), at: 1.045))
        #expect(tracker.observe(press(), phase: .drag, at: 1.050) == nil)
        tracker.invalidatePress()
        #expect(!tracker.canRelease(press(), at: 1.050))
    }

    @Test func furtherLiftsKeepTheFirstRequestAndDeadline() {
        var tracker = nativeDrag()
        #expect(tracker.observe(frame(5, [2, 5]), at: time(5)) == press())
        #expect(tracker.observe(frame(6, [2]), at: time(6)) == nil)
        #expect(tracker.canRelease(press(), at: time(6)))
        #expect(tracker.observe(frame(7, []), at: time(7)) == nil)
        // The final lift may be the last frame hardware sends.
        #expect(tracker.canRelease(press(), at: time(5) + 0.15))
        #expect(!tracker.canRelease(press(), at: time(5) + 0.17))
    }

    @Test func stationaryOrLowerFingerCountPressWithoutAnAttributedTrioDragStaysNative() {
        for original in [[2], [2, 5], [2, 5, 8, 9]] {
            var tracker = NativeDragReleaseTracker()
            for n in 1...4 { _ = tracker.observe(frame(n, original), at: time(n)) }
            _ = tracker.observe(press(), phase: .down, at: 1.026)
            _ = tracker.observe(frame(5, fingers), at: time(5))
            _ = tracker.observe(press(), phase: .drag, at: 1.038)
            #expect(tracker.observe(frame(6, [2, 5]), at: time(6)) == nil)
        }
        var tracker = restingTrio()
        _ = tracker.observe(press(), phase: .down, at: 1.026)
        #expect(tracker.observe(frame(5, [2]), at: time(5)) == nil)
        var dragAfterLift = press()
        dragAfterLift.eventUptime = 1.037
        #expect(tracker.observe(dragAfterLift, phase: .drag, at: 1.038) == nil)
        #expect(!tracker.canRelease(press(), at: 1.040))
    }

    @Test func delayedQuartzCallbacksUseOriginalEventTimes() {
        var tracker = restingTrio()
        #expect(tracker.observe(frame(5, [2, 5]), at: time(5)) == nil)
        let down = press()
        var realDragBeforeLift = down
        realDragBeforeLift.eventUptime = 1.030
        _ = tracker.observe(down, phase: .down, at: 1.035)
        #expect(tracker.observe(realDragBeforeLift, phase: .drag, at: 1.037) == down)

        tracker = NativeDragReleaseTracker()
        _ = tracker.observe(frame(1, [2]), at: time(1))
        for n in 2...4 { _ = tracker.observe(frame(n, fingers), at: time(n)) }
        let physicalDownBeforeTrio = press(down: 1.003)
        _ = tracker.observe(physicalDownBeforeTrio, phase: .down, at: 1.026)
        _ = tracker.observe(physicalDownBeforeTrio, phase: .drag, at: 1.030)
        #expect(tracker.observe(frame(5, [2, 5]), at: time(5)) == nil)
    }

    @Test func replacementsAdditionsGapsAndStaleContactsInvalidateARelease() {
        for next in [frame(6, [2, 5]), frame(5, [2, 9]), frame(5, [2, 5, 8, 9])] {
            var tracker = nativeDrag()
            #expect(tracker.observe(next, at: time(next.frameID)) == nil)
            #expect(!tracker.canRelease(press(), at: 1.05))
        }
        for next in [frame(6, fingers), frame(6, [2, 8]), frame(6, [9]), frame(7, [2])] {
            var tracker = nativeDrag()
            #expect(tracker.observe(frame(5, [2, 5]), at: time(5)) == press())
            _ = tracker.observe(next, at: time(next.frameID))
            #expect(!tracker.canRelease(press(), at: 1.05))
        }
        var tracker = nativeDrag()
        #expect(tracker.observe(frame(5, [2, 5]), at: time(5)) == press())
        #expect(!tracker.canRelease(press(), at: time(5) + 0.06))
    }

    @Test func anUnattributedOrForeignButtonSequenceCannotReleaseTheTrio() {
        for down in [press(device: 9), press(down: nil), press(down: 0.7), press(down: 1.05)] {
            var tracker = restingTrio()
            _ = tracker.observe(down, phase: .down, at: 1.026)
            _ = tracker.observe(down, phase: .drag, at: 1.030)
            #expect(tracker.observe(frame(5, []), at: time(5)) == nil)
        }
        var tracker = nativeDrag()
        _ = tracker.observe(press(14, device: 9), phase: .drag, at: 1.031)
        #expect(tracker.observe(frame(5, [2, 5]), at: time(5)) == nil)
        tracker = NativeDragReleaseTracker()
        for n in 1...4 { _ = tracker.observe(frame(n, fingers, builtIn: false), at: time(n)) }
        _ = tracker.observe(press(), phase: .down, at: 1.026)
        _ = tracker.observe(press(), phase: .drag, at: 1.030)
        #expect(tracker.observe(frame(5, [], builtIn: false), at: time(5)) == nil)
    }

    @Test func aMatchingNativeReleaseWinsBeforeCommit() {
        var tracker = nativeDrag()
        #expect(tracker.observe(frame(5, [2, 5]), at: time(5)) == press())
        _ = tracker.observe(press(99), phase: .up, at: 1.034)
        #expect(tracker.canRelease(press(), at: 1.035))
        _ = tracker.observe(press(), phase: .up, at: 1.036)
        #expect(!tracker.canRelease(press(), at: 1.037))
    }

    @Test(arguments: [[2, 5], [2, 5, 8]])
    func aConfirmedPalmCannotSupplyOrHideAFingerForTheNativeDrag(realFingers: [Int]) {
        var filter = CornerPalmFilter()
        var tracker = NativeDragReleaseTracker()
        let palm = TouchPoint(id: 27, phase: .touching, x: 0.99, y: 0.01)
        _ = filter.process(.init(timestamp: 0, deviceID: 1, builtIn: true, touches: [palm]))
        for n in 1...5 {
            let real = n == 5 ? Array(realFingers.dropLast()) : realFingers
            var raw = frame(n, real)
            raw.touches.append(palm)
            let filtered = filter.process(raw).frame
            #expect(filtered.ignoredPalmID == palm.id)
            #expect(tracker.observe(filtered, at: time(n)) == nil)
            if n == 4 {
                _ = tracker.observe(press(), phase: .down, at: 1.026)
                _ = tracker.observe(press(), phase: .drag, at: 1.030)
            }
        }
        #expect(!tracker.canRelease(press(), at: 1.040))
    }
}

extension NativeDragReleaseTrackerTests {
    @Test func invalidPositionCannotGrantEarlyRelease() {
        var tracker = nativeDrag()
        var bad = frame(5, [2, 5])
        bad.touches[0].y = .nan
        #expect(tracker.observe(bad, at: time(5)) == nil)
        #expect(!tracker.canRelease(press(), at: time(5)))
    }
}
