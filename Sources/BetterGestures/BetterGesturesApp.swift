import SwiftUI

@main
enum BetterGesturesMain {
    @MainActor static func main() {
        // SwiftUI constructs AppState before applicationDidFinishLaunching.
        // Acquire ownership before constructing *any* scene or input machinery.
        do {
            guard let launch = ListenerLaunch.current else {
                FileHandle.standardError.write(Data("Use the installed app or launch a test copy with --test-candidate.\n".utf8))
                return
            }
            guard let lease = try ListenerLease.acquire(in: launch.directory) else {
                FileHandle.standardError.write(Data("BetterGestures listener lock is already held.\n".utf8))
                return
            }
            guard !ListenerLease.hasExistingListener() else {
                FileHandle.standardError.write(Data("Another BetterGestures listener is already running.\n".utf8))
                return
            }
            withExtendedLifetime(lease) { BetterGesturesApp.main() }
        } catch {
            FileHandle.standardError.write(Data("BetterGestures cannot secure exclusive access: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
}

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
            MenuContent(state: state, hotKeys: appDelegate.hotKeys, openSettings: appDelegate.showSettings)
        } label: {
            Image(nsImage: state.isEnabled && state.hasUsableConfig ? MenuBarIcon.enabled : MenuBarIcon.disabled)
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct MenuContent: View {
    @Bindable var state: AppState
    @ObservedObject var hotKeys: ApplicationHotKeys
    let openSettings: () -> Void

    var body: some View {
        Toggle("Gestures enabled", isOn: $state.isEnabled)
        if let error = state.configError {
            Button { openSettings() } label: { Label(error, systemImage: "exclamationmark.triangle") }
        }
        if !state.isAccessibilityTrusted {
            Button("⚠︎ Accessibility permission required…") { openSettings() }
        }
        if hotKeys.hasRegistrationError || hotKeys.launchError != nil {
            Menu("Application Shortcuts") {
                ForEach(hotKeys.bindings) { binding in
                    if let error = binding.registrationError {
                        Text(verbatim: "\(binding.keys) · \(binding.appName) — \(error)")
                    }
                }
                if let error = hotKeys.launchError { Text(verbatim: error) }
                if hotKeys.hasRegistrationError {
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
}
