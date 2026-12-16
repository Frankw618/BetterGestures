import GestureCore
import Dispatch
import os
import Testing
@testable import BetterGestures

struct TouchSourceLifecycleTests {
    @Test func twoScansCannotIdentifyTheSamePadByItsTemporaryID() {
        let pipeline = TouchPipeline()
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [.threeFingerTap: .commandClick]))
        let fingers = (1...3).map { TouchPoint(id: $0, phase: .touching, x: Double($0) / 4, y: 0.5) }
        pipeline.setDragSurfaces([:], transientIDs: [1])
        pipeline.handle(.init(timestamp: 1, deviceID: 1, touches: fingers))
        pipeline.beginDeviceDrain()
        pipeline.reset()
        pipeline.handle(.init(timestamp: 1.01, deviceID: 1, touches: fingers))
        pipeline.handle(.init(timestamp: 1.05, deviceID: 1, touches: []))
        #expect(pipeline.latestEventID() == 1)
    }

    @Test(arguments: [false, true])
    func continuousContactsCannotRestartATapOrHoldAcrossDeviceRescan(hold: Bool) {
        let pipeline = TouchPipeline()
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [hold ? .threeFingerHold : .threeFingerTap: .commandClick]))
        func sample(_ time: Double, device: UInt64 = 1, _ count: Int = 3, phase: TouchPoint.Phase = .touching) {
            let fingers = (1...3).prefix(count).map { TouchPoint(id: $0, phase: phase, x: Double($0) / 4, y: 0.5) }
            pipeline.handle(.init(timestamp: time, deviceID: device, builtIn: true, touches: fingers))
        }
        sample(1)
        sample(1.55)
        let before = pipeline.latestEventID()
        #expect(before == (hold ? 1 : 0))
        pipeline.beginDeviceDrain()
        pipeline.reset()
        sample(1.56)
        if hold { sample(2.12) }
        sample(hold ? 2.14 : 1.60, 0)
        #expect(pipeline.latestEventID() == before)
        // The next independent touch still works with exactly the same IDs.
        sample(3)
        if hold { sample(3.56) }
        sample(hold ? 3.60 : 3.04, 0)
        #expect(pipeline.latestEventID() == before + 1)
        sample(4)
        pipeline.beginDeviceDrain()
        pipeline.reset()
        sample(4.01, device: 2)
        sample(4.01, phase: .making)
        if hold { sample(4.56, device: 2); sample(4.56) }
        sample(hold ? 4.60 : 4.05, 0)
        sample(hold ? 4.60 : 4.05, device: 2, 0)
        #expect(pipeline.latestEventID() == before + 3)
    }

    @Test func rescanDrainsOldFramesBeforeResetAndKeepsTheNewDevicesFirstFrame() {
        let pipeline = TouchPipeline()
        var starts = 0
        var drains = 0
        func frame(device: UInt64, fingers: Int) -> TouchFrame {
            TouchFrame(timestamp: 1, deviceID: device, touches: (0..<fingers).map {
                TouchPoint(id: $0, phase: .touching, x: 0.3, y: 0.6)
            })
        }
        func fingerCounts() -> [Int] {
            let latest = pipeline.latestFrames()
            return [1, 2].map { latest[$0]?.pressedTouches.count ?? 0 }
        }

        let source = TouchSource(prepare: pipeline.prepare, beginDrain: pipeline.beginDeviceDrain, reset: pipeline.reset, startDevices: { _ in
            #expect(fingerCounts() == [0, 0])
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
        #expect(fingerCounts() == [1, 0])
        #expect(source.start().isEmpty)
        #expect(source.isListening) // an empty device list must still permit a rescan
        #expect(fingerCounts() == [0, 0])
        #expect(source.start().map(\.id) == [2])
        #expect(fingerCounts() == [0, 1])
        #expect(drains == 2)
        source.stop()
        source.stop()
        #expect(drains == 3)
        #expect(!source.isListening)
        #expect(fingerCounts() == [0, 0])
    }

    @Test func rescanCancelsQueuedActionsBeforeWaitingForCallbacks() throws {
        let captured = OSAllocatedUnfairLock(initialState: 0)
        let cancelled = DispatchSemaphore(value: 0)
        let pipeline = TouchPipeline { _, _, _ in
            captured.withLock { $0 += 1 }
            return { .sent }
        }
        pipeline.setEventHandler { if $0.outcome == .cancelled { cancelled.signal() } }
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerTap: .commandClick]))
        let fingers = (1...3).map { TouchPoint(id: $0, phase: .touching, x: Double($0) / 4, y: 0.5) }
        func frame(_ time: Double, _ contacts: [TouchPoint]) -> TouchFrame {
            .init(timestamp: time, deviceID: 1, touches: contacts)
        }
        var queued: TouchPipeline.Work?
        let source = TouchSource(prepare: pipeline.prepare, beginDrain: pipeline.beginDeviceDrain, reset: pipeline.reset,
            startDevices: { _ in [] }, stopDevices: {
                queued?()
                #expect(cancelled.wait(timeout: .now() + 2) == .success)
                pipeline.handle(frame(2, fingers))
                #expect((pipeline.latestFrames()[1]?.pressedTouches.count ?? 0) == 0)
                #expect(!pipeline.handlePress(.init(device: 1, button: .left, id: 1, generation: 0), .down))
                #expect(pipeline.prepare(frame(2.05, [])) == nil)
            })
        _ = source.start()
        pipeline.handle(frame(1, fingers))
        let capture: TouchPipeline.Work = try #require(pipeline.prepare(frame(1.05, [])))
        queued = capture
        source.stop()
        #expect(captured.withLock { $0 } == 0)
        #expect(pipeline.latestEventID() == 1)
    }
}

extension TouchSourceLifecycleTests {
    @Test(arguments: [false, true])
    func inventoryReassignmentCannotCarryADrainedTouchToANewDevice(partial: Bool) {
        let pipeline = TouchPipeline()
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [.threeFingerTap: .commandClick]))
        let fingers = (1...3).map { TouchPoint(id: $0, phase: .touching, x: Double($0) / 4, y: 0.5) }
        pipeline.handle(.init(timestamp: 1, deviceID: 1, touches: fingers))
        pipeline.beginDeviceDrain()
        pipeline.reset()
        pipeline.setDragSurfaces([:], transientIDs: [1], identifiedDevices: partial ? nil : [2])
        pipeline.handle(.init(timestamp: 1.1, deviceID: 1, touches: fingers))
        pipeline.handle(.init(timestamp: 1.15, deviceID: 1, touches: []))
        #expect(pipeline.latestEventID() == 1)
    }

    @Test func consecutiveRescansWithoutFreshFramesCannotRepeatAHold() {
        let pipeline = TouchPipeline()
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [.threeFingerHold: .commandClick]))
        let fingers = (1...3).map { TouchPoint(id: $0, phase: .touching, x: Double($0) / 4, y: 0.5) }
        func sample(_ t: Double, _ fingers: [TouchPoint]) {
            pipeline.handle(.init(timestamp: t, deviceID: 1, builtIn: true, touches: fingers))
        }
        sample(1, fingers)
        sample(1.55, fingers)
        #expect(pipeline.latestEventID() == 1)
        for _ in 0..<2 { pipeline.beginDeviceDrain(); pipeline.reset() }
        sample(1.56, fingers)
        sample(2.12, fingers)
        sample(2.17, [])
        #expect(pipeline.latestEventID() == 1)
        sample(3, fingers)
        sample(3.55, fingers)
        #expect(pipeline.latestEventID() == 2)
    }
}
