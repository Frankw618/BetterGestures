import CoreGraphics
import Dispatch
import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

struct HoverFocusTests {
    @Test func deviceAndWindowUseTheSameClockWithIndependentResetRules() {
        let start = DispatchTime.now()
        let delay = DispatchTimeInterval.milliseconds(90)
        var point = PointerDwell<CGPoint>()
        var device = PointerDwell<Bool>()
        let p = CGPoint(x: 0, y: 100)
        #expect(point.elapsed(at: start) == nil)
        #expect(point.move(to: p, at: start, delay: delay) == device.move(to: false, at: start, delay: delay))
        let moved = start + .milliseconds(30)
        #expect(point.elapsed(at: moved) == 0.03)
        #expect(point.move(to: .zero, at: moved, delay: delay) == moved + delay)
        #expect(point.move(to: p, at: start, delay: delay) == nil)
        #expect(device.move(to: false, at: moved, delay: delay) == nil)
        #expect(point.elapsed(at: start + delay) == 0.06)
        #expect(device.elapsed(at: start + delay) == 0.09)
        #expect(device.wake(at: start + delay) == .focus(false))
        #expect(point.wake(at: start + delay) == .wait(moved + delay))
        #expect(point.wake(at: moved + delay) == .focus(.zero))
        #expect(device.wake(at: moved + delay) == .idle)
        device.cancel()
        #expect(device.elapsed(at: moved + delay) == nil)
    }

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
                #expect(restored.interval == .milliseconds(i * 10))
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
        var dwell = PointerDwell<CGPoint>()
        let start = DispatchTime.now(), delay = DispatchTimeInterval.milliseconds(50)
        let point = CGPoint(x: 411, y: 200)
        #expect(dwell.wake(at: start) == .idle)
        let first = dwell.move(to: CGPoint(x: 410, y: 200), at: start, delay: delay)
        #expect(first != nil)
        let moved = dwell.move(to: point, at: start + .milliseconds(49), delay: delay)
        #expect(moved != nil)
        #expect(dwell.wake(at: start + delay) == .wait(start + .milliseconds(99)))
        let same = dwell.move(to: point, at: start + .milliseconds(90), delay: delay)
        #expect(same == nil)
        #expect(dwell.wake(at: start + .milliseconds(99)) == .focus(point))
        #expect(dwell.wake(at: start + .seconds(2)) == .idle)
        let still = dwell.move(to: point, at: start + .seconds(3), delay: delay)
        #expect(still == nil)
        let again = dwell.move(to: .zero, at: start + .seconds(4), delay: delay)
        #expect(again != nil)
        #expect(dwell.wake(at: start + .seconds(5)) == .focus(.zero))
    }

    @Test func continuousMovementAndCancellationCannotFocusAnOldPoint() {
        var dwell = PointerDwell<CGPoint>()
        let start = DispatchTime.now()
        for i in 0..<500 {
            let time = start + .milliseconds(i * 8)
            let started = dwell.move(to: CGPoint(x: i, y: 4), at: time, delay: .milliseconds(10))
            #expect(started != nil)
            #expect(dwell.wake(at: time + .milliseconds(9)) == .wait(time + .milliseconds(10)))
        }
        dwell.cancel()
        #expect(dwell.wake(at: start + .seconds(6)) == .idle)
        let resumed = dwell.move(to: .zero, at: start + .seconds(7), delay: .seconds(1))
        #expect(resumed != nil)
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
            func snapshot() -> TouchPipeline.Settings {
                var settings = TouchPipeline.Settings(bindings: saved)
                prefs.apply(to: &settings)
                return settings
            }
            #expect(snapshot().bindings == saved)
            prefs.enabled = true
            let effective = snapshot().bindings
            #expect(!snapshot().restoreFocusAfterClose)
            #expect(snapshot().pausedFocusGestures == Set(saved.keys).subtracting([.threeFingerTap]))
            #expect(effective.count == saved.count)
            for (gesture, action) in saved {
                if case .focusedShortcut(let key) = action { #expect(effective[gesture] == .shortcut(key)) }
                else { #expect(effective[gesture] == .commandClick) }
            }
            #expect(effective[.twoAnchorTipTapLeft]?.isPointerClose == false)
            prefs.enabled = false
            #expect(snapshot().bindings == saved)
            #expect(snapshot().restoreFocusAfterClose && snapshot().pausedFocusGestures.isEmpty)
            #expect(saved[.twoAnchorTipTapLeft]?.isPointerClose == true)
        }
    }
}

extension HoverFocusTests {
    @Test(arguments: [true,false], [true,false])
    func feedbackFollowsTheSavedGestureAndDeliveryUsesTheEffectiveRoute(hover: Bool, focused: Bool) throws {
        try withPreferences { defaults in
            var prefs = HoverFocusPreferences(defaults: defaults)
            prefs.enabled = hover
            let saved: GestureAction = focused ? .focusedShortcut(.commandW) : .shortcut(.commandW)
            let effective: GestureAction = hover ? .shortcut(.commandW) : saved
            let done = DispatchSemaphore(value: 0)
            let events = OSAllocatedUnfairLock(initialState: [GestureEvent]())
            let pipeline = TouchPipeline(captureAction: { action, _, _ in
                #expect(action == effective)
                return { .sent }
            }, hardwareButtonDown: { _ in false })
            pipeline.setEventHandler { event in
                events.withLock { $0.append(event) }
                if event.outcome != .pending { done.signal() }
            }
            var settings = TouchPipeline.Settings(enabled: true, bindings: [.tipTapLeft: saved])
            prefs.apply(to: &settings)
            pipeline.apply(settings)
            let anchor = TouchPoint(id: 1, phase: .touching, x: 0.5, y: 0.5)
            let tap = TouchPoint(id: 2, phase: .touching, x: 0.25, y: 0.5)
            pipeline.handle(.init(timestamp: 1, touches: [anchor]))
            pipeline.handle(.init(timestamp: 1.3, touches: [anchor,tap]))
            pipeline.handle(.init(timestamp: 1.35, touches: [anchor]))
            try #require(done.wait(timeout: .now() + 2) == .success)
            let recognized = events.withLock { $0.filter(\.recognized) }
            #expect(recognized.map(\.outcome) == [.pending, .sent])
            #expect(recognized.map(\.requestsHapticFeedback) == [false, focused])
            #expect(recognized.allSatisfy { $0.action == effective })
        }
    }
}

extension HoverFocusTests {
    @Test @MainActor func monitorInstallationRetriesWithoutDuplicateListeners() {
        let focus = OverviewFocus(coordinator: .init(), pointerIsLocal: { false })
        var attempts = 0
        var removals = 0
        let controller = HoverFocusController(focus: focus) { _ in
            attempts += 1
            guard attempts > 2 else { return nil }
            return { removals += 1 }
        }
        func sync(_ time: Double, enabled: Bool = true) -> Bool {
            controller.configure(enabled: enabled, delay: .milliseconds(50), excluded: [], now: time)
        }
        #expect(!sync(10))
        #expect(!sync(11))
        #expect(!sync(12))
        #expect(!sync(15))
        #expect(attempts == 2)
        #expect(sync(16))
        #expect(sync(18))
        #expect(attempts == 3)
        #expect(sync(19, enabled: false))
        #expect(sync(20, enabled: false))
        #expect(removals == 1)
        #expect(sync(21))
        controller.stop()
        #expect(attempts == 4 && removals == 2)
    }
}
