import ServiceManagement
import SwiftUI

struct GeneralPane: View {
    @Bindable var state: AppState
    @EnvironmentObject private var hotKeys: ApplicationHotKeys
    @AppStorage(MenuBarPreference.showIconKey) private var showsMenuBarIcon = true

    var body: some View {
        Form {
            Section("Status") {
                Toggle("Gestures enabled", isOn: $state.isEnabled)
                    .toggleStyle(.switch)
                Toggle(isOn: Binding(get: { !showsMenuBarIcon }, set: { showsMenuBarIcon = !$0 })) {
                    Text("Hide menu bar icon")
                    Text("To reopen settings, open BetterGestures from the Applications folder.")
                }
                .toggleStyle(.switch)
                .accessibilityLabel("Hide menu bar icon")
                LabeledContent("Accessibility permission") {
                    if state.isAccessibilityTrusted {
                        Label("Granted", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        HStack { AccessibilityButtons(state: state) }
                    }
                }
                LabeledContent("Devices") {
                    VStack(alignment: .trailing, spacing: 2) {
                        if state.devices.isEmpty { Text(verbatim: "—") }
                        ForEach(state.devices) { device in
                            Text(verbatim: "\(device.name) · \(Int(device.width))×\(Int(device.height)) mm")
                        }
                    }
                }
                if let error = state.inputFilterError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }

            Section {
                Toggle(isOn: $state.hoverFocus.enabled) {
                    Text("Focus Follows Mouse")
                    Text("Focus the window after the pointer stops moving. Moving the pointer restarts the delay.")
                }
                .toggleStyle(.switch)
                .accessibilityLabel("Focus Follows Mouse")
                HStack {
                    let delay = String(format: "%.2f s", state.hoverFocus.delay)
                    Text("Focus delay")
                    Slider(value: $state.hoverFocus.delay, in: HoverFocusPreferences.delayRange,
                           step: HoverFocusPreferences.step)
                        .accessibilityLabel("Focus delay")
                        .accessibilityValue(Text(verbatim: delay))
                        .disabled(!state.hoverFocus.enabled)
                    Text(verbatim: delay).monospacedDigit()
                }
            } footer: {
                if state.hoverMonitorUnavailable {
                    Label("Pointer monitoring failed. BetterGestures will retry automatically. Gesture focus is still available.",
                          systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if state.hoverFocus.enabled {
                    Text("Gestures with Focus enabled target the window under the pointer without waiting for this delay on Mac.")
                }
            }

            Section {
                Toggle("App Exposé", isOn: $state.overviewFocus.appExpose)
                Toggle("Mission Control", isOn: $state.overviewFocus.missionControl)
            } header: {
                Text("Focus Window Under Pointer")
            } footer: {
                Text("Uses your gestures from System Settings → Trackpad. With both on, four or five fingers can focus a window on contact, even before a sideways swipe or pinch.")
            }
            .toggleStyle(.switch)

            Section("Window Shortcuts") {
                Toggle(isOn: $state.restoreFocusAfterClose) {
                    Text("Restore focus after ⌘W")
                    Text("Return only if the gesture switched to a different window and closed it. Closing a tab keeps focus in that window.")
                }
                .toggleStyle(.switch)
                .accessibilityLabel("Restore focus after ⌘W")
            }

            Section {
                Toggle(isOn: $state.dragPreferences.optimizeOnMac) {
                    Text("Optimize dragging on Mac")
                    Text("Lift one finger to end a drag on the built-in trackpad. Move all three fingers again to start a new drag.")
                }
                .accessibilityLabel("Optimize three-finger dragging on Mac")
                Toggle(isOn: $state.dragPreferences.pauseForUniversalControl) {
                    Text("Pause during Universal Control")
                    Text("Pause three-finger drag on all Mac trackpads while the pointer is on another device. Restore it when the pointer returns.")
                }
                .accessibilityLabel("Pause three-finger drag during Universal Control")
            } header: {
                Text("Three-Finger Drag")
            } footer: {
                if state.dragPreferences.needsNativeDragState && !state.nativeThreeFingerDragEnabled {
                    Text("Enable three-finger drag in macOS Accessibility settings to use these options.")
                }
            }
            .toggleStyle(.switch)

            Section("Application Shortcuts") {
                ForEach(hotKeys.bindings) { binding in
                    LabeledContent {
                        HStack {
                            Text(verbatim: binding.keys)
                                .font(.system(.body, design: .rounded))
                            if binding.isRegistered {
                                Label("Active", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                            }
                        }
                    } label: {
                        Text(binding.appName)
                        if let error = binding.registrationError {
                            Text(error).font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
                if hotKeys.hasRegistrationError {
                    Button("Retry Registration") { hotKeys.registerMissing() }
                }
                if let error = hotKeys.launchError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }

            Section("Universal Control") {
                LabeledContent("Karabiner virtual keyboard") {
                    if state.managesServices {
                        switch state.keyboardStatus {
                        case .enabled:
                            if state.keyboardReady {
                                Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                            } else {
                                Label("Waiting for keyboard", systemImage: "clock").foregroundStyle(.secondary)
                            }
                            Button("Remove Helper") { state.setKeyboardService(enabled: false) }
                        case .requiresApproval:
                            Button("Open Login Items for Approval") { state.openLoginItemsSettings() }
                            Button("Remove Helper") { state.setKeyboardService(enabled: false) }
                        default:
                            Button("Enable Helper") { state.setKeyboardService(enabled: true) }
                        }
                    } else {
                        Text(state.keyboardReady ? "Connected to installed helper" : "Managed by installed app")
                            .foregroundStyle(.secondary)
                    }
                }
                Text(state.hoverFocus.enabled
                     ? "With the helper enabled, keyboard focus follows the pointer in both directions after the Focus delay. This uses virtual mouse button 8 only if the keyboard is still on the previous device."
                     : "Shortcuts follow the keyboard. With Focus on, a gesture can move keyboard focus to the other device using virtual mouse button 8. If the transfer fails, the shortcut is skipped.")
                    .font(.callout).foregroundStyle(.secondary)
                if state.hoverFocus.enabled && (state.keyboardStatus == .enabled || state.keyboardReady) {
                    switch state.mouseStatus {
                    case .permissionRequired:
                        Text("External mouse movement on another device requires Input Monitoring access.")
                    case .unavailable:
                        Text("An external mouse could not start reporting movement. BetterGestures will retry automatically.")
                    case .unsupported:
                        Text("An external mouse cannot report relative movement for cross-device focus.")
                    default: EmptyView()
                    }
                }
            }

            Section("Startup") {
                if state.managesServices {
                    Toggle("Launch at login", isOn: $state.launchAtLogin)
                        .toggleStyle(.switch)
                    if state.loginItemStatus == .requiresApproval {
                        HStack {
                            Text("Waiting for approval in System Settings").foregroundStyle(.secondary)
                            Spacer()
                            Button("Open Login Items") { state.openLoginItemsSettings() }
                        }
                    }
                } else {
                    Text("Launch at login is managed by the installed app.").foregroundStyle(.secondary)
                }
                if let error = state.lastError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }

            Section {
                LabeledContent("File") {
                    Text(state.configFileURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Reload") { state.reloadConfig() }
                    Button("Show in Finder") { state.revealConfig() }
                    Button("Open in Editor") { state.openConfig() }
                }
                if let error = state.configError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                ForEach(state.configWarnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            } header: {
                Text("Configuration")
            } footer: {
                Text("Gesture mappings and recognition thresholds are saved to this file. If you edit the file manually, click “Reload”.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .background { WindowVisibility { state.isGeneralVisible = $0 } }
        .onDisappear { state.isGeneralVisible = false }
    }
}
