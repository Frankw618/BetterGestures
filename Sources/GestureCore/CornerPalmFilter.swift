import Foundation

/// Separates a stationary, isolated contact at the sides or bottom of the built-in trackpad.
public struct CornerPalmFilter: Sendable {
    private struct Candidate: Sendable {
        let id: Int
        var restingX: Double
        var restingY: Double
        var restingSince: Double

        init(_ point: TouchPoint, at time: Double) {
            id = point.id
            restingX = point.x
            restingY = point.y
            restingSince = time
        }

        mutating func update(_ contact: TouchPoint, at time: Double) {
            if hypot(contact.x - restingX, contact.y - restingY) > 0.02 {
                restingX = contact.x
                restingY = contact.y
                restingSince = time
            }
        }
    }

    private enum Session: Sendable {
        case ordinary, interrupted
        case solitary(Candidate, previouslyOverlapping: Bool)
        case awaitingGroup(Candidate, firstFinger: Int)
        case overlapping(Candidate, establishedFingers: Set<Int>)
        case ignored(Int, remaining: Set<Int>)
    }

    public enum Transition: Sendable, Equatable {
        case none, confirmedSolitaryPalm(Int), confirmedPreexistingPalm(palm: Int, firstFinger: Int)
        case confirmedOverlappingPalm(Int), previousContactsLifted
    }

    private struct DeviceState: Sendable {
        var session: Session = .ordinary
        var previous: [TouchPoint] = []
        var previousIDs: Set<Int> = []
        var previousTime = 0.0
        var previousFrameID = 0
        var groupSince = 0.0

        private mutating func ignore(_ id: Int, in frame: TouchFrame) -> TouchFrame {
            let effective = frame.ignoringPalm(id)
            session = .ignored(id, remaining: effective.pressedIDs)
            return effective
        }

        mutating func process(_ frame: TouchFrame) -> (frame: TouchFrame, transition: Transition) {
            let pressed = frame.pressedTouches
            let now = frame.timestamp
            if frame.breaksClock(after: previousTime) || (!previous.isEmpty && frame.restartsSequence(after: previousFrameID)) {
                session = .interrupted
            } else if !previous.isEmpty, frame.skipsFrames(after: previousFrameID) {
                // A reused ID after an unobserved lift is not evidence of the same palm.
                // Pending edge interpretations can be just as ambiguous as a confirmed palm.
                if case .ordinary = session {
                    previous = []
                    previousIDs = []
                    groupSince = now
                } else {
                    session = .interrupted
                }
            }
            defer {
                if frame.pressedIDs != previousIDs { groupSince = now }
                previous = pressed
                previousIDs = frame.pressedIDs
                previousTime = now
                previousFrameID = frame.frameID
            }

            switch session {
            case .interrupted:
                return (frame.suspendingPalmRecognition(), .none)
            case .ignored(let id, let remaining):
                // Keep the identity until lift. Moving an ignored contact must not create a new tap.
                if pressed.contains(where: { $0.id == id }) {
                    // Only the ID set is unchanged. Keep this frame's positions, order and phases.
                    if previousIDs == frame.pressedIDs {
                        return (frame.ignoringPalm(id, reusingIDs: remaining), .none)
                    }
                    return (ignore(id, in: frame), .none)
                }
                if let newID = replacement(for: id, in: frame) {
                    return (ignore(newID, in: frame), .none)
                }
            case .solitary(var candidate, let previouslyOverlapping):
                if let edge = pressed.first(where: { $0.id == candidate.id }), CornerPalmFilter.isEdge(edge) {
                    candidate.update(edge, at: now)
                    if pressed.count == 1 {
                        session = .solitary(candidate, previouslyOverlapping: previouslyOverlapping)
                        return (frame, .none)
                    }
                    if now - candidate.restingSince >= 0.1 {
                        if CornerPalmFilter.isolatedEdgeContact(in: pressed)?.id == edge.id {
                            let transition: Transition = previouslyOverlapping
                                ? .confirmedOverlappingPalm(edge.id) : .confirmedSolitaryPalm(edge.id)
                            return (ignore(edge.id, in: frame), transition)
                        }
                        // One remote fingertip is weak evidence for a side/bottom contact. Keep
                        // the earlier rest evidence but pass both through until a group forms.
                        if pressed.count == 2, let other = pressed.first(where: { $0.id != edge.id }),
                           CornerPalmFilter.isInward(other, from: edge) {
                            session = previouslyOverlapping ? .solitary(candidate, previouslyOverlapping: true)
                                : .awaitingGroup(candidate, firstFinger: other.id)
                            return (frame, .none)
                        }
                    }
                }
            case .awaitingGroup(let candidate, let firstID):
                // This narrower correction can preserve a staggered real tap. Keep it available
                // only while the first real finger never lifts, and the original edge stays put.
                if let edge = pressed.first(where: { $0.id == candidate.id }),
                   CornerPalmFilter.isSameEdgePosition(edge, x: candidate.restingX, y: candidate.restingY) {
                    if pressed.count == 1 {
                        session = .solitary(Candidate(edge, at: now), previouslyOverlapping: true)
                        return (frame, .none)
                    }
                    if let first = pressed.first(where: { $0.id == firstID }), CornerPalmFilter.isInward(first, from: edge) {
                        if pressed.count == 2 { return (frame, .none) }
                        if CornerPalmFilter.isolatedEdgeContact(in: pressed)?.id == edge.id {
                            return (ignore(edge.id, in: frame), .confirmedPreexistingPalm(palm: edge.id, firstFinger: firstID))
                        }
                    }
                }
            case .overlapping(var candidate, let establishedFingers):
                if pressed.count == 1, let edge = pressed.first,
                   edge.id == candidate.id, CornerPalmFilter.isEdge(edge) {
                    session = .solitary(Candidate(edge, at: now), previouslyOverlapping: true)
                    return (frame, .none)
                }
                if let edge = CornerPalmFilter.isolatedEdgeContact(in: pressed), edge.id == candidate.id {
                    candidate.update(edge, at: now)
                    // A simultaneous, still chord has no temporal evidence of a palm. Require an
                    // independent articulation among the other fingers, or a palm that landed later
                    // than an established three-finger group and then stayed still.
                    let retained = pressed.count { $0.id != edge.id && wasPressed($0) }
                    // A fourth contact landing beside three possible resting fingers is also
                    // a three-anchor TipTap. Its own arrival cannot establish the old edge's
                    // identity. Let the recognizer see all four unless it was confirmed earlier.
                    let ambiguousFourth = previous.count == 3 && pressed.count == 4
                    let addedFingertip = !ambiguousFourth && retained >= 2
                        && retained == previous.count - 1 && pressed.count > previous.count
                    let groupRemains = !establishedFingers.isEmpty &&
                        establishedFingers.isSubset(of: frame.pressedIDs)
                    if now - candidate.restingSince >= 0.1, (addedFingertip || groupRemains),
                       CornerPalmFilter.otherFingersAreGrouped(in: pressed, excluding: edge.id) {
                        return (ignore(edge.id, in: frame), .confirmedOverlappingPalm(edge.id))
                    }
                    session = .overlapping(candidate, establishedFingers: groupRemains ? establishedFingers : [])
                    return (frame, .none)
                }
            case .ordinary:
                break
            }

            session = .ordinary
            if pressed.count == 1, let edge = pressed.first, CornerPalmFilter.isEdge(edge) {
                if wasPressed(edge) {
                    // Both anchors may lift through a two-contact frame where side/bottom
                    // isolation cannot be proven. Start a fresh solitary rest interval for the
                    // surviving ID. A later inward group must still corroborate it.
                    session = .solitary(Candidate(edge, at: now), previouslyOverlapping: true)
                    return (frame, .none)
                }
                if !previous.contains(where: { CornerPalmFilter.isSameEdgePosition($0, edge) }) {
                    session = .solitary(Candidate(edge, at: now), previouslyOverlapping: false)
                    return (frame, previous.isEmpty ? .none : .previousContactsLifted)
                }
            }
            if pressed.count >= 2, let edge = CornerPalmFilter.isolatedEdgeContact(in: pressed) {
                let joinsEstablishedGroup = !wasPressed(edge) && previous.count >= 3 && now - groupSince >= 0.1 &&
                    pressed.count == previous.count + 1 && pressed.allSatisfy { $0.id == edge.id || wasPressed($0) }
                session = .overlapping(Candidate(edge, at: now),
                                       establishedFingers: joinsEstablishedGroup ? previousIDs : [])
            }
            return (frame, .none)
        }

        private func wasPressed(_ point: TouchPoint) -> Bool {
            previousIDs.contains(point.id)
        }

        private func replacement(for id: Int, in frame: TouchFrame) -> Int? {
            // A gap could hide a genuine lift and a new deliberate edge touch.
            guard CornerPalmFilter.isAdjacent(frame, toID: previousFrameID, time: previousTime),
                  let old = previous.first(where: { $0.id == id }) else { return nil }
            var replacement: Int?
            for point in frame.pressedTouches where CornerPalmFilter.isSameEdgePosition(old, point) {
                guard !wasPressed(point) else { continue }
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

    private static func isEdge(x: Double, y: Double) -> Bool {
        isBottomCorner(x: x, y: y) || x <= 0.06 || x >= 0.94 || y <= 0.06
    }

    private static func isEdge(_ point: TouchPoint) -> Bool { isEdge(x: point.x, y: point.y) }

    private static func isInward(_ point: TouchPoint, from edge: TouchPoint) -> Bool {
        let dx = abs(point.x - edge.x), dy = point.y - edge.y
        return edge.y <= 0.06 && dy >= 0.30 || (edge.x <= 0.06 || edge.x >= 0.94) && dx >= 0.30
    }

    public static func isolatedEdgeContact(in points: [TouchPoint]) -> TouchPoint? {
        var isolated: TouchPoint?
        for point in points where isEdge(point) {
            let diagonalCorner = isBottomCorner(x: point.x, y: point.y) && points.allSatisfy {
                $0.id == point.id || (abs($0.x - point.x) >= 0.30 && $0.y - point.y >= 0.30)
            }
            let inwardGroup = points.count >= 3 &&
                points.allSatisfy { $0.id == point.id || isInward($0, from: point) } &&
                otherFingersAreGrouped(in: points, excluding: point.id)
            guard diagonalCorner || inwardGroup else { continue }
            guard isolated == nil else { return nil }
            isolated = point
        }
        return isolated
    }

    /// Mid-gesture reinterpretation needs a compact group opposite the edge contact.
    private static func otherFingersAreGrouped(in points: [TouchPoint], excluding edgeID: Int) -> Bool {
        guard let first = points.first(where: { $0.id != edgeID }) else { return false }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points where point.id != edgeID {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        return maxX - minX <= 0.45 && maxY - minY <= 0.45
    }

    static func remainsIsolated(_ initial: TouchPoint, in points: [TouchPoint]) -> Bool {
        guard let edge = isolatedEdgeContact(in: points), edge.id == initial.id else { return false }
        return isSameEdgePosition(initial, edge)
    }

    static func isSameEdgePosition(_ point: TouchPoint, x: Double, y: Double) -> Bool {
        isEdge(point) && isEdge(x: x, y: y) && hypot(point.x - x, point.y - y) <= 0.02
    }

    private static func isSameEdgePosition(_ lhs: TouchPoint, _ rhs: TouchPoint) -> Bool {
        isSameEdgePosition(lhs, x: rhs.x, y: rhs.y)
    }
}
