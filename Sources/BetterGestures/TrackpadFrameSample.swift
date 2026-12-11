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
        let consecutive = (number == 0 && previous.number == 0) || (number > 0 && number - 1 == previous.number)
        return device == previous.device && consecutive && interval > 0 && interval <= 0.05 &&
            arrival >= previous.arrival && arrival - previous.arrival <= 0.08
    }
}
