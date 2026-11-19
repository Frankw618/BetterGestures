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
                       pressed.allSatisfy({ $0.id == corner.id || CornerPalmFilter.isDistant($0, from: corner) }) {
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
            let elapsed = frame.timestamp - previousTime
            let consecutive = (frame.frameID == 0 && previousFrameID == 0)
                || (frame.frameID > 0 && frame.frameID - 1 == previousFrameID)
            // A gap could hide a genuine lift and a new deliberate edge touch.
            guard consecutive, elapsed > 0, elapsed <= 0.025, let old = previous.first(where: { $0.id == id }) else { return nil }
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

    private static func isBottomCorner(_ point: TouchPoint) -> Bool {
        point.y <= 0.12 && (point.x <= 0.08 || point.x >= 0.92)
    }

    private static func isDistant(_ point: TouchPoint, from corner: TouchPoint) -> Bool {
        abs(point.x - corner.x) >= 0.30 && abs(point.y - corner.y) >= 0.30
    }

    private static func isSameCornerPosition(_ lhs: TouchPoint, _ rhs: TouchPoint) -> Bool {
        isBottomCorner(lhs) && isBottomCorner(rhs) && hypot(lhs.x - rhs.x, lhs.y - rhs.y) <= 0.02
    }
}
