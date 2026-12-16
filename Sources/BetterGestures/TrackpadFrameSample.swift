import Foundation
import GestureCore

struct TrackpadFrameSample {
    let device: UInt64
    let number: Int
    let deviceTime: TimeInterval
    let arrival: TimeInterval

    init(_ frame: TouchFrame, at time: TimeInterval) {
        device = frame.deviceID
        number = frame.frameID
        deviceTime = frame.timestamp
        arrival = time
    }

    /// Native drag can track an unnumbered stream by time. Sharing the time bounds does
    /// not relax the stationary TipTap rule, which requires two positive frame numbers.
    func follows(_ previous: Self, requiringFrameNumbers: Bool = false) -> Bool {
        if requiringFrameNumbers && (number <= 0 || previous.number <= 0) { return false }
        let interval = deviceTime - previous.deviceTime
        return device == previous.device && TouchFrame.consecutive(number, after: previous.number) &&
            interval > 0 && interval <= 0.05 &&
            arrival >= previous.arrival && arrival - previous.arrival <= 0.08
    }
}

extension TouchFrame {
    /// Native drag and stationary press evidence must come from real contacts
    /// with one point per ID. A palm projection can never supply a finger.
    var hasReliableRawContacts: Bool {
        hasFiniteSample && !hasUncertainPalm && ignoredPalmID == nil && pressedTouches.count == pressedIDs.count
    }

    /// Only motion measured in millimetres needs known sensor dimensions.
    func supportsPhysicalMotion(width: Double, height: Double) -> Bool {
        hasReliableRawContacts && width.isFinite && height.isFinite && width > 0 && height > 0 &&
            pressedTouches.allSatisfy { (0...1).contains($0.x) && (0...1).contains($0.y) }
    }
}
