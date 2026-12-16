import CoreGraphics
import GestureCore
import Testing
import os
@testable import BetterGestures

struct OptimizedDragPipelineTests {
    private struct Fixture {
        let clock = OSAllocatedUnfairLock(initialState: 0.0)
        let hardwareHeld = OSAllocatedUnfairLock(initialState: true)
        let requests = OSAllocatedUnfairLock(initialState: [TrackpadPress]())
        let pipeline: TouchPipeline
        let press = TrackpadPress(device: 9, button: .left, id: 3, generation: 0, downUptime: 1.016)
        var settings: TouchPipeline.Settings
        var frameNumber = 0

        init(enabled: Bool = true, preview: Bool = false,
             capture: @escaping GestureActionDispatcher.CaptureAction = { _, _, _ in { .sent } }) {
            settings = .init(enabled: true, previewing: preview,
                             bindings: [.twoAnchorTipTapRight: .commandClick, .threeFingerTap: .commandClick],
                             optimizeThreeFingerDrag: enabled)
            pipeline = TouchPipeline(captureAction: capture,
                                     hardwareButtonDown: { [hardwareHeld] _ in hardwareHeld.withLock { $0 } },
                                     uptime: { [clock] in clock.withLock { $0 } })
            pipeline.apply(settings)
            pipeline.setDragSurfaces([9: CGSize(width: 156, height: 96)])
            pipeline.setDragReleaseHandler { [requests] press in requests.withLock { $0.append(press) } }
        }

        mutating func touch(_ ids: [Int], at time: Double, dx: Double = 0) {
            clock.withLock { $0 = time }
            frameNumber += 1
            let points = ids.map { TouchPoint(id: $0, phase: .touching, x: 0.2 + 0.13 * Double($0) + dx, y: 0.5) }
            pipeline.handle(.init(timestamp: time, frameID: frameNumber, deviceID: 9, builtIn: true, touches: points))
        }

        mutating func dragToFirstLift() {
            touch([1, 2, 3], at: 1)
            touch([1, 2, 3], at: 1.008, dx: 0.009)
            touch([1, 2, 3], at: 1.016, dx: 0.022)
            #expect(!pipeline.handlePress(press, .down))
            #expect(!pipeline.handlePress(press, .drag))
            touch([1, 2, 3], at: 1.024, dx: 0.027)
            touch([1, 2], at: 1.032, dx: 0.027)
        }
    }

    @Test(arguments: [false, true]) func onlyANewTipCanFireAfterConfirmedRelease(preview: Bool) {
        var f = Fixture(preview: preview)
        f.dragToFirstLift()
        #expect(f.requests.withLock { $0 } == [f.press])
        #expect(f.pipeline.latestEventID() == 0)
        #expect(f.pipeline.commitDragRelease(f.press) { true })
        #expect(!f.pipeline.commitDragRelease(f.press) { Issue.record("Repeated release"); return true })
        #expect(f.pipeline.liveSnapshot().heldButtons[9] == [.left])
        f.pipeline.confirmDragRelease(f.press)
        #expect(f.pipeline.liveSnapshot().heldButtons.isEmpty)
        #expect(f.pipeline.latestEventID() == 0)
        f.touch([1, 2], at: 1.25, dx: 0.027)
        f.touch([1, 2, 4], at: 1.26, dx: 0.027)
        f.touch([1, 2], at: 1.30, dx: 0.027)
        f.touch([], at: 1.32)
        #expect(f.pipeline.latestEventID() == 1)
    }

    @Test(arguments: [DeviceFocus(), .keyboard, .pointer, [.keyboard, .pointer]], [false, true])
    func pointerLocationControlsOptimizationWithoutChangingThePreference(focus: DeviceFocus, enabled: Bool) {
        var f = Fixture(enabled: enabled)
        let policy = OSAllocatedUnfairLock(initialState: [Bool]())
        f.pipeline.setDragPolicyHandler { enabled in policy.withLock { $0.append(enabled) } }
        let update = DeviceFocusMonitor.observer(for: f.pipeline) { focus }
        update()
        // A later settings refresh must not override a remote pointer.
        f.pipeline.apply(f.settings)
        f.dragToFirstLift()
        let expected = enabled && !focus.contains(.pointer)
        #expect(policy.withLock { $0.last } == expected)
        #expect(f.requests.withLock { $0 } == (expected ? [f.press] : []))
        #expect(f.settings.optimizeThreeFingerDrag == enabled)
        #expect(f.pipeline.latestEventID() == 0)
    }

    @Test func aPointerRoundTripCancelsTheOldReleaseAndRestoresOnlyTheSavedMode() {
        var f = Fixture()
        let focus = OSAllocatedUnfairLock<DeviceFocus?>(initialState: [])
        let update = DeviceFocusMonitor.observer(for: f.pipeline) { focus.withLock { $0 } }
        let policy = OSAllocatedUnfairLock(initialState: [Bool]())
        f.pipeline.setDragPolicyHandler { active in policy.withLock { $0.append(active) } }
        update()
        f.dragToFirstLift()
        #expect(f.requests.withLock { $0 } == [f.press])
        func move(_ next: DeviceFocus?) {
            focus.withLock { $0 = next }
            update()
        }
        move(.pointer)
        move([.keyboard, .pointer])
        move(nil)
        move(.pointer)
        #expect(policy.withLock { $0 } == [true, false])
        move(.keyboard)
        move([])
        #expect(policy.withLock { $0 } == [true, false, true])
        #expect(!f.pipeline.commitDragRelease(f.press) { Issue.record("Stale up after pointer return"); return true })
        move(.pointer)
        f.settings.optimizeThreeFingerDrag = false
        f.pipeline.apply(f.settings)
        move([])
        #expect(policy.withLock { $0 } == [true, false, true, false])
    }

    @Test func changingKeyboardAloneDoesNotCancelALocalDrag() {
        var f = Fixture()
        f.dragToFirstLift()
        f.pipeline.deviceFocusChanged(pointerIsRemote: false)
        #expect(f.pipeline.commitDragRelease(f.press) { true })
    }

    @Test func routingChangesPreserveBothNativeReleaseAndRapidRedrag() {
        let clickAllowed = OSAllocatedUnfairLock(initialState: [Bool]())
        var f = Fixture { _, context, _ in
            let allowed = context.canCommandClick?() == true
            clickAllowed.withLock { $0.append(allowed) }
            return { allowed ? .sent : .targetChanged }
        }
        f.settings.bindings[.twoAnchorTipTapRight] = .shortcut(.commandW)
        f.pipeline.apply(f.settings)
        f.dragToFirstLift()
        f.settings.bindings[.twoAnchorTipTapRight] = .focusedShortcut(.commandW)
        f.pipeline.apply(f.settings)
        #expect(f.pipeline.commitDragRelease(f.press) { true })
        f.pipeline.confirmDragRelease(f.press)
        f.hardwareHeld.withLock { $0 = false }
        f.touch([1, 2, 4], at: 1.25)
        f.touch([1, 2, 4], at: 1.258, dx: 0.004)
        f.touch([1, 2, 4], at: 1.266, dx: 0.012)
        let child = TrackpadPress(device: 9, button: .left, id: 11, generation: 0,
                                  downUptime: 1.266, eventUptime: 1.266)
        #expect(f.pipeline.claimRedrag(f.press, child))
        f.settings.hoverEnabled = true
        f.pipeline.apply(f.settings)
        #expect(f.pipeline.redragStillActive(child))
        let fingers = [1, 2, 3].map { TouchPoint(id: $0, phase: .touching, x: Double($0) * 0.2, y: 0.5) }
        func tapAnotherPad(_ time: Double) {
            f.pipeline.handle(.init(timestamp: time, deviceID: 88, touches: fingers))
            f.pipeline.handle(.init(timestamp: time + 0.05, deviceID: 88, touches: []))
        }
        tapAnotherPad(1)
        #expect(clickAllowed.withLock { $0 } == [false])
        #expect(f.requests.withLock { $0 } == [f.press])
        f.touch([1, 2], at: 1.274, dx: 0.012)
        #expect(f.requests.withLock { $0 } == [f.press, child])
        f.pipeline.confirmDragRelease(child)
        #expect(f.pipeline.liveSnapshot().heldButtons.isEmpty)
        tapAnotherPad(2)
        #expect(clickAllowed.withLock { $0 } == [false, true])
    }

    @Test func pointerDepartureEndsOnlyTheSyntheticPressAndCannotRearmIt() {
        var f = Fixture(preview: true)
        f.dragToFirstLift()
        #expect(f.pipeline.commitDragRelease(f.press) { true })
        f.pipeline.confirmDragRelease(f.press)
        f.hardwareHeld.withLock { $0 = false }
        f.touch([1, 2, 4], at: 1.25)
        f.touch([1, 2, 4], at: 1.258, dx: 0.004)
        f.touch([1, 2, 4], at: 1.266, dx: 0.012)
        let child = TrackpadPress(device: 9, button: .left, id: 11, generation: 0,
                                  downUptime: 1.266, eventUptime: 1.266)
        #expect(f.pipeline.claimRedrag(f.press, child))
        f.pipeline.deviceFocusChanged(pointerIsRemote: false)
        #expect(f.pipeline.redragStillActive(child))
        f.pipeline.deviceFocusChanged(pointerIsRemote: true)
        f.pipeline.deviceFocusChanged(pointerIsRemote: true)
        f.pipeline.deviceFocusChanged(pointerIsRemote: false)
        #expect(f.requests.withLock { $0 } == [f.press, child])
        #expect(!f.pipeline.redragStillActive(child))
        #expect(!f.pipeline.claimRedrag(f.press, child))
    }

    @Test func returningToMacDuringANativeDragWaitsForTheNextPress() {
        var f = Fixture()
        f.pipeline.deviceFocusChanged(pointerIsRemote: true)
        f.dragToFirstLift()
        f.pipeline.deviceFocusChanged(pointerIsRemote: false)
        f.touch([1, 2, 3], at: 1.040, dx: 0.03)
        _ = f.pipeline.handlePress(f.press, .drag)
        f.touch([1, 2], at: 1.048, dx: 0.03)
        #expect(f.requests.withLock { $0.isEmpty })
        _ = f.pipeline.handlePress(f.press, .up)
        f.touch([], at: 1.056)
        let next = TrackpadPress(device: 9, button: .left, id: 4, generation: 0, downUptime: 1.080)
        f.touch([4, 5, 6], at: 1.064)
        f.touch([4, 5, 6], at: 1.072, dx: 0.01)
        f.touch([4, 5, 6], at: 1.080, dx: 0.02)
        _ = f.pipeline.handlePress(next, .down)
        _ = f.pipeline.handlePress(next, .drag)
        f.touch([4, 5], at: 1.088, dx: 0.03)
        #expect(f.requests.withLock { $0 } == [next])
    }

    enum Interruption: CaseIterable { case switchOff, offThenOn, excluded, permission, newTouch, replacement, rescan, newerPress }

    @Test(arguments: Interruption.allCases) func releaseRechecksLatestState(change: Interruption) {
        var f = Fixture()
        f.dragToFirstLift()
        #expect(f.requests.withLock { $0 } == [f.press])
        switch change {
        case .switchOff, .offThenOn:
            f.settings.optimizeThreeFingerDrag = false
            f.pipeline.apply(f.settings)
            if change == .offThenOn { f.settings.optimizeThreeFingerDrag = true; f.pipeline.apply(f.settings) }
        case .excluded: f.settings.frontmostExcluded = true; f.pipeline.apply(f.settings)
        case .permission: f.settings.accessibilityTrusted = false; f.pipeline.apply(f.settings)
        case .newTouch: f.touch([1, 2, 4], at: 1.040)
        case .replacement: f.touch([1, 4], at: 1.040)
        case .rescan: f.pipeline.beginDeviceDrain(); f.pipeline.reset()
        case .newerPress:
            _ = f.pipeline.handlePress(.init(device: 9, button: .left, id: 4, generation: 0), .down)
            f.pipeline.confirmDragRelease(f.press)
            #expect(f.pipeline.liveSnapshot().heldButtons[9] == [.left])
        }
        #expect(!f.pipeline.commitDragRelease(f.press) { Issue.record("Stale release"); return true })
    }

    @Test func enablingDuringAnExistingDragWaitsForANewPress() {
        var f = Fixture(enabled: false)
        f.dragToFirstLift()
        f.settings.optimizeThreeFingerDrag = true
        f.pipeline.apply(f.settings)
        f.touch([1, 2, 3], at: 1.040, dx: 0.03)
        _ = f.pipeline.handlePress(f.press, .drag)
        f.touch([1, 2], at: 1.048, dx: 0.03)
        #expect(f.requests.withLock { $0.isEmpty })
        #expect(f.pipeline.liveSnapshot().heldButtons[9] == [.left])
    }

    @Test(arguments: [true, false])
    func accidentalDragDuringRightTipTapEndsOnLiftAndOnlyTheNextTapFires(enabled: Bool) {
        var f = Fixture(enabled: enabled, preview: true)
        f.touch([1, 2], at: 1)
        f.touch([1, 2], at: 1.19)
        f.touch([1, 2, 3], at: 1.20)
        f.touch([1, 2, 3], at: 1.208)
        let press = TrackpadPress(device: 9, button: .left, id: 8, generation: 0, downUptime: 1.208)
        #expect(!f.pipeline.handlePress(press, .down))
        #expect(!f.pipeline.handlePress(press, .drag))
        f.touch([1, 2], at: 1.216)
        #expect(f.requests.withLock { $0 } == (enabled ? [press] : []))
        #expect(f.pipeline.latestEventID() == 0)
        if enabled {
            #expect(f.pipeline.commitDragRelease(press) { true })
            // The HID state can flip before the tagged up has crossed our session tap.
            f.hardwareHeld.withLock { $0 = false }
            f.touch([1, 2, 4], at: 1.35)
            f.touch([1, 2], at: 1.37)
            #expect(f.pipeline.latestEventID() == 0)
            f.pipeline.confirmDragRelease(press)
        }
        f.touch([1, 2, 5], at: 1.41)
        f.touch([1, 2], at: 1.45)
        #expect(f.pipeline.latestEventID() == (enabled ? 1 : 0))
    }

    @Test(arguments: [[1, 2], [1, 3], [2, 3], [1], []])
    func nativeDragEndsWhenAnyFingerLiftsEvenWithNoMappedGestures(remaining: [Int]) {
        var f = Fixture()
        f.settings.bindings.removeAll()
        f.pipeline.apply(f.settings)
        f.touch([1, 2, 3], at: 1)
        f.touch([1, 2, 3], at: 1.008)
        f.touch([1, 2, 3], at: 1.016)
        #expect(!f.pipeline.handlePress(f.press, .down))
        #expect(!f.pipeline.handlePress(f.press, .drag))
        f.touch([1, 2, 3], at: 1.024, dx: 0.009)
        f.touch(remaining, at: 1.032, dx: 0.009)
        #expect(f.requests.withLock { $0 } == [f.press])
        #expect(f.pipeline.commitDragRelease(f.press) { true })
        #expect(f.pipeline.latestEventID() == 0)
    }

    @Test func multipleRedragsEndIndependentlyAndLeaveTheRestingPairReadyForTipTap() {
        var f = Fixture(preview: true)
        f.dragToFirstLift()
        #expect(f.pipeline.commitDragRelease(f.press) { true })
        f.pipeline.confirmDragRelease(f.press)
        // The physical HID button is up after the first early release. The application
        // still receives movement under the old event number for each regrouped chord.
        f.hardwareHeld.withLock { $0 = false }
        var parent = f.press
        for i in 0..<3 {
            let t = 1.25 + Double(i) * 0.2
            let ids = [1, 2, i + 4]
            f.touch(ids, at: t)
            let next = TrackpadPress(device: 9, button: .left, id: UInt64(11 + i), generation: 0,
                                     downUptime: t + 0.016, eventUptime: t + 0.016)
            #expect(!f.pipeline.claimRedrag(parent, next))
            f.touch(ids, at: t + 0.008, dx: 0.004)
            f.touch(ids, at: t + 0.016, dx: 0.012)
            #expect(f.pipeline.claimRedrag(parent, next))
            #expect(f.pipeline.redragStillActive(next))
            f.touch([1, 2], at: t + 0.024, dx: 0.012)
            #expect(f.requests.withLock { $0.last } == next)
            #expect(!f.pipeline.redragStillActive(next))
            f.pipeline.confirmDragRelease(next)
            #expect(f.pipeline.liveSnapshot().heldButtons.isEmpty)
            parent = next
        }
        #expect(f.pipeline.latestEventID() == 0)
        f.touch([1, 2], at: 2.0, dx: 0.012)
        f.touch([1, 2, 8], at: 2.02, dx: 0.012)
        f.touch([1, 2], at: 2.06, dx: 0.012)
        #expect(f.pipeline.latestEventID() == 1)
    }
}
