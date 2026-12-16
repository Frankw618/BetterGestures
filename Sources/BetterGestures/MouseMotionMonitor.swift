import Foundation
import IOKit.hid
import IOKit.hidsystem
import Synchronization

/// Local mouse coordinates stop changing when Universal Control forwards
/// motion. Only the time of a nonzero relative X/Y sample leaves this object.
@MainActor
final class MouseMotionMonitor {
    enum Status { case disabled, permissionRequired, noMouse, unavailable, ready }
    typealias Moved = @Sendable (DispatchTime) -> Void

    /// Device discovery is separate from opening a mouse. This also lets the
    /// tests exercise permission changes without touching user devices.
    @MainActor protocol Session: AnyObject {
        var status: Status { get }
        func stop()
    }

    private let access: () -> Bool
    private let start: () -> (any Session)?
    private var session: (any Session)?
    private var inactive: Status = .disabled
    var status: Status { session?.status ?? inactive }

    convenience init(moved: @escaping Moved) {
        self.init(access: Self.permitted, start: { Devices(moved: moved) })
    }

    init(access: @escaping () -> Bool, start: @escaping () -> (any Session)?) {
        self.access = access
        self.start = start
    }

    /// IOHIDDeviceOpen can request access implicitly. Only open when the
    /// user already granted it. This path never calls IOHIDRequestAccess.
    private static func permitted() -> Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    @discardableResult
    func configure(enabled: Bool) -> Bool {
        guard enabled, access() else {
            session?.stop()
            session = nil
            inactive = enabled ? .permissionRequired : .disabled
            return false
        }
        if session == nil { session = start() }
        inactive = .unavailable
        return status == .ready
    }

    isolated deinit { session?.stop() }

    nonisolated static func accepts(builtIn: Bool, touchPad: Bool, vendor: Int?, product: Int?,
                                    name: String?, transport: String?) -> Bool {
        guard !builtIn, !touchPad, transport?.lowercased() != "virtual" else { return false }
        // Karabiner's virtual side button advertises both mouse and pointer.
        if vendor == 0x16c0 && product == 0x27da { return false }
        let name = name?.lowercased() ?? ""
        return !name.contains("trackpad") && !name.contains("karabiner")
    }

    /// Retained until the device's asynchronous cancellation completes.
    final class Stream: Sendable {
        private let active = Atomic(true)
        private let moved: Moved
        init(moved: @escaping Moved) { self.moved = moved }
        func stop() { active.store(false, ordering: .releasing) }

        func receive(page: UInt32, usage: UInt32, relative: Bool, value: @autoclosure () -> Int) {
            guard active.load(ordering: .acquiring), page == kHIDPage_GenericDesktop, relative,
                  usage == kHIDUsage_GD_X || usage == kHIDUsage_GD_Y, value() != 0 else { return }
            moved(.now())
        }

        static let input: IOHIDValueCallback = { context, result, _, value in
            guard result == kIOReturnSuccess, let context else { return }
            let element = IOHIDValueGetElement(value)
            Unmanaged<Stream>.fromOpaque(context).takeUnretainedValue().receive(
                page: IOHIDElementGetUsagePage(element), usage: IOHIDElementGetUsage(element),
                relative: IOHIDElementIsRelative(element), value: IOHIDValueGetIntegerValue(value))
        }
    }

    @MainActor
    private final class Devices: Session {
        private let manager = IOHIDManagerCreate(nil, IOHIDManagerOptions.independentDevices.rawValue)
        private let queue = DispatchQueue(label: "dev.ozberk.BetterGestures.mouse-motion", qos: .userInteractive)
        private let moved: Moved
        private var streams = [IOHIDDevice: Stream]()
        private var unavailable = Set<IOHIDDevice>()
        var status: Status {
            if !unavailable.isEmpty { return .unavailable }
            return streams.isEmpty ? .noMouse : .ready
        }

        private static let axes = [kHIDUsage_GD_X, kHIDUsage_GD_Y].map {
            [kIOHIDElementUsagePageKey: kHIDPage_GenericDesktop, kIOHIDElementUsageKey: $0]
        }

        init(moved: @escaping Moved) {
            self.moved = moved
            let match = [kHIDUsage_GD_Mouse, kHIDUsage_GD_Pointer].map {
                [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: $0]
            }
            IOHIDManagerSetDeviceMatchingMultiple(manager, match as CFArray)
            let context = Unmanaged.passUnretained(self).toOpaque()
            IOHIDManagerRegisterDeviceMatchingCallback(manager, { raw, result, _, device in
                guard let raw, result == kIOReturnSuccess else { return }
                MainActor.assumeIsolated { Unmanaged<Devices>.fromOpaque(raw).takeUnretainedValue().attach(device) }
            }, context)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, { raw, _, _, device in
                guard let raw else { return }
                MainActor.assumeIsolated { Unmanaged<Devices>.fromOpaque(raw).takeUnretainedValue().detach(device) }
            }, context)
            IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            for device in IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? [] { attach(device) }
        }

        private func attach(_ device: IOHIDDevice) {
            guard streams[device] == nil else { return }
            func property(_ key: String) -> AnyObject? { IOHIDDeviceGetProperty(device, key as CFString) }
            guard MouseMotionMonitor.accepts(
                builtIn: (property(kIOHIDBuiltInKey) as? NSNumber)?.boolValue == true,
                touchPad: IOHIDDeviceConformsTo(device, UInt32(kHIDPage_Digitizer), UInt32(kHIDUsage_Dig_TouchPad)),
                vendor: property(kIOHIDVendorIDKey) as? Int, product: property(kIOHIDProductIDKey) as? Int,
                name: property(kIOHIDProductKey) as? String, transport: property(kIOHIDTransportKey) as? String)
            else { return }
            guard Self.axes.allSatisfy({ axis in
                guard let elements = IOHIDDeviceCopyMatchingElements(device, axis as CFDictionary, 0) as? [IOHIDElement]
                else { return false }
                return elements.contains(where: IOHIDElementIsRelative)
            }), MouseMotionMonitor.permitted(), IOHIDDeviceOpen(device, 0) == kIOReturnSuccess else {
                unavailable.insert(device)
                return
            }
            unavailable.remove(device)
            let stream = Stream(moved: moved)
            streams[device] = stream
            IOHIDDeviceSetInputValueMatchingMultiple(device, Self.axes as CFArray)
            IOHIDDeviceRegisterInputValueCallback(device, Stream.input, Unmanaged.passUnretained(stream).toOpaque())
            IOHIDDeviceSetDispatchQueue(device, queue)
            Self.retainUntilCancellation(device, stream)
            IOHIDDeviceActivate(device)
        }

        // The HID queue invokes this block after its last input callback.
        // Construct it outside MainActor, just like the C input callback.
        nonisolated private static func retainUntilCancellation(_ device: IOHIDDevice, _ stream: Stream) {
            IOHIDDeviceSetCancelHandler(device) { withExtendedLifetime((device, stream)) {} }
        }

        private func detach(_ device: IOHIDDevice) {
            unavailable.remove(device)
            guard let stream = streams.removeValue(forKey: device) else { return }
            stream.stop()
            IOHIDDeviceClose(device, 0)
            IOHIDDeviceCancel(device)
        }

        func stop() {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
            for device in streams.keys { detach(device) }
            unavailable.removeAll()
        }
    }
}
