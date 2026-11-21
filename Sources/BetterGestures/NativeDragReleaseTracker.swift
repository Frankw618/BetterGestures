import Foundation
import GestureCore

/// Correlates a native left-button drag with one uninterrupted set of three built-in contacts.
/// Both input streams and the final release check are serialized by TouchPipeline.
struct NativeDragReleaseTracker {
    private struct Trio {
        let ids: Set<Int>
        let firstSeen: TimeInterval
        var lastSeen: TimeInterval
    }

    private struct Lift {
        let time: TimeInterval
        let remaining: Set<Int>
        let lastSeen: TimeInterval
    }

    private struct Claim {
        let press: TrackpadPress
        var sawDrag = false
        var requested = false
    }

    private var device: UInt64?
    private var previousFrame = 0
    private var previousTime = -Double.infinity
    private var previousArrival = -Double.infinity
    private var trio: Trio?
    private var lift: Lift?
    private var claim: Claim?

    private static let deliveryWindow = 0.16

    mutating func observe(_ frame: TouchFrame, at time: TimeInterval) -> TrackpadPress? {
        guard frame.builtIn else { return nil }
        let ids = frame.pressedIDs
        let dt = frame.timestamp - previousTime
        let adjacent = device == frame.deviceID && time >= previousArrival && time - previousArrival <= 0.08 &&
            dt > 0 && dt <= 0.05 &&
            ((frame.frameID == 0 && previousFrame == 0) || (frame.frameID > 0 && frame.frameID - 1 == previousFrame))
        device = frame.deviceID
        previousFrame = frame.frameID
        previousTime = frame.timestamp
        previousArrival = time
        // Four raw contacts must not become three by way of a palm projection.
        guard !frame.hasUncertainPalm, frame.ignoredPalmID == nil, ids.count == frame.pressedTouches.count,
              time.isFinite, frame.timestamp.isFinite else {
            resetChord()
            return nil
        }
        if !adjacent { resetChord() }

        if ids.count == 3 {
            if lift != nil || trio?.ids != ids {
                resetChord()
                trio = Trio(ids: ids, firstSeen: time, lastSeen: time)
            } else {
                trio?.lastSeen = time
            }
        } else if let trio, ids.count < 3, ids.isSubset(of: lift?.remaining ?? trio.ids) {
            // More original fingers can lift while the event tap processes the request. Never
            // extend the first deadline, and never accept a new or returning finger in their place.
            lift = Lift(time: lift?.time ?? time, remaining: ids, lastSeen: time)
            return requestIfReady(at: time)
        } else {
            resetChord()
        }
        return nil
    }

    /// `time` is callback arrival in system uptime. The Quartz event time determines whether
    /// the three original contacts had already landed and were still down when dragging began.
    mutating func observe(_ press: TrackpadPress, phase: TrackpadPress.Phase, at time: TimeInterval) -> TrackpadPress? {
        switch phase {
        case .down:
            invalidatePress()
            guard press.device == device, press.button == .left, let down = press.downUptime,
                  down > 0, time >= down, time - down <= Self.deliveryWindow,
                  let trio, trio.firstSeen <= down, down - trio.lastSeen <= 0.035,
                  lift.map({ down <= $0.time }) ?? true else { return nil }
            claim = Claim(press: press)
        case .drag:
            guard let current = claim, current.press == press else {
                invalidatePress()
                return nil
            }
            if !current.sawDrag {
                let eventTime = press.eventUptime ?? time
                guard let down = current.press.downUptime, eventTime >= down, eventTime <= time,
                      lift.map({ eventTime <= $0.time }) ?? true else { return nil }
                claim?.sawDrag = true
            }
            return requestIfReady(at: time)
        case .up:
            if claim?.press == press { invalidatePress() }
        }
        return nil
    }

    func canRelease(_ press: TrackpadPress, at time: TimeInterval) -> Bool {
        guard let current = claim, current.press == press, current.sawDrag, let lift,
              time >= lift.lastSeen, time - lift.time <= Self.deliveryWindow else { return false }
        // The trackpad can stop reporting entirely after all fingers lift. A surviving finger
        // must still have a fresh frame at commit time. Quartz independently rechecks button ownership.
        return lift.remaining.isEmpty || time - lift.lastSeen <= 0.05
    }

    mutating func invalidatePress() { claim = nil }

    private mutating func requestIfReady(at time: TimeInterval) -> TrackpadPress? {
        guard let current = claim, !current.requested, canRelease(current.press, at: time) else { return nil }
        claim?.requested = true
        return current.press
    }

    private mutating func resetChord() {
        trio = nil
        lift = nil
        invalidatePress()
    }
}

/// After a confirmed early release, the trackpad may keep emitting the old native drag.
/// The input filter verifies the sender, event number and nonzero delta. This side verifies
/// that three fingertips have independently regrouped and moved together on the same surface.
struct NativeDragResumeTracker {
    private struct Chord {
        let points: [TouchPoint]
        let ids: Set<Int>
        let widthMM: Double
        let heightMM: Double
        let firstSeen: TimeInterval
        var lastSeen: TimeInterval
        var lastDeviceTime: TimeInterval
        var lastFrame: Int
        var movingTogether = false
        var motionPoints: [TouchPoint]?
        var motionTime: TimeInterval?

        func isContinuous(with frame: TouchFrame, at time: TimeInterval) -> Bool {
            let dt = frame.timestamp - lastDeviceTime
            return dt > 0 && dt <= 0.05 && time >= lastSeen && time - lastSeen <= 0.08 &&
                (frame.frameID == 0 && lastFrame == 0 || frame.frameID > 0 && frame.frameID - 1 == lastFrame)
        }

        mutating func measure(_ current: [TouchPoint], at time: TimeInterval) {
            movingTogether = movedTogether(from: points, to: current)
            // Stationary fingers can stay displaced from their touchdown positions indefinitely.
            // A late native drag must be backed by recent travel of all three, even after a pause.
            if motionPoints.map({ movedTogether(from: $0, to: current) }) ?? movingTogether {
                motionPoints = current
                motionTime = time
            }
        }

        func movedTogether(from reference: [TouchPoint], to current: [TouchPoint]) -> Bool {
            var moves: [(x: Double, y: Double)] = []
            for start in reference {
                guard let end = current.first(where: { $0.id == start.id }) else { return false }
                moves.append(((end.x - start.x) * widthMM, (end.y - start.y) * heightMM))
            }
            let sumX = moves.reduce(0) { $0 + $1.x }
            let sumY = moves.reduce(0) { $0 + $1.y }
            let length = hypot(sumX, sumY)
            guard length > 0 else { return false }
            return moves.allSatisfy { move in
                let projection = (move.x * sumX + move.y * sumY) / length
                return projection >= 1.0 && projection >= 0.8 * hypot(move.x, move.y)
            }
        }
    }

    private enum EndReason { case fingersLifted, uncertainContacts, cancelled }
    private var nativeOwner: TrackpadPress?
    private var releasedPress: TrackpadPress?
    private var chord: Chord?
    private(set) var activePress: TrackpadPress?
    private var ending: EndReason?
    private var waitingForLift = false

    mutating func confirmRelease(_ press: TrackpadPress) {
        guard press.button == .left, activePress == nil || activePress == press else { return }
        if activePress == nil && releasedPress == press { return }
        if ending == .cancelled {
            self = Self()
            return
        }
        if activePress == nil { nativeOwner = press }
        waitingForLift = ending == .uncertainContacts
        releasedPress = press
        activePress = nil
        ending = nil
        chord = nil
    }

    /// Stop searching for a fresh drag. If a logical button is already held, its owner must
    /// still deliver a matching up even on lost frames, disabling the option or device removal.
    @discardableResult
    mutating func cancel() -> TrackpadPress? {
        releasedPress = nil
        nativeOwner = nil
        chord = nil
        waitingForLift = false
        ending = activePress == nil ? nil : .cancelled
        return activePress
    }

    /// A real up ends this hardware sequence. If it belongs to the ancestor rather than the
    /// still-held logical child, the event layer must also finish that child.
    @discardableResult
    mutating func end(_ press: TrackpadPress) -> TrackpadPress? {
        if activePress == press { self = Self(); return nil }
        return releasedPress == press || nativeOwner == press ? cancel() : nil
    }

    mutating func observe(_ frame: TouchFrame, widthMM: Double, heightMM: Double, at time: TimeInterval) -> TrackpadPress? {
        guard let owner = activePress ?? releasedPress, frame.builtIn, frame.deviceID == owner.device else { return nil }
        let points = frame.pressedTouches
        let ids = frame.pressedIDs
        let valid = !frame.hasUncertainPalm && frame.ignoredPalmID == nil && time.isFinite && frame.timestamp.isFinite &&
            widthMM.isFinite && widthMM > 0 && heightMM.isFinite && heightMM > 0 && ids.count == points.count &&
            points.allSatisfy { (0...1).contains($0.x) && (0...1).contains($0.y) }
        if valid, ids.count < 3 {
            waitingForLift = false
            if ending == .uncertainContacts { ending = .fingersLifted }
            let genuineLift = chord.map { ids.isSubset(of: $0.ids) && $0.isContinuous(with: frame, at: time) } ?? false
            chord = nil
            return endActiveDrag(genuineLift ? .fingersLifted : .uncertainContacts)
        }
        guard ending == nil, !waitingForLift else { return nil }
        guard valid, ids.count == 3 else {
            chord = nil
            waitingForLift = true
            return endActiveDrag(.uncertainContacts)
        }

        guard var latest = chord else {
            chord = Chord(points: points, ids: ids, widthMM: widthMM, heightMM: heightMM, firstSeen: time,
                          lastSeen: time, lastDeviceTime: frame.timestamp, lastFrame: frame.frameID)
            return nil
        }
        guard latest.ids == ids, latest.widthMM == widthMM, latest.heightMM == heightMM,
              latest.isContinuous(with: frame, at: time) else {
            chord = nil
            waitingForLift = true
            return endActiveDrag(.uncertainContacts)
        }
        // Once claimed, direction may change freely. An ordinary drag can pause and reverse.
        if activePress == nil { latest.measure(points, at: time) }
        latest.lastSeen = time
        latest.lastDeviceTime = frame.timestamp
        latest.lastFrame = frame.frameID
        chord = latest
        return nil
    }

    /// Called synchronously on a verified, nonzero native drag from the released sequence.
    /// Raw movement alone never arms a button; an old queued mouse event cannot start a new drag.
    mutating func claim(released: TrackpadPress, next: TrackpadPress, at time: TimeInterval) -> Bool {
        guard releasedPress == released, activePress == nil, next.button == .left,
              next.device == released.device, next.generation == released.generation, next.id != released.id,
              let frame = chord, frame.movingTogether, let motion = frame.motionTime, time - motion <= 0.100,
              let eventTime = next.eventUptime,
              eventTime >= frame.firstSeen, time >= max(frame.lastSeen, eventTime),
              time - frame.lastSeen <= 0.030, time - eventTime <= 0.030 else { return false }
        activePress = next
        return true
    }

    func needsRelease(_ press: TrackpadPress) -> Bool { ending != nil && activePress == press }

    func stillActive(_ press: TrackpadPress, at time: TimeInterval) -> Bool {
        guard activePress == press, ending == nil, let chord else { return false }
        return time >= chord.lastSeen && time - chord.lastSeen <= 1
    }

    private mutating func endActiveDrag(_ reason: EndReason) -> TrackpadPress? {
        guard let activePress, ending == nil else { return nil }
        ending = reason
        return activePress
    }
}
