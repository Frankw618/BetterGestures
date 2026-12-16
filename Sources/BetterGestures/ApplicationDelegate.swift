import AppKit
import CoreServices

enum MenuBarPreference {
    static let showIconKey = "showsMenuBarIcon"

    static func shouldPresentSettingsOnLaunch(defaults: UserDefaults, event: NSAppleEventDescriptor?) -> Bool {
        guard defaults.object(forKey: showIconKey) as? Bool == false else { return false }
        let isLoginLaunch = event?.eventID == kAEOpenApplication &&
            event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        return !isLoginLaunch
    }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    let hotKeys = ApplicationHotKeys()
    private var presentSettings: (() -> Void)?
    private var pendingSettingsRequest = false

    /// The Window scene supplies its opener even when its content and the menu item are absent.
    func connectSettingsWindow(_ open: @escaping () -> Void) {
        presentSettings = open
        if pendingSettingsRequest {
            pendingSettingsRequest = false
            DispatchQueue.main.async { open() }
        }
    }

    func showSettings() {
        if let presentSettings {
            presentSettings()
        } else {
            pendingSettingsRequest = true
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        if ListenerLaunch.current?.installed == true &&
            MenuBarPreference.shouldPresentSettingsOnLaunch(defaults: .standard, event: event) {
            showSettings()
        }
        hotKeys.registerMissing()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeys.unregister()
    }
}
