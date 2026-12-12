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
    private let isDebug: Bool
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
            sync()
        }
    }
    /// no shortcuts are sent while the settings window is in front, gestures only light up.
    var isSettingsKey = false {
        didSet {
            guard isSettingsKey != oldValue else { return }
            if isSettingsKey && isGeneralVisible { refreshLoginItemStatus() }
            sync()
        }
    }
    @ObservationIgnored var isGeneralVisible = false {
        didSet { if isGeneralVisible && !oldValue { refreshLoginItemStatus() } }
    }

    private var editor = GestureConfigEditor()
    var configFileURL: URL { editor.fileURL }
    var hasUsableConfig: Bool { editor.hasUsableConfig }
    var bindings: [Gesture: GestureAction] { editor.resolved?.configuredBindings ?? [:] }
    private var activeBindings: [Gesture: GestureAction] { editor.resolved?.bindings ?? [:] }
    var inactiveBindings: Set<Gesture> { editor.resolved?.inactiveBindings ?? [] }
    var bindingConflict: (gesture: Gesture, message: String)? { editor.bindingConflict }
    var configWarnings: [String] { editor.resolved?.warnings.map(\.text) ?? [] }
    var configError: String? { editor.errorMessage }
    private(set) var lastError: String?
    /// Set when the event filter for physical trackpad clicks couldn't be installed.
    private(set) var inputFilterError: String?
    private(set) var isAccessibilityTrusted = Accessibility.isTrusted
    private(set) var loginItemStatus: SMAppService.Status = .notRegistered
    var devices: [TrackpadDevice] { monitoring.devices }
    private var gestureHistory = GestureHistory()
    var history: [GestureEvent] { gestureHistory.entries }
    var lastRecognized: GestureHistory.Recognition? { gestureHistory.lastRecognized }

    @ObservationIgnored private let pipeline = TouchPipeline()
    @ObservationIgnored private lazy var inputFilter = InputFilter(handlePress: pipeline.handlePress,
        observeButtons: pipeline.observeButtons,
        commitDragRelease: pipeline.commitDragRelease, confirmDragRelease: pipeline.confirmDragRelease,
        claimRedrag: pipeline.claimRedrag, redragStillActive: pipeline.redragStillActive)
    @ObservationIgnored private lazy var monitoring = TrackpadMonitoring(
        source: TouchSource(prepare: pipeline.prepare, beginDrain: pipeline.beginDeviceDrain, reset: pipeline.reset),
        pipeline: pipeline, publishSenders: inputFilter.setClickDevices)
    @ObservationIgnored private var frontmostApp = NSWorkspace.shared.frontmostApplication

    static func launchSettings(defaults: UserDefaults, arguments: [String]) -> TouchPipeline.Settings {
        defaults.register(defaults: ["enabled": true])
        // Raw logging belongs only to this process, even if an earlier build saved a preference.
        return .init(enabled: defaults.bool(forKey: "enabled"), debug: arguments.dropFirst().contains("--debug"),
                     optimizeThreeFingerDrag: defaults.bool(forKey: dragPreference))
    }

    init() {
        let initial = Self.launchSettings(defaults: .standard, arguments: ProcessInfo.processInfo.arguments)
        isEnabled = initial.enabled
        optimizeThreeFingerDrag = initial.optimizeThreeFingerDrag
        isDebug = initial.debug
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
        monitoring.observeDeviceChanges()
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
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.monitoring.willSleep() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.monitoring.didWake {
                    self.frontmostApp = NSWorkspace.shared.frontmostApplication
                    self.inputFilter.resetInstallationBackoff()
                    self.refreshStatus(afterWake: true)
                }
            }
        }

        reloadConfig()
        if !isAccessibilityTrusted { Accessibility.request() }

        // there's no notification for accessibility changes, a cheap poll is enough.
        let statusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.refreshStatus() }
        }
        statusTimer.tolerance = 0.2
    }

    // MARK: - mappings and thresholds

    /// Set the gesture action from the UI, or remove it with `nil`.
    func setAction(_ action: GestureAction?, for gesture: Gesture) {
        guard hasUsableConfig else { return }
        editor.setAction(action, for: gesture)
        sync()
    }

    /// Applied live while sliders move, written to the file with saveConfig().
    var tuning: RecognizerTuning {
        get { editor.tuning }
        set {
            guard hasUsableConfig, editor.tuning != newValue else { return }
            editor.tuning = newValue
            pipeline.updateTuning(newValue)
        }
    }

    func saveConfig() {
        guard hasUsableConfig else { return }
        editor.save()
        sync()
    }

    func reloadConfig() {
        editor.reload()
        sync()
        let summary = "\(bindings.count) gestures loaded"
        print("[config] \(summary)")
        Self.log.notice("\(summary, privacy: .public)")
        // A parsing error can contain arbitrary text from the user's configuration.
        if let configError {
            Self.log.error("config read failed")
            if isDebug { DebugLogger.emit("[config] " + configError) }
        }
        let warnings = editor.resolved?.warnings.count ?? 0
        if warnings > 0 {
            Self.log.notice("configuration warnings=\(warnings)")
            if isDebug { for warning in configWarnings { DebugLogger.emit("[config] " + warning) } }
        }
    }

    func revealConfig() {
        NSWorkspace.shared.activateFileViewerSelecting([configFileURL])
    }

    func openConfig() {
        NSWorkspace.shared.open(configFileURL)
    }

    // MARK: - permissions and login item

    var launchAtLogin: Bool {
        get { loginItemStatus == .enabled || loginItemStatus == .requiresApproval }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                lastError = nil
            } catch {
                lastError = "Launch at login: \(error.localizedDescription)"
                Self.log.error("login item update failed")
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

    private func refreshStatus(afterWake: Bool = false) {
        let trusted = Accessibility.isTrusted
        let needsNativeDragState = optimizeThreeFingerDrag || !Gesture.threeAnchorTipTaps.isDisjoint(with: activeBindings.keys)
        let nativeDrag = needsNativeDragState ? Self.readNativeThreeFingerDrag() : nativeThreeFingerDragEnabled
        if afterWake || trusted != isAccessibilityTrusted || nativeDrag != nativeThreeFingerDragEnabled {
            isAccessibilityTrusted = trusted
            nativeThreeFingerDragEnabled = nativeDrag
            sync()  // install the event filter if the permission was just granted
        } else if inputFilter.needsInstallation {
            syncInputFilter(enabled: true)
        }
        monitoring.poll()
        if isGeneralVisible { refreshLoginItemStatus() }
    }

    private func refreshLoginItemStatus() {
        let status = SMAppService.mainApp.status
        if status != loginItemStatus { loginItemStatus = status }
    }

    // MARK: - touch source

    func observeLive(_ receive: @escaping LiveFrameDelivery.Receiver) -> (UUID, LiveSnapshot) {
        pipeline.observeLive(receive)
    }

    func stopObservingLive(_ token: UUID) { pipeline.stopObservingLive(token) }

    func clearHistory() {
        gestureHistory.clear(through: pipeline.latestEventID())
    }

    private var isFrontmostExcluded: Bool {
        guard let frontmostBundleID = frontmostApp?.bundleIdentifier else { return false }
        return editor.excludedBundleIDs.contains(frontmostBundleID)
    }

    /// Pass the same effective click and drag policy to the recognizer and the event filter.
    private func sync() {
        let settings = TouchPipeline.Settings(
            enabled: isEnabled && hasUsableConfig, debug: isDebug, previewing: isSettingsKey,
            bindings: activeBindings, excludedBundleIDs: editor.excludedBundleIDs, tuning: tuning,
            frontmostPID: frontmostApp?.processIdentifier, accessibilityTrusted: isAccessibilityTrusted,
            frontmostExcluded: isFrontmostExcluded, optimizeThreeFingerDrag: optimizeThreeFingerDrag && nativeThreeFingerDragEnabled,
            nativeThreeFingerDragEnabled: nativeThreeFingerDragEnabled)
        pipeline.apply(settings)
        inputFilter.setStrictDragEnabled(settings.canOptimizeDrag)
        syncInputFilter(enabled: settings.capturesClicks)
        monitoring.setListening(settings.needsTouchFrames || isSettingsOpen)
    }

    private func syncInputFilter(enabled: Bool) {
        inputFilter.syncCapture(enabled) { [weak self] failed in
            self?.inputFilterError = failed ? "The input filter could not start. It will retry automatically." : nil
        }
    }
}
