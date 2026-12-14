import Foundation

struct ThreeFingerDragPreferences: Equatable {
    // Keep the existing preference for local dragging. Changing a system
    // setting during Universal Control is a separate, explicit opt-in.
    private static let localKey = "optimizeThreeFingerDrag"
    private static let remoteKey = "pauseThreeFingerDragForUniversalControl"

    var optimizeOnMac: Bool
    var pauseForUniversalControl: Bool

    init(defaults: UserDefaults) {
        optimizeOnMac = defaults.bool(forKey: Self.localKey)
        pauseForUniversalControl = defaults.bool(forKey: Self.remoteKey)
    }

    var needsNativeDragState: Bool { optimizeOnMac || pauseForUniversalControl }

    func saveChanges(from previous: Self, to defaults: UserDefaults) {
        if optimizeOnMac != previous.optimizeOnMac {
            defaults.set(optimizeOnMac, forKey: Self.localKey)
        }
        if pauseForUniversalControl != previous.pauseForUniversalControl {
            defaults.set(pauseForUniversalControl, forKey: Self.remoteKey)
        }
    }
}
