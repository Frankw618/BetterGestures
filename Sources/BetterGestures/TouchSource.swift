import Foundation
import GestureCore
import MultitouchBridge

struct TrackpadDevice: Sendable, Identifiable, Equatable {
    var id: UInt64
    var familyID: Int
    var builtIn: Bool
    var hasUniqueHardwareID = true
    /// mm
    var width: Double
    var height: Double

    var name: String { builtIn ? "Built-in trackpad" : "Magic Trackpad" }

    /// Sensor geometry is optional. Keep the Live preview visible when a driver omits it.
    var previewAspectRatio: Double { width > 0 && height > 0 ? width / height : 1.5 }
}

/// passes every frame from every connected trackpad to `handler`.
/// Recognition runs in frame order. Its optional follow-up runs after the next frame can enter.
final class TouchSource: @unchecked Sendable {
    typealias FrameWork = @Sendable () -> Void

    private let prepare: @Sendable (TouchFrame) -> FrameWork?
    private let beginDrain: () -> Void
    private let reset: () -> Void
    private let startDevices: (TouchSource) -> [TrackpadDevice]
    private let stopDevices: () -> Void
    // MultitouchBridge serializes frame preparation (including across devices).
    // The work returned by prepare never reads this slot.
    private var previousFrame: TouchFrame?
    private(set) var isListening = false

    init(prepare: @escaping @Sendable (TouchFrame) -> FrameWork?, beginDrain: @escaping () -> Void,
         reset: @escaping () -> Void,
         startDevices: @escaping (TouchSource) -> [TrackpadDevice] = TouchSource.startHardware,
         stopDevices: @escaping () -> Void = MTBStop) {
        self.prepare = prepare
        self.beginDrain = beginDrain
        self.reset = reset
        self.startDevices = startDevices
        self.stopDevices = stopDevices
    }

    private final class PendingFrame {
        let work: FrameWork
        init(_ work: @escaping FrameWork) { self.work = work }
    }

    /// The bridge owns a single process-lifetime callback only after success.
    @MainActor func observeDeviceChanges(_ onChange: @escaping @MainActor () -> Void) -> Bool {
        let box = Unmanaged.passRetained(ChangeBox(onChange))
        let installed = MTBObserveDeviceChanges({ context in
            let box = Unmanaged<ChangeBox>.fromOpaque(context!).takeUnretainedValue()
            MainActor.assumeIsolated { box.onChange() }
        }, box.toOpaque())
        if !installed { box.release() }
        return installed
    }

    /// call from the main thread. if already listening, rescans the device list.
    @discardableResult
    func start() -> [TrackpadDevice] {
        if isListening { stop() }
        let devices = startDevices(self)
        // An empty scan still needs hotplug notifications to retry.
        isListening = true
        return devices
    }

    func stop() {
        guard isListening else { return }
        beginDrain()
        stopDevices()  // Drains in-flight frame callbacks before their state is cleared.
        previousFrame = nil
        reset()
        isListening = false
    }

    private static func startHardware(_ source: TouchSource) -> [TrackpadDevice] {
        let context = Unmanaged.passUnretained(source).toOpaque()
        MTBStart({ context, deviceID, builtIn, touches, count, timestamp, frame in
            let source = Unmanaged<TouchSource>.fromOpaque(context!).takeUnretainedValue()
            let buffer = UnsafeBufferPointer(start: touches, count: Int(count))
            let next = TouchFrame(
                timestamp: timestamp,
                frameID: Int(frame),
                deviceID: deviceID,
                builtIn: builtIn,
                touches: buffer.map(TouchSource.point), reusingIDsFrom: source.previousFrame
            )
            source.previousFrame = next
            let work = source.prepare(next)
            return work.map { Unmanaged.passRetained(PendingFrame($0)).toOpaque() }
        }, { item in
            guard let item else { return }
            Unmanaged<PendingFrame>.fromOpaque(item).takeRetainedValue().work()
        }, context)
        return hardwareDevices()
    }

    var hasFailedDevices: Bool { MTBFailedDeviceCount() > 0 }

    func retryFailedDevices() -> [TrackpadDevice] {
        MTBRetryFailedDevices()
        return Self.hardwareDevices()
    }

    private static func hardwareDevices() -> [TrackpadDevice] {
        var infos = [MTBDeviceInfo](repeating: MTBDeviceInfo(), count: Int(MTB_MAX_DEVICES))
        let count = Int(MTBGetDevices(&infos, Int32(infos.count)))
        return infos.prefix(count).map {
            TrackpadDevice(id: $0.deviceID, familyID: Int($0.familyID), builtIn: $0.builtIn,
                   hasUniqueHardwareID: $0.hasUniqueHardwareID, width: Double($0.surfaceWidth) / 100, height: Double($0.surfaceHeight) / 100)
        }
    }

    private static func point(_ t: MTBTouch) -> TouchPoint {
        TouchPoint(
            id: Int(t.identifier),
            phase: TouchPoint.Phase(mtState: t.state),
            x: Double(t.x),
            y: Double(t.y),
            vx: Double(t.vx),
            vy: Double(t.vy),
            pressure: Double(t.pressure)
        )
    }

    private final class ChangeBox: @unchecked Sendable {
        let onChange: @MainActor () -> Void
        init(_ onChange: @escaping @MainActor () -> Void) { self.onChange = onChange }
    }
}

private extension TouchPoint.Phase {
    /// MTTouchState: 0 notTracking, 1 startInRange, 2 hoverInRange, 3 makeTouch,
    /// 4 touching, 5 breakTouch, 6 lingerInRange, 7 outOfRange.
    init(mtState: Int32) {
        switch mtState {
        case 1: self = .starting
        case 2: self = .hovering
        case 3: self = .making
        case 4: self = .touching
        case 5: self = .breaking
        case 6: self = .lingering
        case 7: self = .leaving
        default: self = .notTouching
        }
    }
}
