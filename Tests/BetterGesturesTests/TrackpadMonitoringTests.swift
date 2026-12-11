import Foundation
import GestureCore
import Testing
@testable import BetterGestures

@MainActor
struct TrackpadMonitoringTests {
    private final class Devices: TrackpadDeviceSource {
        let pipeline = TouchPipeline()
        var isListening = false
        var hasFailedDevices = false
        var active = [TrackpadDevice(id: 1, familyID: 1, builtIn: true, width: 155, height: 95)]
        var starts = 0, drains = 0, retries = 0
        var scheduled: [@MainActor @Sendable () -> Void] = []
        var ids: [UInt64: [[UInt64]]] = [1: [[100, 101]]]
        var maps: [([UInt64: UInt64], UInt64)] = []
        var change: (@MainActor () -> Void)?

        func observeDeviceChanges(_ onChange: @escaping @MainActor () -> Void) { change = onChange }
        func start() -> [TrackpadDevice] {
            if isListening { stop() }
            starts += 1
            isListening = true
            if let first = active.first {
                pipeline.handle(.init(timestamp: Double(starts), deviceID: first.id, touches: []))
            }
            return active
        }
        func stop() {
            pipeline.beginDeviceDrain()
            drains += 1
            pipeline.reset()
            isListening = false
        }
        func retryFailedDevices() -> [TrackpadDevice] {
            retries += 1
            hasFailedDevices = false
            return active
        }
        func monitor() -> TrackpadMonitoring {
            TrackpadMonitoring(source: self, pipeline: pipeline,
                publishSenders: { self.maps.append(($0, $1)) }, readPaths: { self.ids },
                schedule: { work in self.scheduled.append(work); return DispatchWorkItem {} })
        }
    }

    @Test func aCancelledRescanCannotRestartOrClearANewListener() {
        let input = Devices()
        let monitor = input.monitor()
        monitor.observeDeviceChanges()
        input.change?()
        #expect(input.scheduled.isEmpty)
        monitor.setListening(true, at: 1)
        monitor.setListening(true, at: 1)
        input.change?()
        monitor.setListening(false, at: 2)
        monitor.setListening(false, at: 2)
        #expect(input.maps.last?.0.isEmpty == true && input.maps.last?.1 == 1)
        #expect(monitor.devices.isEmpty)
        monitor.setListening(true, at: 3)
        monitor.devicesDidChange()
        input.change?()
        // Force the callbacks even though their DispatchWorkItems were cancelled.
        input.scheduled[0]()
        input.scheduled[1]()
        #expect(input.starts == 2 && input.drains == 1)
        #expect(input.pipeline.latestFrames()[1]?.timestamp == 2)
        #expect(input.maps.last?.1 == 1)
        input.scheduled[2]()
        input.scheduled[2]()
        #expect(input.starts == 3 && input.drains == 2)
        #expect(input.maps.last?.1 == 2)
        #expect(input.pipeline.latestFrames()[1]?.timestamp == 3)
    }

    @Test func deviceAndHIDRetriesDoNotDrainTheWorkingPad() {
        let input = Devices()
        let monitor = input.monitor()
        input.hasFailedDevices = true
        monitor.setListening(true, at: 10)
        input.active.append(.init(id: 2, familyID: 2, builtIn: false, width: 140, height: 80))
        monitor.poll(at: 11)
        #expect(input.retries == 0)
        monitor.poll(at: 12)
        #expect(input.retries == 1 && monitor.devices == input.active)
        #expect(input.maps.last?.0 == [100: 1, 101: 1])
        input.ids[2] = [[200]]
        monitor.poll(at: 14)
        #expect(input.maps.last?.0 == [100: 1, 101: 1, 200: 2])
        #expect(input.drains == 0 && input.pipeline.clickDeviceGeneration == 0)
        input.ids[2] = nil
        input.hasFailedDevices = true
        monitor.devicesDidChange()
        input.scheduled[0]()
        monitor.setListening(false)
        let count = input.maps.count
        monitor.poll(at: .greatestFiniteMagnitude)
        #expect(input.retries == 1 && input.maps.count == count)
    }

    @Test func anEmptyScanRetriesWithBackoffAndSupersedesAnOldScheduledScan() {
        let input = Devices()
        let monitor = input.monitor()
        input.active = []
        monitor.setListening(true, at: 0)
        monitor.devicesDidChange()
        monitor.poll(at: 2)
        input.scheduled[0]()
        monitor.poll(at: 5)
        #expect(input.isListening && input.starts == 2)
        monitor.poll(at: 6)
        #expect(input.starts == 3)
    }
}
