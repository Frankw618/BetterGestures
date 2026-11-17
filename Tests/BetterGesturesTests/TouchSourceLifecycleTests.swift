import GestureCore
import Testing
@testable import BetterGestures

struct TouchSourceLifecycleTests {
    @Test func rescanDrainsOldFramesBeforeResetAndKeepsTheNewDevicesFirstFrame() {
        let pipeline = TouchPipeline()
        var starts = 0
        var drains = 0
        func frame(device: UInt64, fingers: Int) -> TouchFrame {
            TouchFrame(timestamp: 1, deviceID: device, touches: (0..<fingers).map {
                TouchPoint(id: $0, phase: .touching, x: 0.3, y: 0.6)
            })
        }

        let source = TouchSource(handler: pipeline.handle, reset: pipeline.reset, startDevices: { _ in
            #expect(pipeline.fingerState().counts.isEmpty)
            starts += 1
            if starts == 2 { return [] }
            let device: UInt64 = starts == 1 ? 1 : 2
            pipeline.handle(frame(device: device, fingers: 1))
            return [.init(id: device, familyID: 0, builtIn: false, width: 100, height: 80)]
        }, stopDevices: {
            drains += 1
            // A callback already in flight finishes before the bridge returns from stopping.
            if drains == 1 { pipeline.handle(frame(device: 1, fingers: 3)) }
        })

        #expect(source.start().map(\.id) == [1])
        #expect(pipeline.fingerState().counts == [1: 1])
        #expect(source.start().isEmpty)
        #expect(source.isListening) // an empty device list must still permit a rescan
        #expect(pipeline.fingerState().counts.isEmpty)
        #expect(source.start().map(\.id) == [2])
        #expect(pipeline.fingerState().counts == [2: 1])
        #expect(drains == 2)
        source.stop()
        source.stop()
        #expect(drains == 3)
        #expect(!source.isListening)
        #expect(pipeline.fingerState().counts.isEmpty)
    }
}
