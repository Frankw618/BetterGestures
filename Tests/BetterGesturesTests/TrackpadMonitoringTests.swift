import CoreGraphics
import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

@MainActor
struct TrackpadMonitoringTests {
    private final class Devices: TrackpadDeviceSource {
        let pipeline: TouchPipeline
        var isListening = false
        var hasFailedDevices = false
        var active = [TrackpadDevice(id: 1, familyID: 1, builtIn: true, width: 155, height: 95)]
        var starts = 0, drains = 0, retries = 0
        var registrations = 0, registrationFails = false
        var scheduled: [@MainActor @Sendable () -> Void] = []
        var ids: [UInt64: [[UInt64]]] = [1: [[100, 101]]]
        var maps: [([UInt64: UInt64], UInt64)] = []
        var change: (@MainActor () -> Void)?

        init(pipeline: TouchPipeline = TouchPipeline()) { self.pipeline = pipeline }

        func observeDeviceChanges(_ onChange: @escaping @MainActor () -> Void) -> Bool {
            registrations += 1
            if registrationFails { return false }
            change = onChange
            return true
        }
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
        func monitor(filter: InputFilter? = nil) -> TrackpadMonitoring {
            TrackpadMonitoring(source: self, pipeline: pipeline,
                publishSenders: { senders, generation, gap in
                    self.maps.append((senders, generation))
                    filter?.setClickDevices(senders, generation: generation, gap: gap)
                }, readPaths: { self.ids }, readMice: { [900] },
                schedule: { work in self.scheduled.append(work); return DispatchWorkItem {} })
        }
    }

    @Test(arguments: [true, false])
    func wakeCannotSendAQueuedPreSleepAction(receivedSleep: Bool) throws {
        let completed = DispatchSemaphore(value: 0)
        let decisions = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
        let pipeline = TouchPipeline { _, _, _ in
            { .sent }
        }
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerTap: .commandClick], frontmostPID: 10))
        pipeline.setEventHandler { result in
            if result.outcome != .pending {
                decisions.withLock { $0.append(result.outcome) }
                completed.signal()
            }
        }
        let input = Devices(pipeline: pipeline)
        let monitor = input.monitor()
        monitor.setListening(true)
        func prepareTap(_ time: Double) throws -> TouchPipeline.Work {
            let fingers = (1...3).map { TouchPoint(id: $0, phase: .touching, x: Double($0) / 4, y: 0.5) }
            pipeline.handle(.init(timestamp: time, deviceID: 1, builtIn: true, touches: fingers))
            return try #require(pipeline.prepare(.init(timestamp: time + 0.05, deviceID: 1, builtIn: true, touches: [])))
        }
        let pending = try prepareTap(1.2)
        if receivedSleep { monitor.willSleep() }
        monitor.didWake {
            #expect(pipeline.latestFrames().isEmpty)
            monitor.setListening(true)
        }
        #expect(input.drains == 1 && input.starts == 2)
        pending()
        try #require(completed.wait(timeout: .now() + 1) == .success)
        #expect(decisions.withLock { $0 } == [.cancelled])
        let fresh = try prepareTap(2.2)
        fresh()
        try #require(completed.wait(timeout: .now() + 1) == .success)
        #expect(decisions.withLock { $0 } == [.cancelled, .sent])
    }

    @Test func suspendedContactAndStaleHotplugCannotSurviveWake() throws {
        let input = Devices()
        let monitor = input.monitor()
        monitor.observeDeviceChanges()
        monitor.setListening(true)
        input.change?()
        let stale = try #require(input.scheduled.first)
        monitor.willSleep()
        monitor.willSleep()
        input.change?()
        input.hasFailedDevices = true
        monitor.poll(at: .greatestFiniteMagnitude)
        input.pipeline.handle(.init(timestamp: 1.8, deviceID: 1, touches: []))
        stale()
        #expect(input.scheduled.count == 1 && input.retries == 0 && input.starts == 1)
        #expect(input.pipeline.latestFrames().isEmpty)
        input.hasFailedDevices = false
        monitor.didWake {
            input.ids = [1: [[300]]]
            monitor.setListening(true)
            #expect(input.starts == 1)
        }
        stale()
        #expect(input.starts == 2 && input.drains == 1)
        #expect(input.maps.last?.0 == [300: 1] && input.maps.last?.1 == 1)
        #expect(input.pipeline.latestFrames()[1]?.timestamp == 2)
    }

    @Test func wakeRespectsTheLatestPolicyAndRecoversAnEmptyFirstScan() throws {
        let input = Devices()
        let monitor = input.monitor()
        monitor.willSleep()
        monitor.setListening(true)
        #expect(input.starts == 0)
        monitor.didWake { monitor.setListening(false) }
        #expect(input.starts == 0 && !input.isListening)
        monitor.setListening(true)
        monitor.willSleep()
        let pad = input.active
        input.active = []
        monitor.didWake { monitor.setListening(true) }
        #expect(input.starts == 2 && monitor.devices.isEmpty)
        let retry = try #require(input.scheduled.first)
        input.active = pad
        retry()
        #expect(input.starts == 3 && monitor.devices == pad)
        monitor.willSleep()
        monitor.didWake { monitor.setListening(false) }
        retry()
        #expect(!input.isListening && monitor.devices.isEmpty && input.starts == 3)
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

    @Test func notificationRegistrationRecoversWithBackoffAndReconcilesMissedDevicesOnce() {
        let input = Devices()
        let monitor = input.monitor()
        input.registrationFails = true
        monitor.observeDeviceChanges(at: 1)
        monitor.setListening(true, at: 1)
        monitor.poll(at: 2)
        #expect(input.registrations == 1 && input.starts == 1)
        monitor.poll(at: 3)
        input.registrationFails = false
        input.active.append(.init(id: 2, familyID: 2, builtIn: false, width: 140, height: 80))
        monitor.poll(at: 6)
        #expect(input.registrations == 2 && input.scheduled.isEmpty)
        monitor.poll(at: 7)
        monitor.poll(at: 20)
        monitor.observeDeviceChanges(at: 30)
        #expect(input.registrations == 3 && input.scheduled.count == 1)
        input.scheduled.first?()
        #expect(input.starts == 2 && monitor.devices == input.active)
        input.change?()
        #expect(input.scheduled.count == 2)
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

    @Test func wakeRestoresClicksAfterTheBuiltInTouchStreamReturnsBeforeHID() throws {
        let pipeline = TouchPipeline(captureAction: { _, _, _ in
            Issue.record("Preview dispatched a shortcut")
            return { .cancelled }
        }, hardwareButtonDown: { _ in false })
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [.threeFingerClick: .commandClick]))
        let filter = InputFilter(handlePress: pipeline.handlePress, observeButtons: pipeline.observeButtons,
                                 hardwareButtonDown: { _ in false })
        filter.setCaptureClicks(true)
        let input = Devices(pipeline: pipeline)
        let monitor = input.monitor(filter: filter)
        let fingers = (1...3).map { TouchPoint(id: $0, phase: .touching, x: Double($0) / 4, y: 0.5) }
        func press(_ sender: Int64, _ number: Int64) throws -> CGEvent {
            let event = try #require(CGEvent(source: nil))
            event.type = .leftMouseDown
            event.setIntegerValueField(try #require(CGEventField(rawValue: 87)), value: sender)
            event.setIntegerValueField(.mouseEventNumber, value: number)
            return event
        }
        monitor.setListening(true)
        pipeline.handle(.init(timestamp: 1.1, deviceID: 1, builtIn: true, touches: fingers))
        let old = try press(100, 10)
        #expect(filter.shouldDrop(.leftMouseDown, old))
        #expect(pipeline.latestEventID() == 1)

        // A hotplug can reuse a hardware ID with a new or temporarily missing sender.
        input.ids = [:]
        monitor.devicesDidChange()
        let rescan = try #require(input.scheduled.first)
        rescan()
        #expect(input.maps.last?.0.isEmpty == true && input.maps.last?.1 == 1)
        #expect(pipeline.liveSnapshot().heldButtons.isEmpty)
        pipeline.handle(.init(timestamp: 2.1, deviceID: 1, builtIn: true, touches: fingers))
        let gap = try press(300, 11)
        #expect(!filter.shouldDrop(.leftMouseDown, gap))
        #expect(!filter.shouldDrop(.leftMouseUp, gap))
        #expect(pipeline.latestEventID() == 1)

        input.ids = [1: [[300]]]
        monitor.poll(at: .greatestFiniteMagnitude)
        #expect(input.starts == 2 && input.drains == 1)
        #expect(input.maps.last?.0 == [300: 1] && input.maps.last?.1 == 1)
        let fresh = try press(300, 12)
        #expect(filter.shouldDrop(.leftMouseDown, fresh))
        #expect(filter.shouldDrop(.leftMouseUp, old))
        #expect(pipeline.liveSnapshot().heldButtons == [1: [.left]])
        #expect(filter.shouldDrop(.leftMouseUp, fresh))
        #expect(pipeline.liveSnapshot().heldButtons.isEmpty)
        #expect(pipeline.latestEventID() == 2)
    }

    @Test(arguments: [false, true], [CGMouseButton.left, .right])
    func aNativePressDuringHIDRecoveryVetoesOnlyTheUnresolvedTrackpad(recovered: Bool, button: CGMouseButton) throws {
        let actions = OSAllocatedUnfairLock(initialState: [GestureAction]())
        let held = OSAllocatedUnfairLock(initialState: false)
        let buttonDown: @Sendable (CGMouseButton) -> Bool = { $0 == button && held.withLock { $0 } }
        let pipeline = TouchPipeline(captureAction: { action, _, _ in
            actions.withLock { $0.append(action) }
            return { .sent }
        }, hardwareButtonDown: buttonDown)
        let close = try GestureAction(parsing: "focus+cmd+w")
        pipeline.apply(.init(enabled: true, bindings: [.twoAnchorTipTapLeft: close]))
        let filter = InputFilter(handlePress: pipeline.handlePress, observeButtons: pipeline.observeButtons,
                                 hardwareButtonDown: buttonDown)
        filter.setCaptureClicks(true)
        let input = Devices(pipeline: pipeline)
        input.active.append(.init(id: 2, familyID: 2, builtIn: false, width: 140, height: 80))
        input.ids = [2: [[200]]]
        let monitor = input.monitor(filter: filter)
        monitor.setListening(true, at: 0)
        let anchors = [0.4, 0.5].enumerated().map { TouchPoint(id: $0, phase: .touching, x: $1, y: 0.55) }
        let tip = TouchPoint(id: 9, phase: .touching, x: 0.24, y: 0.55)
        func sample(_ time: Double, device: UInt64 = 1, tap: Bool = false) {
            pipeline.handle(.init(timestamp: time, deviceID: device, builtIn: device == 1,
                                  touches: tap ? anchors + [tip] : anchors))
        }
        func edge(_ down: Bool, sender: Int64 = 300) throws {
            let event = try #require(CGEvent(source: nil))
            event.type = button == .left ? (down ? .leftMouseDown : .leftMouseUp) : (down ? .rightMouseDown : .rightMouseUp)
            event.setIntegerValueField(try #require(CGEventField(rawValue: 87)), value: sender)
            event.setIntegerValueField(.mouseEventNumber, value: 9)
            event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            event.setIntegerValueField(.eventSourceStateID, value: Int64(CGEventSourceStateID.hidSystemState.rawValue))
            held.withLock { $0 = down }
            #expect(!filter.shouldDrop(event.type, event))
        }
        sample(1.1)
        sample(1.1, device: 2)
        // Both a positively identified mouse and another pad keep their
        // native press. Neither can block a TipTap on the missing pad.
        for sender: Int64 in [900, 200] {
            let time = sender == 900 ? 1.4 : 1.6
            try edge(true, sender: sender)
            sample(time, tap: true)
            sample(time + 0.04)
            try edge(false, sender: sender)
            #expect(actions.withLock { $0 } == [close])
            actions.withLock { $0.removeAll() }
        }
        try edge(true)
        if recovered {
            input.ids[1] = [[300, 301]]
            monitor.poll(at: 2)
        }
        sample(2.1, tap: true)
        sample(2.15)
        #expect(actions.withLock { $0.isEmpty })
        #expect(pipeline.liveSnapshot().heldButtons.isEmpty)
        sample(2.1, device: 2, tap: true)
        sample(2.15, device: 2)
        #expect(actions.withLock { $0 } == [close])
        try edge(false, sender: recovered ? 301 : 300)
        sample(2.25, tap: true)
        sample(2.30)
        #expect(actions.withLock { $0 } == [close, close])
        sample(2.5, tap: true)
        try edge(true)
        try edge(false)
        sample(2.55)
        #expect(actions.withLock { $0 } == [close, close])
    }

    @Test(arguments: [true, false], [true, false])
    func aMissedPressStaysBlockedAcrossWakeAndAnEmptyScan(recoverTapFirst: Bool, wake: Bool) throws {
        let held = OSAllocatedUnfairLock(initialState: true)
        let actions = OSAllocatedUnfairLock(initialState: [String]())
        let pipeline = TouchPipeline(captureAction: { action, _, _ in
            actions.withLock { $0.append(action.text) }
            return { .sent }
        }, hardwareButtonDown: { $0 == .left && held.withLock { $0 } })
        pipeline.apply(.init(enabled: true, bindings: [.threeAnchorTipTapLeft: try .init(parsing: "f6")],
                             nativeThreeFingerDragEnabled: true))
        let input = Devices(pipeline: pipeline)
        let monitor = input.monitor()
        monitor.setListening(true)
        let pad = input.active
        pipeline.observeButtons(.interrupted)
        if recoverTapFirst { pipeline.observeButtons(.resumed) }
        input.active = []
        if wake {
            monitor.willSleep()
            monitor.didWake { monitor.setListening(true) }
        } else {
            monitor.devicesDidChange()
            let rescan = try #require(input.scheduled.first)
            rescan()
        }
        #expect(monitor.devices.isEmpty && input.maps.last?.0.isEmpty == true)
        input.active = pad
        monitor.poll(at: .greatestFiniteMagnitude)
        #expect(monitor.devices == pad && pipeline.clickDeviceGeneration == 2)
        #expect(input.maps.last?.0 == [100: 1, 101: 1] && input.maps.last?.1 == 2)

        // There was no attributable mouseDown. Resetting the touch generation must
        // not erase the independent HID evidence even before the tap recovers.
        let anchors = [0.4, 0.5, 0.6].enumerated().map { TouchPoint(id: $0, phase: .touching, x: $1, y: 0.55) }
        let tip = TouchPoint(id: 9, phase: .touching, x: 0.24, y: 0.55)
        func sample(_ time: Double, tap: Bool = false) {
            pipeline.handle(.init(timestamp: time, deviceID: 1, builtIn: true,
                                  touches: tap ? anchors + [tip] : anchors))
        }
        sample(4)
        sample(4.2, tap: true)
        sample(4.25)
        if !recoverTapFirst { pipeline.observeButtons(.resumed) }
        sample(4.3, tap: true)
        sample(4.35)
        #expect(actions.withLock { $0.isEmpty })
        held.withLock { $0 = false }
        pipeline.observeButtons(.nativeUp(button: .left, sender: 0, number: 0, uptime: nil))
        sample(4.4, tap: true)
        sample(4.45)
        #expect(actions.withLock { $0 } == ["f6"])
    }
}

extension TrackpadMonitoringTests {
    @Test(arguments: [false, true])
    func partialRescanKeepsFailedPadContactsUntilItsFirstRetryFrame(hold: Bool) throws {
        let input = Devices()
        let pipeline = input.pipeline
        pipeline.apply(.init(enabled: true, previewing: true,
                             bindings: [hold ? .threeFingerHold : .threeFingerTap: .commandClick]))
        let monitor = input.monitor()
        let a = input.active[0]
        let b = TrackpadDevice(id: 2, familyID: 2, builtIn: false, width: 140, height: 80)
        input.active = [a, b]
        input.ids[2] = [[200]]
        monitor.setListening(true)
        let fingers = (1...3).map { TouchPoint(id: $0, phase: .touching, x: Double($0) / 4, y: 0.5) }
        func sample(_ pad: TrackpadDevice, _ t: Double, lift: Bool = false) {
            pipeline.handle(.init(timestamp: t, deviceID: pad.id, builtIn: pad.builtIn,
                                  touches: lift ? [] : fingers))
        }
        sample(a, 2)
        sample(a, 2.55)
        let count = hold ? 1 : 0
        #expect(pipeline.latestEventID() == UInt64(count))

        input.hasFailedDevices = true
        input.active = [b]
        monitor.devicesDidChange()
        let rescan = try #require(input.scheduled.first)
        rescan()
        #expect(monitor.devices == [b])
        sample(b, 3)
        input.active = [a, b]
        monitor.poll(at: .greatestFiniteMagnitude)
        #expect(input.retries == 1 && input.drains == 1 && monitor.devices == [a, b])
        sample(b, hold ? 3.55 : 3.04)
        sample(b, hold ? 3.6 : 3.05, lift: true)
        #expect(pipeline.latestEventID() == UInt64(count + 1))
        sample(a, 4)
        sample(a, hold ? 4.55 : 4.04)
        sample(a, hold ? 4.6 : 4.05, lift: true)
        #expect(pipeline.latestEventID() == UInt64(count + 1))
        sample(a, 5)
        sample(a, hold ? 5.55 : 5.04)
        sample(a, hold ? 5.6 : 5.05, lift: true)
        #expect(pipeline.latestEventID() == UInt64(count + 2))
    }
}
