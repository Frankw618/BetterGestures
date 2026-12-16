import Foundation
import GestureCore

/// Persist hundredths as seconds. Never rewrite the saved per-gesture choices
/// when hover temporarily owns pointer focus.
struct HoverFocusPreferences: Equatable, Sendable {
    static let delayRange = 0.01...1.0
    static let step = 0.01
    static let defaultDelay = 0.05
    private static let enabledKey = "hoverFocusEnabled"
    private static let delayKey = "hoverFocusDelay"

    var enabled: Bool
    private(set) var hundredths = 5
    var interval: DispatchTimeInterval { .milliseconds(hundredths * 10) }
    var delay: Double {
        get { Double(hundredths) / 100 }
        set {
            let seconds = newValue.isFinite ? newValue : Self.defaultDelay
            let bounded = min(Self.delayRange.upperBound, max(Self.delayRange.lowerBound, seconds))
            hundredths = Int((bounded * 100).rounded())
        }
    }

    init(defaults: UserDefaults) {
        enabled = defaults.bool(forKey: Self.enabledKey)
        delay = defaults.object(forKey: Self.delayKey) == nil ? Self.defaultDelay : defaults.double(forKey: Self.delayKey)
    }

    func saveChanges(from old: Self, to defaults: UserDefaults) {
        if enabled != old.enabled { defaults.set(enabled, forKey: Self.enabledKey) }
        if delay != old.delay { defaults.set(delay, forKey: Self.delayKey) }
    }

    /// Apply to a fresh snapshot of the saved settings. Keep ordinary keys
    /// distinct from focused bindings that temporarily use keyboard routing.
    func apply(to settings: inout TouchPipeline.Settings) {
        guard enabled else { return }
        settings.overview = .init()
        settings.restoreFocusAfterClose = false
        for (gesture, action) in settings.bindings {
            guard case .focusedShortcut(let key) = action else { continue }
            settings.pausedFocusGestures.insert(gesture)
            settings.bindings[gesture] = .shortcut(key)
        }
    }
}
