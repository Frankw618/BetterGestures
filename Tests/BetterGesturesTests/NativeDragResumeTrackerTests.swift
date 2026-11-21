import GestureCore
import Testing
@testable import BetterGestures

struct NativeDragResumeTrackerTests {
    private let ids = [4, 5, 11]
    private let base = [(x: 0.22, y: 0.65), (x: 0.38, y: 0.68), (x: 0.54, y: 0.63)]

    private func token(_ id: UInt64, eventTime: Double? = nil, device: UInt64 = 7, generation: UInt64 = 1) -> TrackpadPress {
        TrackpadPress(device: device, button: .left, id: id, generation: generation,
                      downUptime: eventTime, eventUptime: eventTime)
    }

    private func frame(_ index: Int, _ contactIDs: [Int], dx: [Double] = [0, 0, 0], dy: [Double] = [0, 0, 0],
                       builtIn: Bool = true) -> TouchFrame {
        let points = contactIDs.enumerated().map { offset, id in
            let i = offset % 3
            return TouchPoint(id: id, phase: .touching, x: base[i].x + dx[i] / 156, y: base[i].y + dy[i] / 96)
        }
        return TouchFrame(timestamp: Double(index) * 0.008, frameID: index, deviceID: 7, builtIn: builtIn, touches: points)
    }

    private func time(_ index: Int) -> Double { 2 + Double(index) * 0.008 }

    @discardableResult
    private func observe(_ tracker: inout NativeDragResumeTracker, _ sample: TouchFrame,
                         width: Double = 156, height: Double = 96) -> TrackpadPress? {
        tracker.observe(sample, widthMM: width, heightMM: height, at: time(sample.frameID))
    }

    private func prepared(dx: [Double] = [1.25, 1.25, 1.25], dy: [Double] = [0, 0, 0]) -> NativeDragResumeTracker {
        var tracker = NativeDragResumeTracker()
        tracker.confirmRelease(token(1))
        observe(&tracker, frame(1, [4, 5]))
        observe(&tracker, frame(2, ids))
        observe(&tracker, frame(3, ids, dx: dx, dy: dy))
        return tracker
    }

    @Test func aMappedTapperMovingAloneOrTwoMovingFingersNeverStartANewDrag() {
        for (dx, dy) in [
            ([0, 0, 2.0], [0.0, 0, 0]), ([3.0, 3, 0.2], [0.0, 0, 0]),
            ([0.90, 0.9, 0.9], [0.0, 0, 0]), ([3.0, 3, 0], [0.0, 0, 2.0]),
            ([-2.0, 2, 2], [0.0, 0, 0]), ([5.0, 5, 1.2], [0.0, 0, 2.0])
        ] {
            var tracker = prepared(dx: dx, dy: dy)
            #expect(tracker.claim(released: token(1), next: token(2, eventTime: time(3)), at: time(3)) == false)
        }
        var tracker = prepared()
        observe(&tracker, frame(4, [4, 5], dx: [8, 8, 0]))
        #expect(tracker.claim(released: token(1), next: token(2, eventTime: time(4)), at: time(4)) == false)
    }

    @Test func staleThreeFingerDisplacementCannotArmALaterOneFingerWiggle() {
        var tracker = prepared()
        for n in 4...20 { observe(&tracker, frame(n, ids, dx: [1.25, 1.25, 1.25])) }
        observe(&tracker, frame(21, ids, dx: [1.25, 1.25, 1.55]))
        #expect(tracker.claim(released: token(1), next: token(2, eventTime: time(21)), at: time(21)) == false)
        observe(&tracker, frame(22, ids, dx: [2.65, 2.65, 2.72]))
        #expect(tracker.claim(released: token(1), next: token(2, eventTime: time(22)), at: time(22)) == true)
    }

    @Test func requiresFreshMovementFromTheExactTailAfterThisTrioLanded() {
        let when = time(3)
        var tracker = prepared(dx: [0, 0, 0], dy: [-1.3, -1.1, -1.5])
        #expect(tracker.claim(released: token(19), next: token(2, eventTime: when), at: when) == false)
        #expect(tracker.claim(released: token(1), next: token(1, eventTime: when), at: when) == false)
        #expect(tracker.claim(released: token(1), next: token(2, eventTime: nil), at: when) == false)
        #expect(tracker.claim(released: token(1), next: token(2, eventTime: time(1)), at: when) == false)
        #expect(tracker.claim(released: token(1), next: token(2, eventTime: when, device: 8), at: when) == false)
        #expect(tracker.claim(released: token(1), next: token(2, eventTime: when, generation: 9), at: when) == false)
        #expect(tracker.claim(released: token(1), next: token(2, eventTime: when), at: when + 0.05) == false)
        #expect(tracker.claim(released: token(1), next: token(2, eventTime: when), at: when) == true)
        #expect(tracker.claim(released: token(1), next: token(3, eventTime: when), at: when) == false)
    }

    @Test(arguments: [false, true])
    func repeatedAttemptsAcceptReusedAndCompletelyNewIDs(afterFullLift: Bool) {
        var tracker = prepared()
        var previous = token(1)
        var sample = 3
        let groups = afterFullLift ? [ids, [3, 10, 12], ids] : [ids, [5, 11, 7], [11, 7, 4]]
        for (index, newIDs) in groups.enumerated() {
            if index > 0 {
                sample += 1; observe(&tracker, frame(sample, newIDs))
                #expect(tracker.claim(released: previous, next: token(UInt64(index+2), eventTime: time(sample)), at: time(sample)) == false)
                sample += 1; observe(&tracker, frame(sample, newIDs, dx: [2, 1.7, 1.5]))
            }
            let next = token(UInt64(index+2), eventTime: time(sample))
            #expect(tracker.claim(released: previous, next: next, at: time(sample)) == true)
            sample += 1
            #expect(observe(&tracker, frame(sample, afterFullLift ? [] : Array(newIDs.suffix(2)))) == next)
            #expect(tracker.needsRelease(next))
            sample += 1
            #expect(observe(&tracker, frame(sample, afterFullLift ? [] : Array(newIDs.suffix(2)))) == nil)
            tracker.confirmRelease(next)
            #expect(!tracker.needsRelease(next))
            previous = next
        }
    }

    @Test func lostFramesReplacedIDsAndFourContactsMustReleaseAnAlreadyStartedDrag() {
        let next = token(2, eventTime: time(3))
        for changed in [frame(5, ids), frame(4, [4, 5, 6]), frame(4, [4, 5, 11, 8])] {
            var tracker = prepared()
            #expect(tracker.claim(released: token(1), next: next, at: time(3)) == true)
            #expect(tracker.stillActive(next, at: time(3) + 0.5))
            #expect(!tracker.stillActive(next, at: time(3) + 1.01))
            #expect(observe(&tracker, changed) == next)
            #expect(tracker.needsRelease(next))
            #expect(!tracker.stillActive(next, at: time(changed.frameID)))
            tracker.confirmRelease(next)
            observe(&tracker, frame(6, ids))
            observe(&tracker, frame(7, ids, dx: [3, 3, 3]))
            #expect(tracker.claim(released: next, next: token(3, eventTime: time(7)), at: time(7)) == false)
            observe(&tracker, frame(8, []))
            observe(&tracker, frame(9, ids))
            observe(&tracker, frame(10, ids, dx: [2, 2, 2]))
            #expect(tracker.claim(released: next, next: token(3, eventTime: time(10)), at: time(10)) == true)
        }
    }

    @Test func untrustedContactEvidenceCannotOfferAResumedDrag() {
        let next = token(2, eventTime: time(3))
        for (width, height) in [(0.0, 96.0), (156.0, .nan), (.infinity, 96.0)] {
            var tracker = NativeDragResumeTracker()
            tracker.confirmRelease(token(1))
            observe(&tracker, frame(2, ids), width: width, height: height)
            observe(&tracker, frame(3, ids, dx: [2, 2, 2]), width: width, height: height)
            #expect(tracker.claim(released: token(1), next: next, at: time(3)) == false)
        }
        var tracker = NativeDragResumeTracker()
        tracker.confirmRelease(token(1))
        observe(&tracker, frame(2, ids, builtIn: false))
        observe(&tracker, frame(3, ids, dx: [2, 2, 2], builtIn: false))
        #expect(tracker.claim(released: token(1), next: next, at: time(3)) == false)

        tracker = prepared()
        var filter = CornerPalmFilter()
        let palm = TouchPoint(id: 27, phase: .touching, x: 0.99, y: 0.01)
        _ = filter.process(.init(timestamp: 0, frameID: 0, deviceID: 7, builtIn: true, touches: [palm]))
        var palmFrame = frame(4, ids)
        palmFrame.timestamp = 0.20
        palmFrame.touches.append(palm)
        let filtered = filter.process(palmFrame).frame
        #expect(filtered.ignoredPalmID == palm.id)
        #expect(filtered.pressedTouches.count == 3)
        observe(&tracker, filtered)
        #expect(tracker.claim(released: token(1), next: token(2, eventTime: time(4)), at: time(4)) == false)
    }

    @Test func aCancelledChildOrEndedNativeTailCannotRearmTheSameDrag() {
        var tracker = prepared()
        let next = token(2, eventTime: time(3))
        #expect(tracker.claim(released: token(1), next: next, at: time(3)) == true)
        #expect(tracker.end(token(77)) == nil)
        #expect(tracker.stillActive(next, at: time(3)))
        #expect(tracker.end(token(1)) == next)
        #expect(tracker.needsRelease(next))
        tracker.confirmRelease(next)
        observe(&tracker, frame(5, ids))
        observe(&tracker, frame(6, ids, dx: [2, 2, 2]))
        #expect(tracker.claim(released: next, next: token(3, eventTime: time(6)), at: time(6)) == false)

        tracker = prepared()
        tracker.end(token(1))
        #expect(tracker.claim(released: token(1), next: next, at: time(3)) == false)
    }

    @Test func losingPalmIdentityFinishesAnOwnedRedragEvenWhenThreeRawIDsStillMatch() {
        var tracker = prepared()
        let next = token(2, eventTime: time(3))
        #expect(tracker.claim(released: token(1), next: next, at: time(3)) == true)

        var filter = CornerPalmFilter()
        let palm = TouchPoint(id: 4, phase: .touching, x: 0.99, y: 0.01)
        _ = filter.process(.init(timestamp: 0, frameID: 1, deviceID: 7, builtIn: true, touches: [palm]))
        var realTips = frame(2, [5, 11]); realTips.timestamp = 0.2; realTips.touches.append(palm)
        #expect(filter.process(realTips).frame.ignoredPalmID == palm.id)
        var reused = frame(4, ids); reused.timestamp = 0.22
        var uncertain = filter.process(reused).frame
        #expect(uncertain.hasUncertainPalm && uncertain.ignoredPalmID == nil)
        #expect(uncertain.pressedIDs == Set(ids))
        // Align this filtered sample with the child's clock. Its raw shape and sequence are
        // otherwise exactly what a normal ongoing redrag would accept.
        uncertain.timestamp = frame(4, ids).timestamp
        #expect(observe(&tracker, uncertain) == next)
        #expect(tracker.needsRelease(next))
    }
}
