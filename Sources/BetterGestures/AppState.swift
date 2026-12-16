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
    private static let restoreFocusKey = "restoreFocusAfterClose"
    var restoreFocusAfterClose: Bool {
        didSet {
            guard restoreFocusAfterClose != oldValue else { return }
            UserDefaults.standard.set(restoreFocusAfterClose, forKey: Self.restoreFocusKey)
            sync()
        }
    }
    var overviewFocus = OverviewFocusPreferences(defaults: .standard) {
        didSet {
            guard overviewFocus != oldValue else { return }
            overviewFocus.saveChanges(from: oldValue, to: .standard)
            refreshOverviewBindings()
        }
    }
    var hoverFocus = HoverFocusPreferences(defaults: .standard) {
        didSet {
            guard hoverFocus != oldValue else { return }
            hoverFocus.saveChanges(from: oldValue, to: .standard)
            if hoverFocus.enabled != oldValue.enabled {
                sync()
            } else {
                syncHover()
            }
        }
    }
    @ObservationIgnored private let hoverController: HoverFocusController
    @ObservationIgnored private var overviewBindings = OverviewBindings()
    var dragPreferences = ThreeFingerDragPreferences(defaults: .standard) {
        didSet {
            guard dragPreferences != oldValue else { return }
            dragPreferences.saveChanges(from: oldValue, to: .standard)
            if !nativeDrag.managing { nativeThreeFingerDragEnabled = Self.readNativeThreeFingerDrag() }
            sync()
        }
    }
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
    private(set) var hoverMonitorUnavailable = false
    private(set) var isAccessibilityTrusted = Accessibility.isTrusted
    let managesServices = ListenerLaunch.current?.installed == true
    private(set) var loginItemStatus: SMAppService.Status = .notRegistered
    private(set) var keyboardStatus: SMAppService.Status = .notRegistered
    private(set) var keyboardReady = false
    var devices: [TrackpadDevice] { monitoring.devices }
    private var gestureHistory = GestureHistory()
    var history: [GestureEvent] { gestureHistory.entries }
    var lastRecognized: GestureHistory.Recognition? { gestureHistory.lastRecognized }

    @ObservationIgnored private let deviceFocus: DeviceFocusMonitor
    @ObservationIgnored private let deviceHover: DeviceHover
    @ObservationIgnored private let mouseMotion: MouseMotionMonitor
    private(set) var mouseStatus: MouseMotionMonitor.Status = .disabled
    @ObservationIgnored private let nativeDrag: NativeDragController
    @ObservationIgnored private var sleeping = false
    @ObservationIgnored private var otherLaunches: NSKeyValueObservation?
    @ObservationIgnored private var legacyPeers: Set<pid_t> = []
    @ObservationIgnored private let keyboardConnection: KeyboardConnection
    @ObservationIgnored private let pipeline: TouchPipeline
    @ObservationIgnored private lazy var inputFilter = InputFilter(handlePress: pipeline.handlePress,
        observeButtons: pipeline.observeButtons,
        commitDragRelease: pipeline.commitDragRelease, confirmDragRelease: pipeline.confirmDragRelease,
        claimRedrag: pipeline.claimRedrag, redragStillActive: pipeline.redragStillActive,
        dragPointerIsLocal: deviceFocus.pointerIsLocal)
    @ObservationIgnored private lazy var monitoring = TrackpadMonitoring(
        source: TouchSource(prepare: { [pipeline, deviceHover] frame in
            pipeline.prepare(frame) { deviceHover.track($0) }
        }, beginDrain: pipeline.beginDeviceDrain, reset: { [pipeline, deviceHover] in
            deviceHover.resetTracking()
            pipeline.reset()
        }),
        pipeline: pipeline, publishSenders: inputFilter.setClickDevices)
    @ObservationIgnored private var frontmostApp = NSWorkspace.shared.frontmostApplication

    static func launchSettings(defaults: UserDefaults, arguments: [String]) -> TouchPipeline.Settings {
        defaults.register(defaults: ["enabled": true, restoreFocusKey: true])
        // Raw logging belongs only to this process, even if an earlier build saved a preference.
        return .init(enabled: defaults.bool(forKey: "enabled"), debug: arguments.dropFirst().contains("--debug"),
                     restoreFocusAfterClose: defaults.bool(forKey: restoreFocusKey))
    }

    init() {
        let monitor = DeviceFocusMonitor()
        deviceFocus = monitor
        nativeDrag = NativeDragController(currentFocus: monitor.current)
        let connection = KeyboardConnection()
        keyboardConnection = connection
        let handoff = DeviceHover(read: monitor.current, request: connection.focusPointer, cancel: connection.cancelFocus)
        deviceHover = handoff
        mouseMotion = MouseMotionMonitor(moved: handoff.physicalPointerMoved)
        let keyboard = UniversalKeyboard(focus: monitor.current, send: connection.send, cancel: connection.cancel,
                                         hover: handoff)
        let coordinator = CloseWindowCoordinator()
        let overview = OverviewFocus(coordinator: coordinator, pointerIsLocal: monitor.pointerIsLocal)
        let pipeline = TouchPipeline(sender: keyboard.route(ShortcutSender(router: ShortcutRouter(coordinator: coordinator))),
                                     focusOverview: overview.capture, preflightOverview: overview.preflight,
                                     pressedMouseButtons: { NSEvent.pressedMouseButtons })
        self.pipeline = pipeline
        let priority = pipeline.hoverPriority
        hoverController = HoverFocusController(focus: overview, deviceHover: handoff, priority: priority)
        let initial = Self.launchSettings(defaults: .standard, arguments: ProcessInfo.processInfo.arguments)
        isEnabled = initial.enabled
        isDebug = initial.debug
        restoreFocusAfterClose = initial.restoreFocusAfterClose
        setvbuf(stdout, nil, _IOLBF, 0)
        pipeline.setDragPolicyHandler { [weak filter = inputFilter] enabled in filter?.setStrictDragEnabled(enabled) }
        pipeline.setDragReleaseHandler { [weak filter = inputFilter] press in filter?.requestDragRelease(press) }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                object: nil, queue: .main) { [weak filter = inputFilter, weak connection, weak nativeDrag, weak self] _ in
            MainActor.assumeIsolated { self?.stopHover(); nativeDrag?.shutdown() }
            filter?.finishRedragBeforeTermination()
            connection?.stop()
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
        // The vertical swipe notifications can arrive before the matching Dock
        // preference. The existing status timer also covers Dock-only changes.
        for name in ["3FVertSwipeDidChangeNotification", "4FVertSwipeDidChangeNotification",
                     "com.apple.IOTrackpadPropertyDidChangeNotification"] {
            DistributedNotificationCenter.default().addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshOverviewBindings() }
            }
        }
        overviewBindings = overviewFocus.bindings()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak hoverController] _ in
            MainActor.assumeIsolated { hoverController?.cancel() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self else { return }
                // Process each activation in order, including a brief trip through an excluded app.
                self.hoverController.foregroundChanged()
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
            MainActor.assumeIsolated {
                guard let self else { return }
                self.suspendInput()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // A wake can arrive without the corresponding sleep notification.
                self.suspendInput()
                self.monitoring.didWake {
                    self.deviceFocus.refresh()
                    self.sleeping = false
                    self.frontmostApp = NSWorkspace.shared.frontmostApplication
                    self.inputFilter.resetInstallationBackoff()
                    self.refreshStatus(afterWake: true)
                }
            }
        }

        connection.observeReadiness { [weak self] ready in
            DispatchQueue.main.async { self?.keyboardReady = ready }
        }
        if managesServices {
            // Refresh from the installed path even when Settings stays closed.
            if ProcessInfo.processInfo.arguments.contains("--register-universal-keyboard") {
                setKeyboardService(enabled: true)
            }
            refreshLoginItemStatus()
        } else {
            // An isolated test can talk to the already approved helper, but must
            // never ask Service Management about either registration.
            keyboardConnection.start()
        }
        nativeDrag.didRestoreWhileInactive = { [weak self] in self?.refreshStatus() }
        deviceFocus.observe(pipeline: pipeline, hover: handoff) { [weak self, weak handoff] change in
            // A wake-time status refresh updates device state but cannot
            // masquerade as movement after the main queue re-enables Hover.
            let returned = change.resumesLocalHover(enabled: handoff?.enabled == true)
            let revision = priority.current
            // Deliver both edges of a quick return in the monitor's order.
            DispatchQueue.main.async {
                guard let self else { return }
                let remote = change.current?.pointerIsRemote
                self.syncNativeDrag(focus: change.current)
                if remote != false { self.hoverController.cancel() }
                self.syncHover()
                if returned && !self.sleeping { self.hoverController.pointerReturned(revision: revision) }
            }
        }
        // The runningApplications observer also includes accessory apps.
        otherLaunches = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
            DispatchQueue.main.async { self?.checkLegacyListeners() }
        }
        checkLegacyListeners()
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
        let summary = "\(activeBindings.count) gestures loaded"
        print("[config] \(summary)\n[config] \(inactiveBindings.count) gestures paused")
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
            guard managesServices else { return }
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

    func setKeyboardService(enabled: Bool) {
        guard let service = KeyboardConnection.service else { return }
        do {
            if enabled {
                if service.status != .enabled && service.status != .requiresApproval { try service.register() }
            } else {
                keyboardConnection.stop()
                try service.unregister()
            }
            lastError = nil
        } catch {
            if enabled && service.status == .requiresApproval {
                lastError = nil
            } else {
                lastError = "Universal Control: \(error.localizedDescription)"
                KeyboardConnection.log.error("Registration failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        refreshKeyboardService(force: true)
        KeyboardConnection.log.notice("Keyboard service status \(self.keyboardStatus.rawValue)")
    }

    private func refreshKeyboardService(force: Bool = false) {
        guard let status = KeyboardConnection.service?.status else { return }
        guard force || keyboardStatus != status else { return }
        keyboardStatus = status
        if status == .enabled { keyboardConnection.start() }
        else { keyboardConnection.stop() }
        syncHover()
    }

    private func refreshStatus(afterWake: Bool = false) {
        if !sleeping { deviceFocus.poll() }
        refreshOverviewBindings()
        let trusted = Accessibility.isTrusted
        let needsNativeDragState = dragPreferences.needsNativeDragState ||
            !Gesture.threeAnchorTipTaps.isDisjoint(with: activeBindings.keys)
        let nativeEnabled = needsNativeDragState && !nativeDrag.managing
            ? Self.readNativeThreeFingerDrag() : nativeThreeFingerDragEnabled
        if afterWake || trusted != isAccessibilityTrusted || nativeEnabled != nativeThreeFingerDragEnabled {
            isAccessibilityTrusted = trusted
            nativeThreeFingerDragEnabled = nativeEnabled
            sync()  // install the event filter if the permission was just granted
        } else if inputFilter.needsInstallation {
            syncInputFilter(enabled: true)
        }
        monitoring.poll()
        // A one-off ownership read can fail during a settings change without
        // producing a notification. Reconcile enabled features on the same
        // status tick. Healthy monitors keep the current dwell and its timer.
        if hoverFocus.enabled { syncHover() }
        if dragPreferences.pauseForUniversalControl { syncNativeDrag() }
        if isGeneralVisible || keyboardStatus == .requiresApproval || afterWake { refreshLoginItemStatus() }
        if afterWake { keyboardConnection.refreshAfterWake() }
    }

    private func refreshOverviewBindings() {
        let updated = overviewFocus.bindings()
        guard updated != overviewBindings else { return }
        overviewBindings = updated
        pipeline.updateOverviewBindings(updated)
    }

    private func refreshLoginItemStatus() {
        // Even a status read can rebind a shared login item to the caller.
        guard managesServices else { return }
        let status = SMAppService.mainApp.status
        if status != loginItemStatus { loginItemStatus = status }
        refreshKeyboardService()
        if isGeneralVisible && keyboardStatus == .enabled { keyboardConnection.refreshWhileVisible() }
    }

    // MARK: - touch source

    private func suspendInput() {
        guard !sleeping else { return }
        sleeping = true
        stopHover()
        syncNativeDrag()
        monitoring.willSleep()
    }

    private func syncNativeDrag() { syncNativeDrag(focus: deviceFocus.current()) }

    private func syncNativeDrag(focus: DeviceFocus?) {
        nativeDrag.update(enabled: inputActive &&
                          dragPreferences.pauseForUniversalControl && nativeThreeFingerDragEnabled, focus: focus)
    }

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

    private func checkLegacyListeners() {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: KeyboardBridge.application)
            .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
        guard !apps.isEmpty || !legacyPeers.isEmpty else { return }
        let legacy = apps.filter { legacyPeers.contains($0.processIdentifier) || ListenerLease.signedLegacyCopy($0) }
        let ids = Set(legacy.map(\.processIdentifier))
        guard legacyPeers != ids else { return }
        let previous = legacyPeers
        legacyPeers = ids
        // Cancel queued actions and suspend capture until the old listener
        // actually exits, even if it refuses the quit request.
        sync()
        for app in legacy where !previous.contains(app.processIdentifier) { _ = app.terminate() }
        if ids.isEmpty { refreshLoginItemStatus() }
    }

    private var gesturesEnabled: Bool { isEnabled && hasUsableConfig && legacyPeers.isEmpty }
    private var inputActive: Bool { gesturesEnabled && isAccessibilityTrusted && !sleeping }

    private func stopHover() {
        deviceHover.configure(enabled: false, delay: .never)
        mouseMotion.configure(enabled: false)
        hoverController.stop()
    }

    private func syncHover() {
        let enabled = hoverFocus.enabled && inputActive && !isFrontmostExcluded
        let delay = hoverFocus.interval
        deviceHover.configure(enabled: enabled, delay: delay)
        mouseMotion.configure(enabled: enabled)
        if mouseStatus != mouseMotion.status {
            mouseStatus = mouseMotion.status
            Self.log.notice("Hover mouse motion: \(String(describing: self.mouseStatus), privacy: .public)")
        }
        let local = enabled && deviceFocus.pointerIsLocal()
        let failed = !hoverController.configure(enabled: local, delay: delay,
                                                 excluded: editor.excludedBundleIDs)
        if hoverMonitorUnavailable != failed { hoverMonitorUnavailable = failed }
    }

    /// Pass the same effective click and drag policy to the recognizer and the event filter.
    private func sync() {
        let settings = TouchPipeline.Settings(
            enabled: gesturesEnabled, debug: isDebug, previewing: isSettingsKey,
            bindings: activeBindings, excludedBundleIDs: editor.excludedBundleIDs, tuning: tuning,
            frontmostPID: frontmostApp?.processIdentifier, accessibilityTrusted: isAccessibilityTrusted,
            frontmostExcluded: isFrontmostExcluded,
            optimizeThreeFingerDrag: dragPreferences.optimizeOnMac && nativeThreeFingerDragEnabled,
            nativeThreeFingerDragEnabled: nativeThreeFingerDragEnabled, overview: overviewBindings,
            restoreFocusAfterClose: restoreFocusAfterClose, hoverEnabled: hoverFocus.enabled)
        pipeline.apply(settings)
        syncHover()
        let hasFocusedShortcut = settings.bindings.values.contains { action in
            if case .focusedShortcut = action { return true }
            return false
        }
        keyboardConnection.setHandoffEnabled(settings.enabled && isAccessibilityTrusted &&
                                               (hoverFocus.enabled || hasFocusedShortcut))
        syncNativeDrag()
        syncInputFilter(enabled: settings.capturesClicks)
        monitoring.setListening(legacyPeers.isEmpty && (settings.needsTouchFrames || isSettingsOpen))
    }

    private func syncInputFilter(enabled: Bool) {
        inputFilter.syncCapture(enabled) { [weak self] failed in
            self?.inputFilterError = failed ? "The input filter could not start. It will retry automatically." : nil
        }
    }
}
