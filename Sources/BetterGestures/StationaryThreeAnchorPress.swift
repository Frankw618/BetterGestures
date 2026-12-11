import Foundation
import GestureCore

/// Tracks three stationary fingers during one identified left press. It neither handles
/// mouse events nor decides which gesture the fourth finger performed.
struct StationaryThreeAnchorPress {
    private struct Anchors {
        let ids: Set<Int>
        let points: [TouchPoint]
        let size: CGSize

        func areStill(in frame: TouchFrame) -> Bool {
            var dxTotal = 0.0, dyTotal = 0.0
            for start in points {
                guard let current = frame.pressedTouches.first(where: { $0.id == start.id }) else { return false }
                let dx = (current.x - start.x) * size.width, dy = (current.y - start.y) * size.height
                guard hypot(dx, dy) <= 1.5 else { return false }
                dxTotal += dx
                dyTotal += dy
            }
            return hypot(dxTotal, dyTotal) <= 3.0 // Three fingers: at most 1 mm of mean translation.
        }
    }

    private struct Rest {
        let anchors: Anchors
        let start: TrackpadFrameSample
        let minHold: TimeInterval
        var secondFrameAt: TimeInterval?
    }

    private var last: TrackpadFrameSample?
    private var rest: Rest?
    private var press: TrackpadPress?
    private var qualified: Anchors?
    private var fourth: Int?

    /// Supply the palm-filtered frame. It retains all raw touches, with explicit flags when
    /// raw and effective contacts differ. The caller serializes frames and button events.
    mutating func receive(_ frame: TouchFrame, at uptime: TimeInterval, size: CGSize, minHold: TimeInterval) {
        guard frame.builtIn else {
            if press?.device == frame.deviceID || last?.device == frame.deviceID { cancel(); last = nil }
            return
        }
        if let press, frame.deviceID != press.device { return }
        let sample = TrackpadFrameSample(frame, at: uptime)
        let continuous = last.map { sample.follows($0, requiringFrameNumbers: true) } ?? false
        last = sample
        guard frame.frameID > 0, frame.timestamp.isFinite, uptime.isFinite,
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              minHold.isFinite, minHold >= 0,
              frame.ignoredPalmID == nil, !frame.hasUncertainPalm,
              (3...4).contains(frame.pressedTouches.count), frame.pressedTouches.count == frame.pressedIDs.count,
              frame.pressedTouches.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }),
              CornerPalmFilter.isolatedEdgeContact(in: frame.pressedTouches) == nil else { cancel(); return }

        if press != nil {
            guard let qualified, continuous, qualified.size == size, qualified.areStill(in: frame) else {
                cancel(); return
            }
            let extra = frame.pressedTouches.first { !qualified.ids.contains($0.id) }?.id
            if let fourth, let extra, fourth != extra { cancel(); return }
            fourth = extra
        } else if frame.pressedTouches.count == 3 {
            if continuous, let saved = rest, saved.minHold == minHold, saved.anchors.size == size,
               saved.anchors.ids == frame.pressedIDs, saved.anchors.areStill(in: frame) {
                if saved.secondFrameAt == nil { rest?.secondFrameAt = uptime }
            } else {
                rest = Rest(anchors: Anchors(ids: frame.pressedIDs, points: frame.pressedTouches, size: size),
                            start: sample, minHold: minHold)
            }
        } else {
            rest = nil
        }
    }

    /// Only the original .down can qualify a press; it cannot become eligible while held.
    /// The same stable trio must already have existed when the native event was stamped.
    mutating func begin(_ newPress: TrackpadPress, at uptime: TimeInterval) {
        let existing = press
        let prepared = rest
        cancel()
        press = newPress
        guard existing == nil, newPress.button == .left,
              let down = newPress.downUptime, down.isFinite, down > 0, uptime.isFinite,
              uptime >= down, uptime - down <= 0.08,
              let prepared, let last, last.device == newPress.device, abs(last.arrival - down) <= 0.035,
              uptime >= last.arrival, let second = prepared.secondFrameAt, second <= down,
              down - prepared.start.arrival >= prepared.minHold,
              last.deviceTime - prepared.start.deviceTime >= prepared.minHold else { return }
        qualified = prepared.anchors
    }

    /// Query on the same frame just passed to receive, after confirming no other button owns input.
    func permitsTipTap(during current: TrackpadPress) -> Bool {
        current == press && qualified != nil
    }

    mutating func end(_ ended: TrackpadPress) {
        if ended == press { reset() }
    }

    /// Keep the press identity. A moving or otherwise ambiguous press stays ineligible until up.
    mutating func cancel() {
        qualified = nil
        fourth = nil
        rest = nil
    }

    mutating func reset() { self = Self() }
}
