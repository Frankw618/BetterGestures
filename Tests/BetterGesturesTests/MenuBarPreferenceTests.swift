import AppKit
import CoreServices
import Testing
@testable import BetterGestures

struct MenuBarPreferenceTests {
    @Test func manualLaunchOpensSettingsOnlyWhenTheIconIsHidden() throws {
        let suite = "BetterGesturesTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(!MenuBarPreference.shouldPresentSettingsOnLaunch(defaults: defaults, event: nil))
        defaults.set(false, forKey: MenuBarPreference.showIconKey)
        let nextLaunch = try #require(UserDefaults(suiteName: suite))
        #expect(MenuBarPreference.shouldPresentSettingsOnLaunch(defaults: nextLaunch, event: nil))
        defaults.set(true, forKey: MenuBarPreference.showIconKey)
        #expect(!MenuBarPreference.shouldPresentSettingsOnLaunch(defaults: defaults, event: nil))
    }

    @Test func loginLaunchWithHiddenIconStaysInTheBackground() throws {
        let suite = "BetterGesturesTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: MenuBarPreference.showIconKey)
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                           eventID: AEEventID(kAEOpenApplication),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        #expect(MenuBarPreference.shouldPresentSettingsOnLaunch(defaults: defaults, event: event))
        event.setParam(NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
                       forKeyword: AEKeyword(keyAEPropData))
        #expect(!MenuBarPreference.shouldPresentSettingsOnLaunch(defaults: defaults, event: event))
    }
}
