import CoreGraphics
import Dispatch
import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

struct HoverFocusTests {
    private func withPreferences(_ test: (UserDefaults) throws -> Void) throws {
        let name = "BetterGesturesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try test(defaults)
    }

    @Test func hoverDefaultsOffAndEverySliderPositionRoundTrips() throws {
        try withPreferences { defaults in
            defaults.set(true, forKey: "focusOnAppExpose")
            defaults.set(true, forKey: "focusOnMissionControl")
            defaults.set(false, forKey: "restoreFocusAfterClose")
            var preference = HoverFocusPreferences(defaults: defaults)
            #expect(!preference.enabled && preference.delay == 0.05)
            #expect(defaults.object(forKey: "hoverFocusEnabled") == nil)
            #expect(defaults.object(forKey: "hoverFocusDelay") == nil)
            for i in 1...100 {
                let previous = preference
                preference.enabled = true
                preference.delay = Double(i) * HoverFocusPreferences.step
                preference.saveChanges(from: previous, to: defaults)
                let restored = HoverFocusPreferences(defaults: defaults)
                #expect(restored.enabled && restored.hundredths == i)
                #expect(restored.delay == Double(i) / 100)
            }
            let previous = preference
            preference.enabled = false
            preference.saveChanges(from: previous, to: defaults)
            #expect(HoverFocusPreferences(defaults: defaults) == preference)
            let overview = OverviewFocusPreferences(defaults: defaults)
            #expect(overview.appExpose && overview.missionControl)
            #expect(!defaults.bool(forKey: "restoreFocusAfterClose"))
        }
    }

    @Test func invalidDelaysAreBoundedAndQuantized() throws {
        try withPreferences { defaults in
            var p = HoverFocusPreferences(defaults: defaults)
            for (seconds, n) in [(0.0, 1), (-1.0, 1), (0.054, 5), (0.056, 6), (2.0, 100),
                                 (Double.nan, 5), (Double.infinity, 5)] {
                p.delay = seconds
                #expect(p.hundredths == n)
            }
        }
    }

    @Test func motionInOneWindowRestartsTheDelayAndAPauseFiresOnlyOnce() {
        var dwell = HoverDwell()
        let start = DispatchTime.now(), delay = DispatchTimeInterval.milliseconds(50)
        let point = CGPoint(x: 411, y: 200)
        #expect(dwell.wake(at: start) == .idle)
        let first = dwell.move(to: CGPoint(x: 410, y: 200), at: start, delay: delay)
        #expect(first)
        let moved = dwell.move(to: point, at: start + .milliseconds(49), delay: delay)
        #expect(moved)
        #expect(dwell.wake(at: start + delay) == .wait(start + .milliseconds(99)))
        let same = dwell.move(to: point, at: start + .milliseconds(90), delay: delay)
        #expect(!same)
        #expect(dwell.wake(at: start + .milliseconds(99)) == .focus(point))
        #expect(dwell.wake(at: start + .seconds(2)) == .idle)
        let still = dwell.move(to: point, at: start + .seconds(3), delay: delay)
        #expect(!still)
        let again = dwell.move(to: .zero, at: start + .seconds(4), delay: delay)
        #expect(again)
        #expect(dwell.wake(at: start + .seconds(5)) == .focus(.zero))
    }

    @Test func continuousMovementAndCancellationCannotFocusAnOldPoint() {
        var dwell = HoverDwell()
        let start = DispatchTime.now()
        for i in 0..<500 {
            let time = start + .milliseconds(i * 8)
            let started = dwell.move(to: CGPoint(x: i, y: 4), at: time, delay: .milliseconds(10))
            #expect(started)
            #expect(dwell.wake(at: time + .milliseconds(9)) == .wait(time + .milliseconds(10)))
        }
        dwell.cancel()
        #expect(dwell.wake(at: start + .seconds(6)) == .idle)
        let resumed = dwell.move(to: .zero, at: start + .seconds(7), delay: .seconds(1))
        #expect(resumed)
        #expect(dwell.wake(at: start + .seconds(8)) == .focus(.zero))
    }

    @Test func hoverKeepsTheFiveMappingsButUsesKeyboardOwnership() throws {
        try withPreferences { defaults in
            let saved: [GestureCore.Gesture: GestureAction] = [
                .threeFingerTap: .commandClick,
                .tipTapLeft: try .init(parsing: "focus+cmd+["),
                .tipTapRight: try .init(parsing: "focus+cmd+]"),
                .twoAnchorTipTapLeft: .focusedShortcut(.commandW),
                .twoAnchorTipTapRight: try .init(parsing: "focus+cmd+t")
            ]
            var prefs = HoverFocusPreferences(defaults: defaults)
            #expect(prefs.effectiveBindings(saved) == saved)
            prefs.enabled = true
            let effective = prefs.effectiveBindings(saved)
            #expect(effective.count == saved.count)
            for (gesture, action) in saved {
                if case .focusedShortcut(let key) = action { #expect(effective[gesture] == .shortcut(key)) }
                else { #expect(effective[gesture] == .commandClick) }
            }
            #expect(effective[.twoAnchorTipTapLeft]?.isPointerClose == false)
            prefs.enabled = false
            #expect(prefs.effectiveBindings(saved) == saved)
            #expect(saved[.twoAnchorTipTapLeft]?.isPointerClose == true)
        }
    }
}
