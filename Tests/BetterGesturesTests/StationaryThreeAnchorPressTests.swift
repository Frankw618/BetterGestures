import CoreGraphics
import GestureCore
import Testing
@testable import BetterGestures

struct StationaryThreeAnchorPressTests {
    private static let pad = CGSize(width: 156, height: 96)
    private static let anchors = [point(1, 0.35), point(2, 0.49), point(3, 0.63)]
    private static func point(_ id: Int, _ x: Double, _ y: Double = 0.52) -> TouchPoint {
        TouchPoint(id: id, phase: .touching, x: x, y: y)
    }

    private struct Trial {
        var tracker = StationaryThreeAnchorPress()
        var number = 100
        var time = 12.0
        var size = StationaryThreeAnchorPressTests.pad
        var minHold = 0.1
        mutating func step(_ points: [TouchPoint], builtIn: Bool = true, device: UInt64 = 1, interval: Double = 0.008) {
            number += 1
            time += interval
            tracker.receive(.init(timestamp: time, frameID: number, deviceID: device, builtIn: builtIn, touches: points),
                            at: time, size: size, minHold: minHold)
        }
        mutating func rest(_ points: [TouchPoint] = StationaryThreeAnchorPressTests.anchors, count: Int = 18) {
            for _ in 0..<count { step(points) }
        }
        func press(_ id: UInt64 = 1, device: UInt64 = 1, button: CGMouseButton = .left, offset: Double = 0) -> TrackpadPress {
            TrackpadPress(device: device, button: button, id: id, generation: 1, downUptime: time + offset)
        }
        mutating func begin() -> TrackpadPress {
            let key = press()
            tracker.begin(key, at: time)
            return key
        }
    }

    @Test func keepsTheOriginalAnchorsAcrossAlternatingOutsideTouches() {
        var t = Trial()
        t.step(Array(Self.anchors.prefix(1)))
        t.step(Array(Self.anchors.prefix(2)))
        t.rest()
        let key = t.begin()
        #expect(t.tracker.permitsTipTap(during: key))
        for tapper in [Self.point(4, 0.22), Self.point(9, 0.75)] {
            t.step(Self.anchors + [tapper])
            #expect(t.tracker.permitsTipTap(during: key))
            t.step(Self.anchors)
            #expect(t.tracker.permitsTipTap(during: key))
        }
        t.tracker.end(t.press(2))
        #expect(t.tracker.permitsTipTap(during: key))
        t.tracker.end(key)
        #expect(!t.tracker.permitsTipTap(during: key))
    }

    @Test func freshThreeFingerEvidenceMustPredateTheNativeDown() {
        var t = Trial()
        t.minHold = 0.2
        t.rest(count: 12)
        let early = t.begin()
        t.rest(count: 40)
        #expect(!t.tracker.permitsTipTap(during: early))
        t.tracker.end(early)
        t.rest(count: 32)
        let older = t.press(2, offset: -0.14)
        t.tracker.begin(older, at: t.time)
        #expect(!t.tracker.permitsTipTap(during: older))
        t.tracker.end(older)
        t.rest(count: 32)
        let delivered = t.press(3, offset: -0.012)
        t.tracker.begin(delivered, at: t.time)
        #expect(t.tracker.permitsTipTap(during: delivered))
        var one = Trial()
        one.minHold = 0
        one.step(Self.anchors)
        let first = one.begin()
        #expect(!one.tracker.permitsTipTap(during: first))
    }

    @Test func singleFingerAndWholeGroupMovementHaveDistinctLimitsAndLatch() {
        for group in [false, true] {
            var t = Trial()
            t.rest()
            let key = t.begin()
            var shifted = Self.anchors
            for i in shifted.indices where group || i == 0 { shifted[i].x += (group ? 1.1 : 1.6) / t.size.width }
            t.step(shifted)
            t.rest()
            #expect(!t.tracker.permitsTipTap(during: key))
        }
        var t = Trial()
        t.rest()
        let key = t.begin()
        var shifted = Self.anchors
        shifted[0].y += 1.4 / t.size.height
        t.step(shifted)
        #expect(t.tracker.permitsTipTap(during: key))
    }

    enum Interrupted: CaseIterable { case missingAnchor, replacedAnchor, replacedTapper, extra, gap, clock, size, palm, invalidCoordinate }
    @Test(arguments: Interrupted.allCases)
    func invalidatesTheEntirePressWhenIdentityOrGeometryIsLost(_ change: Interrupted) {
        var t = Trial()
        t.rest()
        let key = t.begin()
        let fourth = Self.point(4, 0.76)
        t.step(Self.anchors + [fourth])
        var points = Self.anchors + [fourth]
        switch change {
        case .missingAnchor: points.remove(at: 1)
        case .replacedAnchor: points[1].id = 12
        case .replacedTapper: points[3].id = 12
        case .extra: points.append(Self.point(5, 0.22))
        case .gap: t.number += 1
        case .clock: t.time -= 0.3
        case .size: t.size = .zero
        case .palm: points[3] = Self.point(4, 0.02, 0.02)
        case .invalidCoordinate: points[1].x = .nan
        }
        t.step(points)
        t.rest()
        #expect(!t.tracker.permitsTipTap(during: key))
    }

    @Test func onlyASingleAttributedLeftDownFromTheBuiltInPadCanQualify() {
        for mode in 0..<4 {
            var t = Trial()
            if mode == 0 { t.size = .zero }
            for _ in 0..<24 { t.step(Self.anchors, builtIn: mode != 1) }
            let key = t.press(device: mode == 2 ? 8 : 1, button: mode == 3 ? .right : .left)
            t.tracker.begin(key, at: t.time)
            #expect(!t.tracker.permitsTipTap(during: key))
        }
    }

    @Test func explicitCancellationCannotBeUndoneByAnotherDownOrStableFrames() {
        var t = Trial()
        t.rest()
        let key = t.begin()
        t.tracker.cancel()
        t.rest()
        t.tracker.begin(key, at: t.time)
        #expect(!t.tracker.permitsTipTap(during: key))
        t.tracker.end(key)
        t.rest()
        let next = t.press(2)
        t.tracker.begin(next, at: t.time)
        #expect(t.tracker.permitsTipTap(during: next))
        #expect(!t.tracker.permitsTipTap(during: key))
    }
}
