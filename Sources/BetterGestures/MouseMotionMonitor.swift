import Foundation
import IOKit.hid
import IOKit.hidsystem
import Synchronization

/// Local mouse coordinates stop changing when Universal Control forwards
/// motion. Only the time of a nonzero relative X/Y sample leaves this object.
@MainActor
final class MouseMotionMonitor {
    enum Status { case disabled, permissionRequired, noMouse, unavailable, unsupported, ready }
    typealias Moved = @Sendable (DispatchTime) -> Void

    /// Device discovery is separate from opening a mouse. This also lets the
    /// tests exercise permission changes without touching user devices.
    @MainActor protocol Session: AnyObject {
        var status: Status { get }
        func retryFailedDevices(at now: TimeInterval)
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
    func configure(enabled: Bool, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard enabled, access() else {
            session?.stop()
            session = nil
            inactive = enabled ? .permissionRequired : .disabled
            return false
        }
        if let session { session.retryFailedDevices(at: now) }
        else { session = start() }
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

    enum OpenError: Error {
        case unavailable, unsupported, permissionRequired

        init?(_ result: IOReturn) {
            switch result {
            case kIOReturnSuccess: return nil
            case kIOReturnUnsupported, kIOReturnUnsupportedMode: self = .unsupported
            case kIOReturnNotPermitted, kIOReturnNotPrivileged: self = .permissionRequired
            default: self = .unavailable
            }
        }
    }

    /// The app's status poll drives only failed opens. A healthy stream stays
    /// attached until removal, and each new attachment gets a fresh retry delay.
    @MainActor final class DeviceStreams<Device: Hashable>: Session {
        private let open: (Device) -> Result<Stream, OpenError>
        private let close: (Device) -> Void
        private var streams = [Device: Stream]()
        private var failures = [Device: (reason: OpenError, retry: RetryDelay)]()

        init(open: @escaping (Device) -> Result<Stream, OpenError>, close: @escaping (Device) -> Void) {
            self.open = open
            self.close = close
        }

        var status: Status {
            if failures.values.contains(where: { $0.reason == .permissionRequired }) { return .permissionRequired }
            if failures.values.contains(where: { $0.reason == .unavailable }) { return .unavailable }
            if !failures.isEmpty { return .unsupported }
            return streams.isEmpty ? .noMouse : .ready
        }

        func attach(_ device: Device, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            guard streams[device] == nil, failures[device] == nil else { return }
            connect(device, retry: RetryDelay(), at: now)
        }

        func retryFailedDevices(at now: TimeInterval) {
            for (device, failure) in failures where failure.reason == .unavailable && failure.retry.isDue(at: now) {
                connect(device, retry: failure.retry, at: now)
            }
        }

        private func connect(_ device: Device, retry: RetryDelay, at now: TimeInterval) {
            switch open(device) {
            case .success(let stream):
                failures[device] = nil
                streams[device] = stream
            case .failure(let reason):
                var next = retry
                if reason == .unavailable { next.failed(at: now) }
                failures[device] = (reason, next)
            }
        }

        func detach(_ device: Device) {
            failures[device] = nil
            guard let stream = streams.removeValue(forKey: device) else { return }
            stream.stop()
            close(device)
        }

        func stop() {
            for device in streams.keys { detach(device) }
            failures.removeAll()
        }
    }

    @MainActor
    private final class Devices: Session {
        private let manager = IOHIDManagerCreate(nil, IOHIDManagerOptions.independentDevices.rawValue)
        private let streams: DeviceStreams<IOHIDDevice>
        var status: Status { streams.status }
        func retryFailedDevices(at now: TimeInterval) { streams.retryFailedDevices(at: now) }

        private static let requiredAxes = [kHIDUsage_GD_X, kHIDUsage_GD_Y]
        private static let axes = requiredAxes.map {
            [kIOHIDElementUsagePageKey: kHIDPage_GenericDesktop, kIOHIDElementUsageKey: $0]
        }

        init(moved: @escaping Moved) {
            let queue = DispatchQueue(label: "dev.ozberk.BetterGestures.mouse-motion", qos: .userInteractive)
            streams = DeviceStreams(open: { Self.open($0, queue: queue, moved: moved) }, close: { device in
                IOHIDDeviceClose(device, 0)
                IOHIDDeviceCancel(device)
            })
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
                MainActor.assumeIsolated { Unmanaged<Devices>.fromOpaque(raw).takeUnretainedValue().streams.detach(device) }
            }, context)
            IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            for device in IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? [] { attach(device) }
        }

        private func attach(_ device: IOHIDDevice) {
            func property(_ key: String) -> AnyObject? { IOHIDDeviceGetProperty(device, key as CFString) }
            guard MouseMotionMonitor.accepts(
                builtIn: (property(kIOHIDBuiltInKey) as? NSNumber)?.boolValue == true,
                touchPad: IOHIDDeviceConformsTo(device, UInt32(kHIDPage_Digitizer), UInt32(kHIDUsage_Dig_TouchPad)),
                vendor: property(kIOHIDVendorIDKey) as? Int, product: property(kIOHIDProductIDKey) as? Int,
                name: property(kIOHIDProductKey) as? String, transport: property(kIOHIDTransportKey) as? String)
            else { return }
            streams.attach(device)
        }

        private static func open(_ device: IOHIDDevice, queue: DispatchQueue, moved: @escaping Moved)
            -> Result<Stream, OpenError> {
            // A failed descriptor read is retryable. A complete descriptor
            // without both relative axes will not change until reattachment.
            guard let elements = IOHIDDeviceCopyMatchingElements(device, nil, 0) as? [IOHIDElement] else {
                return .failure(.unavailable)
            }
            guard requiredAxes.allSatisfy({ axis in
                elements.contains { IOHIDElementGetUsagePage($0) == kHIDPage_GenericDesktop &&
                    IOHIDElementGetUsage($0) == axis && IOHIDElementIsRelative($0) }
            }) else { return .failure(.unsupported) }
            guard MouseMotionMonitor.permitted() else { return .failure(.permissionRequired) }
            if let error = OpenError(IOHIDDeviceOpen(device, 0)) { return .failure(error) }
            let stream = Stream(moved: moved)
            IOHIDDeviceSetInputValueMatchingMultiple(device, Self.axes as CFArray)
            IOHIDDeviceRegisterInputValueCallback(device, Stream.input, Unmanaged.passUnretained(stream).toOpaque())
            IOHIDDeviceSetDispatchQueue(device, queue)
            Self.retainUntilCancellation(device, stream)
            IOHIDDeviceActivate(device)
            return .success(stream)
        }

        // The HID queue invokes this block after its last input callback.
        // Construct it outside MainActor, just like the C input callback.
        nonisolated private static func retainUntilCancellation(_ device: IOHIDDevice, _ stream: Stream) {
            IOHIDDeviceSetCancelHandler(device) { withExtendedLifetime((device, stream)) {} }
        }

        func stop() {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
            streams.stop()
        }
    }
}
