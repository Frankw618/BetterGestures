import Foundation

/// Recognizes a palm that was already resting alone in a bottom corner when distant fingers landed.
public struct CornerPalmFilter: Sendable {
    private struct Candidate: Sendable {
        let id: Int
        var restingX: Double
        var restingY: Double
        var restingSince: Double

        mutating func update(_ contact: TouchPoint, at time: Double) {
            if hypot(contact.x - restingX, contact.y - restingY) > 0.02 {
                restingX = contact.x
                restingY = contact.y
                restingSince = time
            }
        }
    }

    private enum Session: Sendable {
        case candidate(Candidate), ordinary, ignored(Int)
    }

    public enum Transition: Sendable, Equatable {
        case none, confirmedSolitaryPalm(Int), previousContactsLifted
    }

    private struct DeviceState: Sendable {
        var session: Session = .ordinary
        var previous: [TouchPoint] = []
        var previousTime = 0.0
        var previousFrameID = 0

        mutating func process(_ frame: TouchFrame) -> (frame: TouchFrame, transition: Transition) {
            let pressed = frame.pressedTouches
            defer {
                previous = pressed
                previousTime = frame.timestamp
                previousFrameID = frame.frameID
            }
            switch session {
            case .ignored(let id):
                if pressed.contains(where: { $0.id == id }) { return (frame.ignoringPalm(id), .none) }
                if let newID = replacement(for: id, in: frame) {
                    session = .ignored(newID)
                    return (frame.ignoringPalm(newID), .none)
                }
            case .candidate(var candidate):
                if let corner = pressed.first(where: { $0.id == candidate.id }), CornerPalmFilter.isBottomCorner(corner) {
                    candidate.update(corner, at: frame.timestamp)
                    if pressed.count == 1 {
                        session = .candidate(candidate)
                        return (frame, .none)
                    }
                    if frame.timestamp - candidate.restingSince >= 0.1,
                       CornerPalmFilter.isolatedCorner(in: pressed)?.id == corner.id {
                        session = .ignored(corner.id)
                        return (frame.ignoringPalm(corner.id), .confirmedSolitaryPalm(corner.id))
                    }
                }
            case .ordinary:
                break
            }

            session = .ordinary
            guard pressed.count == 1, let corner = pressed.first, CornerPalmFilter.isBottomCorner(corner),
                  !previous.contains(where: { $0.id == corner.id || CornerPalmFilter.isSameCornerPosition($0, corner) })
            else { return (frame, .none) }
            session = .candidate(Candidate(id: corner.id, restingX: corner.x, restingY: corner.y,
                                           restingSince: frame.timestamp))
            // Only a new solitary corner with no surviving or colocated predecessor splits sessions.
            return (frame, previous.isEmpty ? .none : .previousContactsLifted)
        }

        private func replacement(for id: Int, in frame: TouchFrame) -> Int? {
            // A gap could hide a genuine lift and a new deliberate edge touch.
            guard CornerPalmFilter.isAdjacent(frame, toID: previousFrameID, time: previousTime),
                  let old = previous.first(where: { $0.id == id }) else { return nil }
            var replacement: Int?
            for point in frame.pressedTouches where CornerPalmFilter.isSameCornerPosition(old, point) {
                guard !previous.contains(where: { $0.id == point.id }) else { continue }
                guard replacement == nil else { return nil }
                replacement = point.id
            }
            return replacement
        }
    }

    private var devices: [UInt64: DeviceState] = [:]

    public init() {}

    public mutating func process(_ frame: TouchFrame) -> (frame: TouchFrame, transition: Transition) {
        guard frame.builtIn else { return (frame, .none) }
        guard !frame.pressedTouches.isEmpty else {
            devices[frame.deviceID] = nil
            return (frame, .none)
        }
        return devices[frame.deviceID, default: DeviceState()].process(frame)
    }

    static func isAdjacent(_ frame: TouchFrame, toID previousID: Int, time previousTime: Double) -> Bool {
        let consecutive = (frame.frameID == 0 && previousID == 0) || (frame.frameID > 0 && frame.frameID - 1 == previousID)
        let elapsed = frame.timestamp - previousTime
        return consecutive && elapsed > 0 && elapsed <= 0.025
    }

    private static func isBottomCorner(x: Double, y: Double) -> Bool {
        y <= 0.12 && (x <= 0.08 || x >= 0.92)
    }

    private static func isBottomCorner(_ point: TouchPoint) -> Bool {
        isBottomCorner(x: point.x, y: point.y)
    }

    private static func isDistant(_ point: TouchPoint, from corner: TouchPoint) -> Bool {
        abs(point.x - corner.x) >= 0.30 && abs(point.y - corner.y) >= 0.30
    }

    /// Two points in the bottom strip cannot be far apart vertically, so at most one corner qualifies.
    static func isolatedCorner(in points: [TouchPoint]) -> TouchPoint? {
        guard let corner = points.first(where: isBottomCorner),
              points.allSatisfy({ $0.id == corner.id || isDistant($0, from: corner) }) else { return nil }
        return corner
    }

    static func remainsIsolated(_ initial: TouchPoint, in points: [TouchPoint]) -> Bool {
        guard let corner = isolatedCorner(in: points), corner.id == initial.id else { return false }
        return isSameCornerPosition(initial, corner)
    }

    static func isSameCornerPosition(_ point: TouchPoint, x: Double, y: Double) -> Bool {
        isBottomCorner(point) && isBottomCorner(x: x, y: y) && hypot(point.x - x, point.y - y) <= 0.02
    }

    private static func isSameCornerPosition(_ lhs: TouchPoint, _ rhs: TouchPoint) -> Bool {
        isSameCornerPosition(lhs, x: rhs.x, y: rhs.y)
    }
}
