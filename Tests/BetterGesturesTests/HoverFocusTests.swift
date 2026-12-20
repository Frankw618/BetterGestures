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

    @Test func hoverPreservesGestureFocusAndBothOverviewDirections() throws {
        let keys = KeyShortcut(modifiers: .command, keyCode: 17)
        let actions: [GestureCore.Gesture: GestureAction] = [
            .threeFingerTap: .commandClick, .tipTapLeft: try .init(parsing: "focus+cmd+["),
            .tipTapRight: try .init(parsing: "focus+cmd+]"), .twoAnchorTipTapLeft: .focusedShortcut(.commandW),
            .twoAnchorTipTapRight: .focusedShortcut(keys)
        ]
        let requests = OSAllocatedUnfairLock(initialState: [OverviewSwipe]())
        let directions = OverviewBindings(appExpose: true, missionControl: true, builtIn: .init(three: false, four: true))
        let active = TouchPipeline.Settings(enabled: true, bindings: actions, overview: directions,
                                            restoreFocusAfterClose: true, hoverEnabled: true)
        let responder = TouchPipeline(sender: .init(prepare: { _,_,_ in { .sent } }, invalidate: {}),
            focusOverview: { swipe, _, _ in
                requests.withLock { $0.append(swipe) }
                return { .sent }
            }, focusAtContact: false, hardwareButtonDown: { _ in false })
        responder.apply(active)
        for sign in [-1.0,1.0] {
            for offset in [0.0, sign * 0.04] {
                let points = (1...4).map { TouchPoint(id: $0, phase: .touching, x: 0.2 * Double($0), y: 0.5 + offset) }
                responder.handle(.init(timestamp: 5 + sign + abs(offset), builtIn: true, touches: points))
            }
            responder.handle(.init(timestamp: 5.2 + sign, builtIn: true, touches: []))
        }
        #expect(requests.withLock { $0.map(\.destination) } == [.appExpose, .missionControl])
    }

    @Test(arguments: [true,false], [true,false])
    func feedbackAndDispatchRespectRowFocusWithOrWithoutHover(hover: Bool, focused: Bool) throws {
        let saved: GestureAction = focused ? .focusedShortcut(.commandW) : .shortcut(.commandW)
        let done = DispatchSemaphore(value: 0)
        let events = OSAllocatedUnfairLock(initialState: [GestureEvent]())
        let pipeline = TouchPipeline(captureAction: { action, _, _ in
            #expect(action == saved)
            return { .sent }
        }, hardwareButtonDown: { _ in false })
        pipeline.setEventHandler { event in
            events.withLock { $0.append(event) }
            if event.outcome != .pending { done.signal() }
        }
        pipeline.apply(.init(enabled: true, bindings: [.tipTapLeft: saved], hoverEnabled: hover))
        let anchor = TouchPoint(id: 1, phase: .touching, x: 0.5, y: 0.5)
        let tap = TouchPoint(id: 2, phase: .touching, x: 0.25, y: 0.5)
        pipeline.handle(.init(timestamp: 1, touches: [anchor]))
        pipeline.handle(.init(timestamp: 1.3, touches: [anchor,tap]))
        pipeline.handle(.init(timestamp: 1.35, touches: [anchor]))
        try #require(done.wait(timeout: .now() + 2) == .success)
        let recognized = events.withLock { $0.filter(\.recognized) }
        #expect(recognized.map(\.outcome) == [.pending, .sent])
        #expect(recognized.map(\.requestsHapticFeedback) == [false, focused])
        #expect(recognized.allSatisfy { $0.action == saved })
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

extension HoverFocusTests {
    private func hoverCheck(_ priority: HoverPriority, until end: DispatchTime = .now() + .seconds(1)) -> DispatchCheck {
        let revision = priority.current
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 10, requiresOriginalForeground: false) {
            priority.current == revision
        }
        return DispatchCheck(context, end)
    }

    @Test(arguments: [GestureAction.focusedShortcut(.commandW), .commandClick, .shortcut(.commandW)])
    func explicitPointerRequestRetiresOlderHoverBeforeCapture(action: GestureAction) throws {
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(1), captureAction: { received, _, _ in
            #expect(received == action)
            return { .sent }
        }, logger: DebugLogger())
        let priority = dispatcher.hoverPriority
        let earlier = hoverCheck(priority)
        let completed = DispatchSemaphore(value: 0)
        dispatcher.setEventHandler { event in
            #expect(event.outcome == .sent)
            completed.signal()
        }
        let event = GestureEvent(id: 1, date: Date(), gesture: .twoAnchorTipTapLeft, action: action,
                                 outcome: .pending, timing: .init(recognition: 0))
        let recognized = DispatchTime.now()
        let capture = dispatcher.reserve(event, action: action, recognizedAt: recognized, excludedBundleIDs: [], debug: false)
        let direct = action == .shortcut(.commandW)
        #expect(earlier.current() == direct)
        let olderMotion = recognized.uptimeNanoseconds - 1
        #expect((priority.revision(forMotionAt: olderMotion) != nil) == direct)
        #expect((priority.revision(forMotionAt: recognized.uptimeNanoseconds) != nil) == direct)
        #expect(priority.revision(forMotionAt: recognized.uptimeNanoseconds + 1) == priority.current)
        let overlap = DispatchSemaphore(value: 0)
        let worker = DispatchQueue(label: "test.hover.overlap")
        priority.schedule(hoverCheck(priority).context, on: worker) { _ in overlap.signal() }
        if direct {
            #expect(overlap.wait(timeout: .now() + 1) == .success)
        } else {
            #expect(overlap.wait(timeout: .now() + .milliseconds(10)) == .timedOut)
        }
        capture()
        try #require(completed.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(earlier.current() == direct)
        if !direct {
            #expect(overlap.wait(timeout: .now() + 1) == .success)
            #expect(priority.revision(forMotionAt: olderMotion) == nil)
        }
    }

    @Test func freshHoverGetsItsFullBudgetAfterALongGestureAndStaleRequestsNeverRun() {
        let priority = HoverPriority()
        let worker = DispatchQueue(label: "test.hover.budget")
        let finished = DispatchSemaphore(value: 0)
        let start = DispatchTime.now()
        priority.beginAction(at: start)
        let cancelled = hoverCheck(priority).context
        priority.schedule(cancelled, on: worker) { _ in Issue.record("An older hover survived a second gesture") }
        priority.beginAction(at: start + .nanoseconds(2))
        priority.endAction()
        let moved = OSAllocatedUnfairLock(initialState: false)
        let obsolete = ActionContext(excludedBundleIDs: [], frontmostPID: 10, requiresOriginalForeground: false) {
            moved.withLock { !$0 }
        }
        priority.schedule(obsolete, on: worker) { _ in Issue.record("A superseded point became active") }
        moved.withLock { $0 = true }
        priority.schedule(hoverCheck(priority).context, on: worker) { check in
            #expect(check.deadline >= start + .milliseconds(510))
            #expect(check.current())
            finished.signal()
        }
        #expect(finished.wait(timeout: start + .milliseconds(275)) == .timedOut)
        priority.endAction()
        #expect(finished.wait(timeout: .now() + 1) == .success)
        worker.sync {}
    }

    @Test func lateOverviewReservationCannotReopenAnOlderMotionInterval() {
        let priority = HoverPriority()
        let now = DispatchTime.now()
        priority.beginAction(at: now)
        priority.beginAction(at: now - .milliseconds(1))
        priority.endAction()
        priority.endAction()
        #expect(priority.revision(forMotionAt: 0) == nil)
        #expect(priority.revision(forMotionAt: now.uptimeNanoseconds - 1) == nil)
        #expect(priority.revision(forMotionAt: now.uptimeNanoseconds + 1) == priority.current)
    }

    @Test func overviewOwnsItsDwellEvenWhenItsEntryIsCancelledBeforeExecution() {
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(1), captureAction: { _, _, _ in
            Issue.record("No key is needed to enter an overview")
            return { .cancelled }
        }, logger: DebugLogger())
        let earlier = hoverCheck(dispatcher.hoverPriority)
        let swipe = OverviewSwipe(destination: .appExpose, fingers: 4, builtIn: true)
        let entry = OverviewSwipeTracker.Entry(swipe)
        let reserve = dispatcher.reserveOverview(entry, started: .now(), excluded: []) { _,_,_ in
            Issue.record("The cancelled overview must never capture a new window")
            return nil
        }
        #expect(!earlier.current())
        entry.cancel()
        reserve()
        let resumed = DispatchSemaphore(value: 0)
        let worker = DispatchQueue(label: "test.hover.resume")
        dispatcher.hoverPriority.schedule(hoverCheck(dispatcher.hoverPriority).context, on: worker) { _ in resumed.signal() }
        #expect(resumed.wait(timeout: .now() + 1) == .success)
        #expect(!earlier.current())
    }

    @Test func immediateFocusedCloseUsesItsOwnWindowWhileHoverIsPending() throws {
        let done = DispatchSemaphore(value: 0)
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(1), captureAction: { action, context, _ in
            #expect(action == .focusedShortcut(.commandW))
            #expect(context.returnIsCurrent())
            #expect(context.frontmostPID == 11)
            return { .targetUnavailable }
        }, logger: DebugLogger())
        dispatcher.updateForeground(11)
        let earlier = hoverCheck(dispatcher.hoverPriority)
        dispatcher.setEventHandler { event in
            #expect(event.outcome == .targetUnavailable)
            #expect(!event.sent)
            done.signal()
        }
        let close = GestureAction.focusedShortcut(.commandW)
        let event = GestureEvent(id: 1, date: Date(), gesture: .twoAnchorTipTapLeft, action: close,
                                 outcome: .pending, timing: .init(recognition: 0))
        dispatcher.reserve(event, action: close, recognizedAt: .now(), excludedBundleIDs: [], debug: false)()
        try #require(done.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(!earlier.current())
    }
}
