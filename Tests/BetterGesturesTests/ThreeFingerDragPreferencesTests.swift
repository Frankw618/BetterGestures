import Foundation
import Testing
@testable import BetterGestures

struct ThreeFingerDragPreferencesTests {
    @Test(arguments: [nil, false, true] as [Bool?])
    func existingLocalSettingDoesNotOptIntoSystemChanges(previous: Bool?) throws {
        let suite = "BetterGesturesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        if let previous { defaults.set(previous, forKey: "optimizeThreeFingerDrag") }

        let preferences = ThreeFingerDragPreferences(defaults: defaults)
        #expect(preferences.optimizeOnMac == (previous ?? false))
        #expect(!preferences.pauseForUniversalControl)
        #expect(defaults.object(forKey: "pauseThreeFingerDragForUniversalControl") == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func eachSwitchSurvivesRelaunchWithoutChangingTheOther(local: Bool, pause: Bool) throws {
        let suite = "BetterGesturesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(!local, forKey: "optimizeThreeFingerDrag")
        defaults.set(!pause, forKey: "pauseThreeFingerDragForUniversalControl")
        let original = ThreeFingerDragPreferences(defaults: defaults)

        var editing = original
        editing.optimizeOnMac = local
        editing.saveChanges(from: original, to: defaults)
        let first = ThreeFingerDragPreferences(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(first.optimizeOnMac == local)
        #expect(first.pauseForUniversalControl == !pause)

        editing.pauseForUniversalControl = pause
        editing.saveChanges(from: first, to: defaults)
        let second = ThreeFingerDragPreferences(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(second.optimizeOnMac == local)
        #expect(second.pauseForUniversalControl == pause)
        #expect(second.needsNativeDragState == (local || pause))
    }

    @Test func editingOneOptionLeavesAnAbsentKeyAbsent() throws {
        let suite = "BetterGesturesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = ThreeFingerDragPreferences(defaults: defaults)
        var changed = initial
        changed.pauseForUniversalControl = true
        changed.saveChanges(from: initial, to: defaults)
        #expect(defaults.object(forKey: "optimizeThreeFingerDrag") == nil)
        #expect(defaults.bool(forKey: "pauseThreeFingerDragForUniversalControl"))
    }
}
