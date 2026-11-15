import SwiftUI

@main
struct BetterGesturesApp: App {
    @State private var state = AppState()
    @NSApplicationDelegateAdaptor(ApplicationHotKeys.self) private var hotKeys

    var body: some Scene {
        MenuBarExtra {
            MenuContent(state: state, hotKeys: hotKeys)
        } label: {
            Image(nsImage: state.isEnabled && state.hasUsableConfig ? MenuBarIcon.enabled : MenuBarIcon.disabled)
        }
        .menuBarExtraStyle(.menu)

        Window("BetterGestures", id: SettingsView.windowID) {
            SettingsView(state: state)
                .environmentObject(hotKeys)
        }
        .defaultSize(width: 880, height: 640)
        .windowResizability(.contentMinSize)
        // starting with `--settings` opens the window (make settings).
        .defaultLaunchBehavior(ProcessInfo.processInfo.arguments.contains("--settings") ? .presented : .suppressed)
    }
}

private struct MenuContent: View {
    @Bindable var state: AppState
    @ObservedObject var hotKeys: ApplicationHotKeys
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Toggle("Jestler etkin", isOn: $state.isEnabled)
        if let error = state.configError {
            Button { openSettings() } label: { Label(error, systemImage: "exclamationmark.triangle") }
        }
        if !state.isAccessibilityTrusted {
            Button("⚠︎ Erişilebilirlik izni gerekli…") { openSettings() }
        }
        if hotKeys.bindings.contains(where: { $0.registrationError != nil }) || hotKeys.launchError != nil {
            Menu("Uygulama kısayolları") {
                ForEach(hotKeys.bindings) { binding in
                    if let error = binding.registrationError {
                        Text(verbatim: "\(binding.keys) · \(binding.appName) — \(error)")
                    }
                }
                if let error = hotKeys.launchError { Text(verbatim: error) }
                if hotKeys.bindings.contains(where: { $0.registrationError != nil }) {
                    Button("Yeniden dene") { hotKeys.registerMissing() }
                }
            }
        }
        if let last = state.lastRecognized {
            Text("Son jest: \(last.gesture.title)")
        }

        Divider()

        Button("Ayarlar…") { openSettings() }
            .keyboardShortcut(",")

        Divider()

        Button("Çıkış") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func openSettings() {
        openWindow(id: SettingsView.windowID)
        NSApp.activate()
    }
}
