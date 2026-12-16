import Dispatch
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
