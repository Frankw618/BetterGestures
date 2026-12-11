import GestureCore
import Testing
@testable import BetterGestures

struct TrackpadFrameSampleTests {
    private func sample(_ number: Int, _ sensor: Double, _ arrival: Double, device: UInt64 = 1) -> TrackpadFrameSample {
        TrackpadFrameSample(TouchFrame(timestamp: sensor, frameID: number, deviceID: device, touches: []), at: arrival)
    }

    @Test func twoPoliciesShareTimeAndDeviceChecksButOnlyOneAcceptsUnnumberedFrames() {
        let zero = sample(0, 1, 5)
        let next = sample(0, 1.008, 5.008)
        let firstNumbered = sample(1, 1.008, 5.008)
        for later in [next, firstNumbered] {
            #expect(later.follows(zero))
            #expect(!later.follows(zero, requiringFrameNumbers: true))
        }
        let first = sample(71, 1, 5)
        let ordinary = sample(72, 1.008, 5.008)
        for strict in [true, false] {
            #expect(ordinary.follows(first, requiringFrameNumbers: strict))
            for damaged in [sample(73, 1.008, 5.008), sample(72, 0.99, 5.008),
                            sample(72, 1.06, 5.008), sample(72, 1.008, 5.09), sample(72, 1.008, 5.008, device: 2)] {
                #expect(!damaged.follows(first, requiringFrameNumbers: strict))
            }
        }
    }
}
