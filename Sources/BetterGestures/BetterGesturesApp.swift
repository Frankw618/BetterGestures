import SwiftUI

@main
struct BetterGesturesApp: App {
    @State private var state = AppState()
    @AppStorage(MenuBarPreference.showIconKey) private var showsMenuBarIcon = true
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        let _ = appDelegate.connectSettingsWindow { [openWindow] in
            openWindow(id: SettingsView.windowID)
            NSApp.activate()
        }

        Window("BetterGestures", id: SettingsView.windowID) {
            SettingsView(state: state)
                .environmentObject(appDelegate.hotKeys)
        }
        .defaultSize(width: 880, height: 640)
        .windowResizability(.contentMinSize)
        // starting with `--settings` opens the window (make settings).
        .defaultLaunchBehavior(ProcessInfo.processInfo.arguments.contains("--settings") ? .presented : .suppressed)

        MenuBarExtra(isInserted: $showsMenuBarIcon) {
            MenuContent(state: state, hotKeys: appDelegate.hotKeys)
        } label: {
            Image(nsImage: state.isEnabled && state.hasUsableConfig ? MenuBarIcon.enabled : MenuBarIcon.disabled)
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct MenuContent: View {
    @Bindable var state: AppState
    @ObservedObject var hotKeys: ApplicationHotKeys
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Toggle("Gestures enabled", isOn: $state.isEnabled)
        if let error = state.configError {
            Button { openSettings() } label: { Label(error, systemImage: "exclamationmark.triangle") }
        }
        if !state.isAccessibilityTrusted {
            Button("⚠︎ Accessibility permission required…") { openSettings() }
        }
        if hotKeys.bindings.contains(where: { $0.registrationError != nil }) || hotKeys.launchError != nil {
            Menu("Application Shortcuts") {
                ForEach(hotKeys.bindings) { binding in
                    if let error = binding.registrationError {
                        Text(verbatim: "\(binding.keys) · \(binding.appName) — \(error)")
                    }
                }
                if let error = hotKeys.launchError { Text(verbatim: error) }
                if hotKeys.bindings.contains(where: { $0.registrationError != nil }) {
                    Button("Retry Registration") { hotKeys.registerMissing() }
                }
            }
        }
        if let last = state.lastRecognized {
            Text("Last gesture: \(last.gesture.title)")
        }

        Divider()

        Button("Settings…") { openSettings() }
            .keyboardShortcut(",")

        Divider()

        Button("Quit") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func openSettings() {
        openWindow(id: SettingsView.windowID)
        NSApp.activate()
    }
}
