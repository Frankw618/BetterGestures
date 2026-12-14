import CoreGraphics
import Dispatch
import GestureCore
import Testing
import os
@testable import BetterGestures

struct OverviewPipelineTests {
    private let bindings = OverviewBindings(appExpose: true, missionControl: true,
                                           builtIn: .init(three: false, four: true),
                                           external: .init(three: true, four: true))

    private func frame(_ i: Int, _ n: Int = 4, _ dy: Double = 0, device: UInt64 = 1,
                       builtIn: Bool = true) -> TouchFrame {
        let touches = (0..<n).map {
            TouchPoint(id: $0, phase: .touching, x: 0.24 + Double($0) * 0.1, y: 0.5 + dy)
        }
        return .init(timestamp: Double(i) / 120, frameID: i, deviceID: device, builtIn: builtIn, touches: touches)
    }

    private final class Recorder: Sendable {
        let captures = OSAllocatedUnfairLock(initialState: [OverviewSwipe]())
        let gestures = OSAllocatedUnfairLock(initialState: [GestureAction]())
        let executed = DispatchSemaphore(value: 0)

        func pipeline() -> TouchPipeline {
            let sender = ShortcutSender(prepare: { [gestures] action, _, _ in
                gestures.withLock { $0.append(action) }
                return { .sent }
            }, invalidate: {})
            return TouchPipeline(sender: sender, focusOverview: { [self] swipe, check, _ in
                captures.withLock { $0.append(swipe) }
                return { [self] in
                    guard check.current() else { return .cancelled }
                    executed.signal()
                    return .sent
                }
            }, hardwareButtonDown: { _ in false })
        }
    }

    @Test func noShortcutHoldOrSecondEntryDuringDirectionAndFingerChanges() throws {
        let record = Recorder()
        let pipeline = record.pipeline()
        pipeline.apply(.init(enabled: true, bindings: [.fourFingerTap: .commandClick,
            .fourFingerHold: .shortcut(.commandW), .fiveFingerTap: .commandClick], frontmostPID: 11, overview: bindings))
        pipeline.handle(frame(1))
        pipeline.handle(frame(2, 4, -0.013))
        try #require(record.executed.wait(timeout: .now() + 1) == .success)
        for i in 3...105 { pipeline.handle(frame(i, 4, -0.014)) }
        pipeline.handle(frame(106, 5, -0.014))
        pipeline.handle(frame(107, 5, 0.013))
        pipeline.handle(frame(108, 0))
        #expect(record.captures.withLock { $0.map(\.destination) } == [.appExpose])
        #expect(record.gestures.withLock { $0.isEmpty })
        #expect(pipeline.latestEventID() == 0)
        pipeline.handle(frame(109))
        pipeline.handle(frame(110, 4, 0.011))
        try #require(record.executed.wait(timeout: .now() + 1) == .success)
        pipeline.handle(frame(111, 0))
        #expect(record.captures.withLock { $0.map(\.destination) } == [.appExpose, .missionControl])
        #expect(record.gestures.withLock { $0.isEmpty })
        // An unrelated still tap is unchanged.
        pipeline.handle(frame(112))
        pipeline.handle(frame(113, 0))
        #expect(record.gestures.withLock { $0 } == [.commandClick])
    }

    @Test func enablingWhileFingersAreDownWaitsForAFreshSequence() {
        let record = Recorder(), disabled = OverviewBindings()
        let pipeline = record.pipeline()
        pipeline.apply(.init(enabled: true, frontmostPID: 11, overview: disabled))
        pipeline.handle(frame(1))
        pipeline.handle(frame(2, 4, -0.018))
        pipeline.updateOverviewBindings(bindings)
        pipeline.handle(frame(3, 5, -0.021))
        pipeline.handle(frame(4, 5, -0.048))
        pipeline.handle(frame(5, 0))
        #expect(record.captures.withLock { $0.isEmpty })
        pipeline.handle(frame(6, 5))
        pipeline.handle(frame(7, 5, 0.016))
        #expect(record.captures.withLock { $0.map(\.destination) } == [.missionControl])
    }

    @Test func anExpiredEntryAndAForegroundRoundTripCannotActLate() throws {
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(1),
            captureAction: { _, _, _ in Issue.record("Unexpected shortcut"); return { .cancelled } },
            logger: DebugLogger())
        let swipe = OverviewSwipe(destination: .missionControl, fingers: 4, builtIn: true)
        dispatcher.updateForeground(30)
        dispatcher.reserveOverview(.init(swipe), started: .now() - .seconds(1), excluded: []) { _, _, _ in
            Issue.record("Expired capture")
            return nil
        }()
        let pending = dispatcher.reserveOverview(.init(swipe), started: .now(), excluded: []) { _, _, _ in
            { Issue.record("Focus changed twice before dispatch"); return .sent }
        }
        dispatcher.updateForeground(31)
        dispatcher.updateForeground(30)
        pending()
        let done = DispatchSemaphore(value: 0)
        dispatcher.reserveOverview(.init(swipe), started: .now(), excluded: []) { _, _, _ in
            { done.signal(); return .sent }
        }()
        try #require(done.wait(timeout: .now() + 1) == .success)
    }

    @Test func independentDevicesAndANativeSettingsChange() {
        let record = Recorder(), pipeline = record.pipeline()
        pipeline.apply(.init(enabled: true, frontmostPID: 11, overview: bindings))
        for i in 1...2 {
            pipeline.handle(frame(i, 3, i == 1 ? 0 : 0.03))
            pipeline.handle(frame(i, 3, i == 1 ? 0 : -0.03, device: 2, builtIn: false))
        }
        pipeline.handle(frame(3, 0))
        pipeline.handle(frame(3, 0, device: 2, builtIn: false))
        var updated = bindings
        updated.builtIn = .init(three: true, four: false)
        updated.appExpose = false
        pipeline.updateOverviewBindings(updated)
        pipeline.handle(frame(4, 3))
        pipeline.handle(frame(5, 3, 0.02))
        pipeline.handle(frame(6, 0))
        pipeline.handle(frame(7, 4))
        pipeline.handle(frame(8, 4, 0.02))
        pipeline.handle(frame(9, 0))
        pipeline.handle(frame(10, 3))
        pipeline.handle(frame(11, 3, -0.02))
        #expect(record.captures.withLock { $0 } == [.init(destination: .appExpose, fingers: 3, builtIn: false),
                                                   .init(destination: .missionControl, fingers: 3, builtIn: true)])
    }

    enum Interruption: CaseIterable {
        case appDisabled, appExcluded, preview, permission, devices, pointer, button, toggle, lift
    }

    @Test(arguments: Interruption.allCases)
    func interruptedEntryCannotBeReplayedWhenConditionsRecover(_ change: Interruption) throws {
        let record = Recorder(), pipeline = record.pipeline()
        let original = TouchPipeline.Settings(enabled: true, frontmostPID: 11, overview: bindings)
        pipeline.apply(original)
        pipeline.handle(frame(1))
        let waiting = try #require(pipeline.prepare(frame(2, 4, 0.02)))
        var disabled = original
        switch change {
        case .appDisabled: disabled.enabled = false
        case .appExcluded: disabled.frontmostExcluded = true
        case .preview: disabled.previewing = true
        case .permission: disabled.accessibilityTrusted = false
        case .devices: pipeline.beginDeviceDrain(); pipeline.reset()
        case .pointer:
            pipeline.deviceFocusChanged(pointerIsRemote: true)
            pipeline.deviceFocusChanged(pointerIsRemote: false)
        case .button:
            let press = TrackpadPress(device: 1, button: .left, id: 7, generation: pipeline.clickDeviceGeneration)
            _ = pipeline.handlePress(press, .down)
            _ = pipeline.handlePress(press, .up)
        case .toggle: pipeline.updateOverviewBindings(.init())
        case .lift: pipeline.handle(frame(3, 0))
        }
        pipeline.apply(disabled)
        pipeline.apply(original)
        waiting()
        #expect(record.captures.withLock { $0.isEmpty })
        pipeline.handle(frame(4, 0))
        pipeline.handle(frame(5))
        pipeline.handle(frame(6, 4, -0.03))
        try #require(record.executed.wait(timeout: .now() + 1) == .success)
        #expect(record.captures.withLock { $0.map(\.destination) } == [.appExpose])
    }

    @Test func refuseDuringDragPreviewExclusionOrRemotePointerAndPreserveTipTapAnchors() {
        let record = Recorder(), pipeline = record.pipeline()
        var settings = TouchPipeline.Settings(enabled: true, bindings: [.twoAnchorTipTapRight: .commandClick],
                                             frontmostPID: 11, overview: bindings)
        func attempt() {
            pipeline.handle(frame(1))
            pipeline.handle(frame(2, 4, 0.03))
            pipeline.handle(frame(3, 0))
        }
        for field in [\TouchPipeline.Settings.previewing, \.frontmostExcluded] {
            settings[keyPath: field] = true
            pipeline.apply(settings)
            attempt()
            settings[keyPath: field] = false
        }
        settings.accessibilityTrusted = false
        pipeline.apply(settings)
        attempt()
        settings.accessibilityTrusted = true
        pipeline.apply(settings)
        pipeline.deviceFocusChanged(pointerIsRemote: true)
        attempt()
        pipeline.deviceFocusChanged(pointerIsRemote: false)
        let press = TrackpadPress(device: 1, button: .left, id: 7, generation: pipeline.clickDeviceGeneration)
        _ = pipeline.handlePress(press, .down)
        attempt()
        _ = pipeline.handlePress(press, .up)
        #expect(record.captures.withLock { $0.isEmpty })
        pipeline.handle(frame(4, 2))
        pipeline.updateOverviewBindings(.init())
        var tap = frame(5, 3)
        tap.timestamp = 0.25
        pipeline.handle(tap)
        var release = frame(6, 2)
        release.timestamp = 0.30
        pipeline.handle(release)
        #expect(record.gestures.withLock { $0 } == [.commandClick])
    }
}
