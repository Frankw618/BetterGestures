import Dispatch
import Foundation
import IOKit.hid
import Testing
import os
@testable import BetterGestures

/// Never enumerate or open a real HID device in these tests.
struct MouseMotionMonitorTests {
    private typealias Monitor = MouseMotionMonitor

    @MainActor private final class FakeSession: Monitor.Session {
        var status = Monitor.Status.noMouse
        var stops = 0
        func retryFailedDevices(at now: TimeInterval) {}
        func stop() { stops += 1 }
    }

    @Test @MainActor func hotplugAndPermissionChangesDoNotDuplicateOrLeakObservers() {
        var granted = false
        var opens = 0
        let session = FakeSession()
        let monitor = Monitor(access: { granted }, start: { opens += 1; return session })
        #expect(!monitor.configure(enabled: true))
        #expect(monitor.status == .permissionRequired && opens == 0)
        granted = true
        #expect(!monitor.configure(enabled: true))
        #expect(monitor.status == .noMouse)
        session.status = .ready
        #expect(monitor.configure(enabled: true))
        session.status = .noMouse
        #expect(!monitor.configure(enabled: true))
        session.status = .unavailable
        #expect(!monitor.configure(enabled: true))
        #expect(opens == 1 && session.stops == 0)
        granted = false
        #expect(!monitor.configure(enabled: true))
        #expect(session.stops == 1)
        granted = true
        session.status = .ready
        #expect(monitor.configure(enabled: true))
        #expect(!monitor.configure(enabled: false))
        #expect(!monitor.configure(enabled: false))
        #expect(monitor.status == .disabled && opens == 2 && session.stops == 2)
    }

    @Test @MainActor func unavailableSessionCanRecoverAndStopsOnDestruction() {
        let session = FakeSession()
        var blocked = true
        var monitor: Monitor? = Monitor(access: { true }, start: { blocked ? nil : session })
        #expect(monitor?.configure(enabled: true) == false)
        #expect(monitor?.status == .unavailable)
        blocked = false
        session.status = .ready
        #expect(monitor?.configure(enabled: true) == true)
        monitor = nil
        #expect(session.stops == 1)
    }

    @Test func distinguishesDeviceAccessAndUnsupportedMotionFromTransientFailures() {
        #expect(Monitor.OpenError(kIOReturnSuccess) == nil)
        #expect(Monitor.OpenError(kIOReturnUnsupported) == .unsupported)
        #expect(Monitor.OpenError(kIOReturnUnsupportedMode) == .unsupported)
        #expect(Monitor.OpenError(kIOReturnNotPermitted) == .permissionRequired)
        #expect(Monitor.OpenError(kIOReturnNotPrivileged) == .permissionRequired)
        #expect(Monitor.OpenError(kIOReturnBusy) == .unavailable)
        #expect(Monitor.OpenError(kIOReturnExclusiveAccess) == .unavailable)
    }

    @Test @MainActor func onlyTransientFailuresRetryOnTheExistingStatusPoll() {
        var attempts = [Int: Int]()
        var closed = [Int]()
        let devices = Monitor.DeviceStreams<Int>(open: { device in
            attempts[device, default: 0] += 1
            switch device {
            case 1 where attempts[1] != 3, 2 where attempts[2] != 2: return .failure(.unavailable)
            case 3: return .failure(.unsupported)
            case 4: return .failure(.permissionRequired)
            default: return .success(Monitor.Stream { _ in })
            }
        }, close: { closed.append($0) })
        let monitor = Monitor(access: { true }, start: { devices })
        #expect(!monitor.configure(enabled: true, at: 0))
        devices.attach(0, at: 0)
        devices.attach(1, at: 0)
        devices.attach(1, at: 1) // a duplicate matching callback must not force an open
        devices.attach(2, at: 1)
        #expect(!monitor.configure(enabled: true, at: 1))
        #expect(attempts == [0: 1, 1: 1, 2: 1])
        #expect(!monitor.configure(enabled: true, at: 2))
        #expect(attempts == [0: 1, 1: 2, 2: 1])
        #expect(!monitor.configure(enabled: true, at: 3))
        #expect(attempts == [0: 1, 1: 2, 2: 2])
        #expect(!monitor.configure(enabled: true, at: 5))
        #expect(monitor.status == .unavailable && closed.isEmpty)
        #expect(monitor.configure(enabled: true, at: 6))
        #expect(attempts == [0: 1, 1: 3, 2: 2])
        devices.attach(3, at: 6)
        #expect(monitor.status == .unsupported)
        devices.attach(4, at: 6)
        #expect(monitor.status == .permissionRequired)
        #expect(!monitor.configure(enabled: true, at: 100))
        #expect(attempts == [0: 1, 1: 3, 2: 2, 3: 1, 4: 1] && closed.isEmpty)
        devices.detach(3)
        devices.detach(4)
        #expect(monitor.status == .ready)
        #expect(!monitor.configure(enabled: false, at: 101))
        #expect(closed.sorted() == [0, 1, 2])
    }

    @Test @MainActor func removalAndPermissionLossRetireRetriesAndStreams() {
        var granted = true
        var attempts = [Int]()
        var closed = [Int]()
        let devices = Monitor.DeviceStreams<Int>(open: { device in
            attempts.append(device)
            return device == 0 ? .success(Monitor.Stream { _ in }) : .failure(.unavailable)
        }, close: { closed.append($0) })
        let monitor = Monitor(access: { granted }, start: { devices })
        monitor.configure(enabled: true, at: 0)
        devices.attach(0, at: 0)
        devices.attach(1, at: 0)
        devices.detach(1)
        #expect(monitor.configure(enabled: true, at: 5))
        #expect(attempts == [0, 1])
        devices.attach(1, at: 6)
        #expect(attempts == [0, 1, 1])
        granted = false
        #expect(!monitor.configure(enabled: true, at: 8))
        #expect(closed == [0] && monitor.status == .permissionRequired)
        granted = true
        monitor.configure(enabled: true, at: 10)
        monitor.configure(enabled: true, at: 20)
        #expect(monitor.status == .noMouse && attempts == [0, 1, 1])
    }

    @Test func onlyExternalPointingDevicesCanSupplyMovement() {
        func accepts(_ name: String?, builtIn: Bool = false, touchPad: Bool = false,
                     vendor: Int? = nil, product: Int? = nil, transport: String? = nil) -> Bool {
            Monitor.accepts(builtIn: builtIn, touchPad: touchPad, vendor: vendor, product: product,
                            name: name, transport: transport)
        }
        #expect(accepts("Mouse", transport: "USB"))
        #expect(accepts("Magic Mouse", transport: "Bluetooth"))
        #expect(!accepts(nil, builtIn: true))
        #expect(!accepts("Composite", touchPad: true))
        #expect(!accepts("Magic Trackpad"))
        #expect(!accepts("Karabiner DriverKit VirtualHIDPointing"))
        #expect(!accepts(nil, vendor: 5824, product: 10202))
        #expect(!accepts(nil, transport: "Virtual"))
    }

    @Test func onlyNonzeroRelativeAxesReachTheClock() {
        let received = OSAllocatedUnfairLock(initialState: [DispatchTime]())
        let stream = Monitor.Stream { time in received.withLock { $0.append(time) } }
        func unexpected() -> Int { Issue.record("Read an unrelated input value"); return 1 }
        stream.receive(page: 7, usage: 0x30, relative: true, value: unexpected()) // keyboard
        stream.receive(page: 9, usage: 8, relative: true, value: unexpected()) // side button
        stream.receive(page: 1, usage: 0x38, relative: true, value: unexpected()) // wheel
        stream.receive(page: 1, usage: 0x30, relative: false, value: unexpected())
        stream.receive(page: 1, usage: 0x30, relative: true, value: 0)
        #expect(received.withLock { $0.isEmpty })
        stream.receive(page: 1, usage: 0x30, relative: true, value: 1)
        stream.receive(page: 1, usage: 0x31, relative: true, value: -1)
        stream.stop()
        stream.receive(page: 1, usage: 0x30, relative: true, value: unexpected())
        #expect(received.withLock { $0.count == 2 && $0[0] <= $0[1] })
    }
}
