import Foundation
import Observation

@MainActor protocol TrackpadDeviceSource: AnyObject {
    var isListening: Bool { get }
    var hasFailedDevices: Bool { get }
    func observeDeviceChanges(_ onChange: @escaping @MainActor () -> Void)
    func start() -> [TrackpadDevice]
    func stop()
    func retryFailedDevices() -> [TrackpadDevice]
}

extension TouchSource: TrackpadDeviceSource {}

/// Own the hardware inventory and its retry schedules. AppState alone decides
/// whether gestures, debug logging or a Settings window require a listener.
@MainActor @Observable
final class TrackpadMonitoring {
    typealias Schedule = (@escaping @MainActor @Sendable () -> Void) -> DispatchWorkItem
    private let source: any TrackpadDeviceSource
    private let pipeline: TouchPipeline
    private let publishSenders: ([UInt64: UInt64], UInt64) -> Void
    private let readPaths: () -> [UInt64: [[UInt64]]]?
    private let schedule: Schedule
    private(set) var devices: [TrackpadDevice] = []
    @ObservationIgnored private var pending: DispatchWorkItem?
    @ObservationIgnored private var rescanToken: UInt64 = 0
    @ObservationIgnored private var sleeping = false
    @ObservationIgnored private var requested = false
    @ObservationIgnored private var deviceRetry = RetryDelay()
    @ObservationIgnored private var clicks = TrackpadClickSource()

    init(source: any TrackpadDeviceSource, pipeline: TouchPipeline,
         publishSenders: @escaping ([UInt64: UInt64], UInt64) -> Void,
         readPaths: @escaping () -> [UInt64: [[UInt64]]]? = TrackpadClickSource.registryPaths,
         schedule: @escaping Schedule = { action in
             let item = DispatchWorkItem { MainActor.assumeIsolated { action() } }
             // A Bluetooth service can appear in IOKit before its touch stream is ready.
             DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
             return item
         }) {
        self.source = source
        self.pipeline = pipeline
        self.publishSenders = publishSenders
        self.readPaths = readPaths
        self.schedule = schedule
    }

    func observeDeviceChanges() {
        source.observeDeviceChanges { [weak self] in self?.devicesDidChange() }
    }

    func setListening(_ enabled: Bool, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        requested = enabled
        guard !sleeping else { return }
        guard enabled != source.isListening else { return }
        if enabled { start(at: now); return }
        cancelRescan()
        source.stop() // Drain outstanding captures and advance the pipeline generation first.
        DebugLogger.emit("[device] listener stopped")
        devices = []
        deviceRetry.reset()
        clicks = TrackpadClickSource()
        publishSenders([:], pipeline.clickDeviceGeneration)
    }

    /// Revoke input immediately. Stopping the driver waits for callbacks, so
    /// leave that work to the normal rescan after the machine is awake.
    func willSleep() {
        guard !sleeping else { return }
        sleeping = true
        cancelRescan()
        if source.isListening { pipeline.beginDeviceDrain() }
    }

    func didWake(refreshPolicy: () -> Void) {
        willSleep() // A late or missing sleep notification must not carry work into the next session.
        refreshPolicy()
        sleeping = false
        guard requested else { setListening(false); return }
        deviceRetry.reset()
        start(at: ProcessInfo.processInfo.systemUptime)
        if devices.isEmpty { devicesDidChange() }
    }

    func devicesDidChange() {
        guard !sleeping, source.isListening else { return }
        cancelRescan()
        let token = rescanToken
        pending = schedule { [weak self] in
            guard let self, self.rescanToken == token, self.source.isListening else { return }
            self.pending = nil
            self.start(at: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func cancelRescan() {
        rescanToken &+= 1
        pending?.cancel()
        pending = nil
    }

    func poll(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !sleeping, source.isListening else { return }
        if deviceRetry.isDue(at: now) {
            if source.hasFailedDevices {
                record(source.retryFailedDevices(), at: now)
            } else if devices.isEmpty {
                start(at: now)
            }
        }
        if clicks.retry.isDue(at: now) { refreshClickDevices(at: now) }
    }

    private func start(at now: TimeInterval) {
        cancelRescan()
        clicks = TrackpadClickSource()
        record(source.start(), at: now)
    }

    private func refreshClickDevices(at now: TimeInterval) {
        let ids = Set(devices.filter(\.hasUniqueHardwareID).map(\.id))
        let senders = clicks.deviceMap(listeningTo: ids, at: now, readPaths: readPaths)
        publishSenders(senders, pipeline.clickDeviceGeneration)
    }

    private func record(_ active: [TrackpadDevice], at now: TimeInterval) {
        devices = active
        var surfaces: [UInt64: CGSize] = [:]
        for device in active where device.builtIn && device.hasUniqueHardwareID {
            surfaces[device.id] = CGSize(width: device.width, height: device.height)
        }
        pipeline.setDragSurfaces(surfaces)
        if devices.isEmpty || source.hasFailedDevices { deviceRetry.failed(at: now) } else { deviceRetry.reset() }
        refreshClickDevices(at: now)
        for d in devices {
            DebugLogger.emit(String(format: "[device] %@ %@ family=%d %.0fx%.0fmm", DebugLogger.label(d.id),
                                    d.builtIn ? "built-in" : "external", d.familyID, d.width, d.height))
        }
        if devices.isEmpty { DebugLogger.emit("[device] no multitouch device found") }
    }
}

/// The permission poll also drives retries. A healthy component never schedules work.
struct RetryDelay {
    private var delay: TimeInterval = 2
    private var deadline: TimeInterval?

    func canAttempt(at now: TimeInterval) -> Bool { deadline == nil || isDue(at: now) }
    func isDue(at now: TimeInterval) -> Bool { deadline.map { now >= $0 } ?? false }
    mutating func failed(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        deadline = now + delay
        delay = min(delay * 2, 60)
    }
    mutating func reset() { self = Self() }
}
