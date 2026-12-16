import Foundation

/// state of one finger on the trackpad in one frame. independent of the framework.
public struct TouchPoint: Sendable, Equatable {
    public enum Phase: String, Sendable {
        case notTouching, starting, hovering, making, touching, breaking, lingering, leaving

        public var isPressed: Bool { self == .making || self == .touching }
    }

    public var id: Int
    public var phase: Phase
    /// normalized position, 0...1. y grows upward.
    public var x: Double
    public var y: Double
    /// velocity as reported by the hardware (normalized units / s).
    public var vx: Double
    public var vy: Double
    public var pressure: Double
    public var hasFinitePosition: Bool { x.isFinite && y.isFinite }
    public var hasFiniteVelocity: Bool { vx.isFinite && vy.isFinite }

    public init(
        id: Int, phase: Phase, x: Double, y: Double, vx: Double = 0, vy: Double = 0,
        pressure: Double = 0
    ) {
        self.id = id
        self.phase = phase
        self.x = x
        self.y = y
        self.vx = vx
        self.vy = vy
        self.pressure = pressure
    }
}

/// one frame from a trackpad. empty `touches` means every finger lifted.
public struct TouchFrame: Sendable, Equatable {
    /// monotonic seconds (the device's own timestamp).
    public var timestamp: Double
    public var frameID: Int
    /// the device that produced the frame (built-in trackpad, magic trackpad…).
    public var deviceID: UInt64
    public var builtIn: Bool
    public var touches: [TouchPoint] {
        didSet {
            ignoredPalmID = nil
            hasUncertainPalm = false
            (pressedTouches, finitePositions) = Self.pressed(in: touches)
            pressedIDs = Set(pressedTouches.lazy.map(\.id))
        }
    }
    /// Raw points remain available for the Live view and debug log.
    public private(set) var ignoredPalmID: Int?
    /// Contacts used for recognition and physical click counting.
    public private(set) var pressedTouches: [TouchPoint]
    public private(set) var pressedIDs: Set<Int>
    /// A lost frame broke an edge contact's identity. Keep showing raw points until all lift.
    public private(set) var hasUncertainPalm = false

    var hasRawPress: Bool { ignoredPalmID != nil || !pressedTouches.isEmpty }

    // Retain the raw result across palm projections. A bad measurement is
    // neither a real lift nor reliable evidence of a stationary fingertip.
    private var finitePositions: Bool
    public var hasFiniteSample: Bool { timestamp.isFinite && finitePositions }

    /// Frame numbers are optional. A stream with no numbers must also meet
    /// its caller's time bounds to qualify as adjacent.
    public static func consecutive(_ number: Int, after previous: Int) -> Bool {
        (number == 0 && previous == 0) || (number > 0 && number - 1 == previous)
    }

    public func skipsFrames(after previous: Int) -> Bool {
        frameID > 0 && previous > 0 && !Self.consecutive(frameID, after: previous)
    }

    func restartsSequence(after previous: Int) -> Bool {
        frameID > 0 && previous > 0 && frameID < previous
    }

    public func breaksSampleContinuity(after previousTime: Double) -> Bool {
        !hasFiniteSample || (previousTime.isFinite && timestamp < previousTime)
    }

    public init(timestamp: Double, frameID: Int = 0, deviceID: UInt64 = 0, builtIn: Bool = false,
                touches: [TouchPoint], reusingIDsFrom previous: TouchFrame? = nil) {
        self.timestamp = timestamp
        self.frameID = frameID
        self.deviceID = deviceID
        self.builtIn = builtIn
        self.touches = touches
        (pressedTouches, finitePositions) = Self.pressed(in: touches)
        // Reuse only the immutable ID set. Fresh coordinates, phases and frame
        // numbers still drive every palm, continuity and recognition check.
        if pressedTouches.isEmpty {
            pressedIDs = []
        } else if let previous, previous.deviceID == deviceID,
           pressedTouches.elementsEqual(previous.pressedTouches, by: { $0.id == $1.id }) {
            pressedIDs = previous.pressedIDs
        } else {
            pressedIDs = Set(pressedTouches.lazy.map(\.id))
        }
    }

    /// Only reuse the effective IDs for the same palm and unchanged raw membership.
    func ignoringPalm(_ id: Int, reusingIDs: Set<Int>? = nil) -> TouchFrame {
        var effective = self
        effective.ignoredPalmID = id
        if pressedTouches.count == 1, pressedTouches[0].id == id {
            effective.pressedTouches = []
            effective.pressedIDs = []
            return effective
        }
        effective.pressedTouches.removeAll { $0.id == id }
        if let reusingIDs { effective.pressedIDs = reusingIDs }
        else { effective.pressedIDs.remove(id) }
        return effective
    }

    func suspendingPalmRecognition() -> TouchFrame {
        var frame = self
        frame.hasUncertainPalm = true
        return frame
    }

    private static func pressed(in touches: [TouchPoint]) -> ([TouchPoint], Bool) {
        // Validate positions in the same pass. The usual all-pressed frame
        // still shares the original array and inactive points never count.
        var filtered: [TouchPoint]?
        var finite = true
        for (index, touch) in touches.enumerated() {
            if touch.phase.isPressed {
                if !touch.hasFinitePosition { finite = false }
                filtered?.append(touch)
            } else if filtered == nil {
                filtered = Array(touches[..<index])
            }
        }
        return (filtered ?? touches, finite)
    }
}
