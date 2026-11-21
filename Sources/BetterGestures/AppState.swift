import AppKit
import GestureCore
import os
import ServiceManagement

@MainActor
@Observable
final class AppState {
    private static let log = Logger(subsystem: DebugLogger.subsystem, category: "app")


    var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: "enabled"); sync() }
    }
    var isDebug: Bool {
        didSet { UserDefaults.standard.set(isDebug, forKey: "debug"); sync() }
    }
    var optimizeThreeFingerDrag: Bool {
        didSet {
            guard optimizeThreeFingerDrag != oldValue else { return }
            UserDefaults.standard.set(optimizeThreeFingerDrag, forKey: Self.dragPreference)
            nativeThreeFingerDragEnabled = Self.readNativeThreeFingerDrag()
            sync()
        }
    }
    private static let dragPreference = "optimizeThreeFingerDrag"
    private(set) var nativeThreeFingerDragEnabled = AppState.readNativeThreeFingerDrag()

    private static func readNativeThreeFingerDrag() -> Bool {
        CFPreferencesGetAppBooleanValue("TrackpadThreeFingerDrag" as CFString,
                                        "com.apple.AppleMultitouchTrackpad" as CFString, nil)
    }
    /// keep listening while the settings window is open (live view, row highlights).
    var isSettingsOpen = false {
        didSet {
            guard isSettingsOpen != oldValue else { return }
            if isSettingsOpen { refreshLoginItemStatus() }
            sync()
        }
    }
    /// no shortcuts are sent while the settings window is in front, gestures only light up.
    var isSettingsKey = false {
        didSet { if isSettingsKey != oldValue { sync() } }
    }

    private var configStore = ConfigStore()
    var hasUsableConfig: Bool { configStore.config != nil }
    private(set) var bindings: [Gesture: GestureAction] = [:]
    private(set) var configWarnings: [String] = []
    private(set) var configError: String?
    private(set) var lastError: String?
    /// Set when the event filter for physical trackpad clicks couldn't be installed.
    private(set) var inputFilterError: String?
    private(set) var isAccessibilityTrusted = Accessibility.isTrusted
    private(set) var loginItemStatus: SMAppService.Status = .notRegistered
    private(set) var devices: [TouchSource.Device] = []
    private var gestureHistory = GestureHistory()
    var history: [TouchPipeline.Event] { gestureHistory.entries }
    var lastRecognized: TouchPipeline.Event? { gestureHistory.lastRecognized }

    @ObservationIgnored private let pipeline = TouchPipeline()
    @ObservationIgnored private lazy var source = TouchSource(prepare: pipeline.prepare,
        beginDrain: pipeline.beginDeviceDrain, reset: pipeline.reset)
    @ObservationIgnored private lazy var inputFilter = InputFilter(handlePress: pipeline.handlePress,
        commitDragRelease: pipeline.commitDragRelease, confirmDragRelease: pipeline.confirmDragRelease,
        claimRedrag: pipeline.claimRedrag, redragStillActive: pipeline.redragStillActive)
    @ObservationIgnored private let logger = DebugLogger()
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var rescanWork: DispatchWorkItem?
    @ObservationIgnored private var deviceRetry = RetryDelay()
    @ObservationIgnored private var filterRetry = RetryDelay()
    @ObservationIgnored private var clickSource = TrackpadClickSource()
    @ObservationIgnored private var frontmostApp = NSWorkspace.shared.frontmostApplication

    init() {
        UserDefaults.standard.register(defaults: ["enabled": true, "debug": false])
        isEnabled = UserDefaults.standard.bool(forKey: "enabled")
        optimizeThreeFingerDrag = UserDefaults.standard.bool(forKey: Self.dragPreference)
        isDebug = UserDefaults.standard.bool(forKey: "debug")
            || ProcessInfo.processInfo.arguments.contains("--debug")
        setvbuf(stdout, nil, _IOLBF, 0)
        pipeline.setDragReleaseHandler { [weak filter = inputFilter] press in filter?.requestDragRelease(press) }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                object: nil, queue: .main) { [weak filter = inputFilter] _ in
            filter?.finishRedragBeforeTermination()
        }

        pipeline.setEventHandler { [weak self] event in
            DispatchQueue.main.async {
                guard let self else { return }
                if event.requestsHapticFeedback {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
                self.gestureHistory.record(event)
            }
        }
        source.observeDeviceChanges { [weak self] in self?.scheduleRescan() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self else { return }
                // Process each activation in order, including a brief trip through an excluded app.
                let wasExcluded = self.isFrontmostExcluded
                self.frontmostApp = activated ?? NSWorkspace.shared.frontmostApplication
                if self.isFrontmostExcluded != wasExcluded {
                    self.sync()
                } else {
                    self.pipeline.updateFrontmostPID(self.frontmostApp?.processIdentifier)
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRescan() }
        }

        reloadConfig()
        if !isAccessibilityTrusted { Accessibility.request() }

        // there's no notification for accessibility changes, a cheap poll is enough.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStatus() }
        }
    }

    // MARK: - mappings and thresholds

    /// Set the gesture action from the UI, or remove it with `nil`.
    func setAction(_ action: GestureAction?, for gesture: Gesture) {
        guard hasUsableConfig else { return }
        configStore.config?.gestures[gesture.rawValue] = action?.text
        saveConfig()
    }

    /// applied live while sliders move; written to the file with `saveConfig()`.
    var tuning: RecognizerTuning {
        get { configStore.config?.tuning ?? RecognizerTuning() }
        set {
            guard let current = configStore.config?.tuning, current != newValue else { return }
            configStore.config?.tuning = newValue
            pipeline.updateTuning(newValue)
        }
    }

    func saveConfig() {
        guard hasUsableConfig else { return }
        do {
            try configStore.save()
            configError = nil
        } catch {
            configError = String(localized: "Config yazılamadı: \(Self.configErrorDetail(error))")
        }
        applyConfig()
    }

    func reloadConfig() {
        do {
            try configStore.reload()
            configError = nil
        } catch {
            configError = String(localized: "Config okunamadı: \(Self.configErrorDetail(error))")
        }
        applyConfig()
        let summary = "\(bindings.count) gestures loaded"
        for line in [summary] + configWarnings + [configError].compactMap({ $0 }) {
            print("[config] \(line)")
            Self.log.notice("\(line, privacy: .public)")
        }
    }

    private static func configErrorDetail(_ error: any Error) -> String {
        if case DecodingError.dataCorrupted(let context) = error, !context.codingPath.isEmpty {
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return "\(path) · \(error.localizedDescription)"
        }
        return error.localizedDescription
    }

    func revealConfig() {
        NSWorkspace.shared.activateFileViewerSelecting([configStore.fileURL])
    }

    func openConfig() {
        NSWorkspace.shared.open(configStore.fileURL)
    }

    private func applyConfig() {
        let resolved = configStore.config?.resolve()
        bindings = resolved?.bindings ?? [:]
        configWarnings = resolved?.warnings.map(\.text) ?? []
        sync()
    }

    // MARK: - permissions and login item

    var launchAtLogin: Bool {
        get { loginItemStatus == .enabled || loginItemStatus == .requiresApproval }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                lastError = nil
            } catch {
                lastError = String(localized: "Girişte başlat: \(error.localizedDescription)")
                Self.log.error("\(self.lastError ?? "", privacy: .public)")
            }
            refreshLoginItemStatus()
        }
    }

    func requestAccessibility() {
        Accessibility.request()
        refreshStatus()
    }

    func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func refreshStatus() {
        let trusted = Accessibility.isTrusted
        let nativeDrag = optimizeThreeFingerDrag ? Self.readNativeThreeFingerDrag() : nativeThreeFingerDragEnabled
        if trusted != isAccessibilityTrusted || nativeDrag != nativeThreeFingerDragEnabled {
            isAccessibilityTrusted = trusted
            nativeThreeFingerDragEnabled = nativeDrag
            sync()  // install the event filter if the permission was just granted
        } else if trusted, isEnabled, hasUsableConfig, !isFrontmostExcluded,
                  !inputFilter.isInstalled, filterRetry.canAttempt {
            syncInputFilter(enabled: true)
        }
        if source.isListening, deviceRetry.isDue {
            if source.hasFailedDevices {
                recordDevices(source.retryFailedDevices())
            } else if devices.isEmpty {
                startListening()
            }
        }
        if source.isListening, clickSource.retry.isDue { refreshClickDevices() }
        if isSettingsOpen { refreshLoginItemStatus() }
    }

    private func refreshLoginItemStatus() {
        let status = SMAppService.mainApp.status
        if status != loginItemStatus { loginItemStatus = status }
    }

    // MARK: - touch source

    func observeLive(_ receive: @escaping LiveFrameDelivery.Receiver) -> (UUID, TouchPipeline.LiveSnapshot) {
        pipeline.observeLive(receive)
    }

    func stopObservingLive(_ token: UUID) { pipeline.stopObservingLive(token) }

    func clearHistory() {
        gestureHistory.clear(through: pipeline.latestEventID())
    }

    private var isFrontmostExcluded: Bool {
        guard let frontmostBundleID = frontmostApp?.bundleIdentifier else { return false }
        return configStore.config?.excludedBundleIDs.contains(frontmostBundleID) == true
    }

    /// pass settings to the touch side and start or stop listening as needed.
    private func sync() {
        let gesturesEnabled = isEnabled && hasUsableConfig && !isFrontmostExcluded
        let strictDrag = gesturesEnabled && isAccessibilityTrusted && optimizeThreeFingerDrag && nativeThreeFingerDragEnabled
        pipeline.apply(.init(enabled: gesturesEnabled, debug: isDebug, previewing: isSettingsKey,
                             bindings: bindings, excludedBundleIDs: configStore.config?.excludedBundleIDs ?? [], tuning: tuning,
                             frontmostPID: frontmostApp?.processIdentifier, accessibilityTrusted: isAccessibilityTrusted,
                             frontmostExcluded: isFrontmostExcluded, optimizeThreeFingerDrag: strictDrag))
        inputFilter.setStrictDragEnabled(strictDrag)
        syncInputFilter(enabled: gesturesEnabled && isAccessibilityTrusted)
        let shouldListen = gesturesEnabled || isDebug || isSettingsOpen
        if shouldListen, !source.isListening {
            startListening()
        } else if !shouldListen, source.isListening {
            source.stop()
            devices = []
            deviceRetry.reset()
            clickSource = TrackpadClickSource()
            inputFilter.setClickDevices([:], generation: pipeline.clickDeviceGeneration)
        }
    }

    private func syncInputFilter(enabled: Bool) {
        if !enabled || inputFilter.isInstalled {
            inputFilterError = nil
            filterRetry.reset()
        } else if let installed = filterRetry.attemptIfDue(inputFilter.install) {
            inputFilterError = installed ? nil : String(localized: "Giriş filtresi başlatılamadı. Yeniden denenecek.")
        }
        inputFilter.setCaptureClicks(enabled)
    }

    private func startListening() {
        clickSource = TrackpadClickSource()
        recordDevices(source.start())
    }

    private func refreshClickDevices() {
        let ids = Set(devices.filter(\.hasUniqueHardwareID).map(\.id))
        let senders = clickSource.deviceMap(listeningTo: ids)
        inputFilter.setClickDevices(senders, generation: pipeline.clickDeviceGeneration)
    }

    private func recordDevices(_ active: [TouchSource.Device]) {
        devices = active
        var surfaces: [UInt64: CGSize] = [:]
        for device in active where device.builtIn && device.hasUniqueHardwareID {
            surfaces[device.id] = CGSize(width: device.width, height: device.height)
        }
        pipeline.setDragSurfaces(surfaces)
        if devices.isEmpty || source.hasFailedDevices { deviceRetry.failed() } else { deviceRetry.reset() }
        refreshClickDevices()
        for d in devices {
            logger.emit(String(format: "[device] %@ %@ family=%d %.0fx%.0fmm", DebugLogger.label(d.id),
                               d.builtIn ? "built-in" : "external", d.familyID, d.width, d.height))
        }
        if devices.isEmpty { logger.emit("[device] no multitouch device found") }
    }

    /// device plugged/unplugged or woke from sleep: rescan. a bluetooth device can show up in iokit
    /// before multitouchsupport is ready for it, hence the short delay.
    private func scheduleRescan() {
        rescanWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.source.isListening else { return }
                self.startListening()
            }
        }
        rescanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }
}

/// The permission poll also drives retries. A healthy component never schedules work.
struct RetryDelay {
    private var delay: TimeInterval = 2
    private var deadline: TimeInterval?

    var isDue: Bool { isDue(at: ProcessInfo.processInfo.systemUptime) }
    var canAttempt: Bool { deadline == nil || isDue }
    func isDue(at now: TimeInterval) -> Bool { deadline.map { now >= $0 } ?? false }
    /// The same deadline governs polling and settings-driven syncs such as repeated slider updates.
    mutating func attemptIfDue(at now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                               _ attempt: () -> Bool) -> Bool? {
        guard deadline == nil || isDue(at: now) else { return nil }
        let succeeded = attempt()
        if succeeded { reset() } else { failed(at: now) }
        return succeeded
    }
    mutating func failed(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        deadline = now + delay
        delay = min(delay * 2, 60)
    }
    mutating func reset() { self = Self() }
}
