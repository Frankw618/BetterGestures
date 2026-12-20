import CoreGraphics
import WindowFocusKit
import Dispatch
import Foundation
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

        func pipeline(queue: DispatchQueue = .global(qos: .userInteractive), focusAtContact: Bool = false,
                      preflight: GestureActionDispatcher.PreflightOverview? = nil) -> TouchPipeline {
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
            }, preflightOverview: preflight, overviewQueue: queue, focusAtContact: focusAtContact, hardwareButtonDown: { _ in false })
        }
    }

    @Test(arguments: [4, 5])
    func bothDirectionsFocusOnContactOnceAndNeverAgainOnReversal(fingers: Int) throws {
        let record = Recorder()
        let pipeline = record.pipeline(focusAtContact: true) { _ in
            Issue.record("An immediate request needs no speculative lookup")
            return nil
        }
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerTap: .commandClick],
                             frontmostPID: 11, overview: bindings))
        pipeline.handle(frame(1, 3))
        #expect(record.captures.withLock { $0.isEmpty })
        pipeline.handle(frame(2, fingers))
        try #require(record.executed.wait(timeout: .now() + 1) == .success)
        pipeline.handle(frame(3, 5))
        pipeline.handle(frame(4, 5, 0.02))
        pipeline.handle(frame(5, 4, -0.03))
        pipeline.handle(frame(6, 0))
        #expect(record.captures.withLock { $0 } == [.init(destination: .onContact, fingers: fingers, builtIn: true)])
        #expect(record.gestures.withLock { $0.isEmpty })
        pipeline.handle(frame(7, 3))
        pipeline.handle(frame(8, 0))
        #expect(record.gestures.withLock { $0 } == [.commandClick])
    }

    @Test func contactFocusRequiresBothAssignmentsAndNoCompetingGesture() throws {
        let record = Recorder(), pipeline = record.pipeline(focusAtContact: true)
        var up = bindings
        up.appExpose = false
        pipeline.apply(.init(enabled: true, frontmostPID: 11, overview: up))
        pipeline.handle(frame(1))
        #expect(record.captures.withLock { $0.isEmpty })
        pipeline.handle(frame(2, 4, -0.02))
        pipeline.handle(frame(3, 0))
        pipeline.handle(frame(4))
        pipeline.handle(frame(5, 4, 0.02))
        pipeline.handle(frame(6, 0))
        pipeline.apply(.init(enabled: true, bindings: [.fourFingerTap: .commandClick],
                             frontmostPID: 11, overview: bindings))
        pipeline.handle(frame(7))
        pipeline.handle(frame(8, 0))
        #expect(record.gestures.withLock { $0 } == [.commandClick])
        pipeline.apply(.init(enabled: true, frontmostPID: 11, overview: bindings))
        pipeline.handle(frame(9, 3, device: 3, builtIn: false))
        #expect(record.captures.withLock { $0.map(\.destination) } == [.missionControl])
    }

    @Test func contactFocusCannotRunAfterLiftDiscontinuityOrPreferenceChange() throws {
        let record = Recorder(), pipeline = record.pipeline(focusAtContact: true)
        pipeline.apply(.init(enabled: true, frontmostPID: 11, overview: bindings))
        let lifted = try #require(pipeline.prepare(frame(1)))
        pipeline.handle(frame(2, 0))
        lifted()
        let skipped = try #require(pipeline.prepare(frame(3)))
        pipeline.handle(frame(5, 4, 0.01))
        skipped()
        pipeline.handle(frame(6, 0))
        let changed = try #require(pipeline.prepare(frame(7)))
        var up = bindings
        up.appExpose = false
        pipeline.updateOverviewBindings(up)
        changed()
        #expect(record.captures.withLock { $0.isEmpty })
    }

    @Test func onlyTheFirstEligibleFramePreparesAndItCannotConsumeATap() throws {
        let record = Recorder()
        let pipeline = record.pipeline { _ in Issue.record("Cancelled before start"); return nil }
        pipeline.apply(.init(enabled: true, bindings: [.fiveFingerTap: .commandClick], frontmostPID: 11))
        #expect(pipeline.prepare(frame(1)) == nil)
        pipeline.handle(frame(2, 0))
        pipeline.updateOverviewBindings(bindings)
        #expect(pipeline.prepare(frame(3, 3)) == nil)
        let first = try #require(pipeline.prepare(frame(4)))
        #expect(pipeline.prepare(frame(5, 5)) == nil)
        #expect(pipeline.prepare(frame(6, 5)) == nil)
        #expect(pipeline.latestEventID() == 0)
        pipeline.handle(frame(7, 0))
        first() // The bridge may hand off work after a later lift.
        #expect(record.gestures.withLock { $0 } == [.commandClick])
        #expect(record.captures.withLock { $0.isEmpty })
    }

    @Test func slowReadCannotBlockRecognitionOrPublishIntoAnotherContact() throws {
        let record = Recorder()
        let started = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        let pipeline = record.pipeline { check in
            started.signal()
            defer { returned.signal() }
            guard finish.wait(timeout: .now() + 2) == .success else {
                Issue.record("Preflight stalled the touch callback"); return nil
            }
            #expect(!check.current())
            return .ready { _, _, _ in Issue.record("Late snapshot was reused"); return nil }
        }
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerTap: .commandClick],
                             frontmostPID: 11, overview: bindings))
        defer { finish.signal() }
        pipeline.handle(frame(1))
        try #require(started.wait(timeout: .now() + 1) == .success)
        pipeline.handle(frame(1, 3, device: 2))
        pipeline.handle(frame(2, 0, device: 2))
        #expect(record.gestures.withLock { $0 } == [.commandClick])
        pipeline.handle(frame(2, 4, -0.015))
        try #require(record.executed.wait(timeout: .now() + 1) == .success)
        pipeline.handle(frame(3, 0))
        let lateStart = try #require(pipeline.prepare(frame(4)))
        finish.signal()
        try #require(returned.wait(timeout: .now() + 1) == .success)
        pipeline.handle(frame(5, 4, 0.015))
        lateStart()
        #expect(record.captures.withLock { $0.map(\.destination) } == [.appExpose, .missionControl])
    }

    @Test func readyReadsArePerDeviceAndAnExitNeverFallsBack() throws {
        let record = Recorder()
        let queue = DispatchQueue(label: "test.overview-preflight")
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let consumed = OSAllocatedUnfairLock(initialState: [Int]())
        let pipeline = record.pipeline(queue: queue) { _ in
            let id = reads.withLock { $0 += 1; return $0 }
            if id == 3 { return .exit }
            return .ready { _, _, _ in
                consumed.withLock { $0.append(id) }
                return { record.executed.signal(); return .sent }
            }
        }
        pipeline.apply(.init(enabled: true, frontmostPID: 11, overview: bindings))
        pipeline.handle(frame(1))
        pipeline.handle(frame(2, 5))
        pipeline.handle(frame(1, device: 2))
        queue.sync {}
        #expect(reads.withLock { $0 } == 2)
        #expect(consumed.withLock { $0.isEmpty })
        pipeline.handle(frame(2, 4, -0.02, device: 2))
        pipeline.handle(frame(3, 5, 0.02))
        pipeline.handle(frame(4, 5, -0.02))
        for _ in 0..<2 { try #require(record.executed.wait(timeout: .now() + 1) == .success) }
        pipeline.handle(frame(5, 0))
        pipeline.handle(frame(6))
        queue.sync {}
        #expect(pipeline.prepare(frame(7, 4, -0.02)) == nil)
        #expect(reads.withLock { $0 } == 3)
        #expect(consumed.withLock { $0 } == [2, 1])
        #expect(record.captures.withLock { $0.isEmpty })
    }

    @Test(arguments: [4, 5])
    func aThreeFingerExitStillBlocksContactFocusOnAddingFingers(count: Int) {
        let record = Recorder()
        let queue = DispatchQueue(label: "test.overview-exit")
        let pipeline = record.pipeline(queue: queue, focusAtContact: true) { _ in .exit }
        pipeline.apply(.init(enabled: true, frontmostPID: 11, overview: bindings))
        pipeline.handle(frame(1, 3, builtIn: false))
        queue.sync {}
        pipeline.handle(frame(2, count, builtIn: false))
        pipeline.handle(frame(3, count, 0.02, builtIn: false))
        #expect(record.captures.withLock { $0.isEmpty })
        pipeline.handle(frame(4, 0, builtIn: false))
        pipeline.handle(frame(5, count, builtIn: false))
        #expect(record.captures.withLock { $0.map(\.destination) } == [.onContact])
    }

    @Test(arguments: [false, true])
    func aTipTapWithALatePalmCannotTriggerContactFocus(edgeAfterTap: Bool) {
        let record = Recorder()
        let pipeline = record.pipeline(focusAtContact: true)
        pipeline.apply(.init(enabled: true, bindings: [.twoAnchorTipTapLeft: .commandClick],
                             frontmostPID: 11, overview: bindings))
        let anchors = [TouchPoint(id: 3, phase: .touching, x: 0.35, y: 0.72),
                       TouchPoint(id: 4, phase: .touching, x: 0.48, y: 0.74)]
        let tap = TouchPoint(id: 5, phase: .touching, x: 0.23, y: 0.64)
        let palm = TouchPoint(id: 7, phase: .touching, x: 0.98, y: 0.05)
        func send(_ time: Double, _ contacts: [TouchPoint]) {
            pipeline.handle(.init(timestamp: time, deviceID: 1, builtIn: true, touches: contacts))
        }
        send(0, anchors)
        if edgeAfterTap { send(0.23, anchors + [tap]) }
        send(0.24, anchors + [tap, palm])
        #expect(pipeline.liveSnapshot().frames[1]?.ignoredPalmID == palm.id)
        #expect(pipeline.latestFrames()[1]?.pressedTouches.count == 4)
        send(0.28, anchors + [palm])
        send(0.30, [])
        #expect(record.captures.withLock { $0.isEmpty })
        #expect(record.gestures.withLock { $0 } == [.commandClick])
    }

    @Test func preparationIsSingleUseBoundedAndScopedToForegroundAndMode() {
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(1),
            captureAction: { _, _, _ in Issue.record("Unexpected shortcut"); return { .cancelled } },
            logger: DebugLogger())
        dispatcher.updateForeground(11)
        let read: GestureActionDispatcher.PreflightOverview = { _ in
            .ready { _, _, _ in Issue.record("No writes during preparation"); return nil }
        }
        func ready() -> GestureActionDispatcher.OverviewPreparation {
            let preparation = dispatcher.prepareOverview(started: .now(), excluded: [])
            preparation.read(read)
            return preparation
        }
        let once = ready()
        #expect(once.take() != nil)
        #expect(once.take() == nil)
        let earlier = ready()
        dispatcher.updateForeground(33)
        dispatcher.updateForeground(11)
        #expect(earlier.take() == nil)
        let invalidated = ready()
        dispatcher.invalidateActions()
        #expect(invalidated.take() == nil)
        let cancelled = ready()
        cancelled.cancel()
        #expect(cancelled.take() == nil)
        let expired = dispatcher.prepareOverview(started: .now() - .seconds(1), excluded: [])
        expired.read { _ in Issue.record("Expired preparation queried the OS"); return nil }
        #expect(expired.take() == nil)
        #expect(ready().take(at: .now() + .milliseconds(200)) != nil)
        #expect(ready().take(at: .now() + .seconds(1)) == nil)
        let exit = dispatcher.prepareOverview(started: .now(), excluded: [])
        exit.read { _ in .exit }
        guard case .exit = exit.take(at: .now() + .seconds(1)) else {
            Issue.record("A held exit lost its veto"); return
        }
    }

    @Test(arguments: [Gesture.fourFingerTap, .fourFingerClick, .fourFingerHold,
                      .fiveFingerTap, .fiveFingerClick, .fiveFingerHold, .threeAnchorTipTapLeft, .threeAnchorTipTapRight])
    func earlyEntryNeverTakesTimeFromCompetingBindings(gesture: GestureCore.Gesture) {
        let record = Recorder(), pipeline = record.pipeline()
        pipeline.apply(.init(enabled: true, bindings: [gesture: .commandClick], frontmostPID: 11, overview: bindings))
        pipeline.handle(frame(1))
        pipeline.handle(frame(2, 4, -0.004))
        #expect(record.captures.withLock { $0.isEmpty })
        pipeline.handle(frame(3, 4, -0.016))
        #expect(record.captures.withLock { $0.count } == 1)
        pipeline.handle(frame(4, 0))
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerTap: .commandClick, .twoAnchorTipTapLeft: .focusedShortcut(.commandW)],
                             frontmostPID: 11, overview: bindings))
        pipeline.handle(frame(5))
        pipeline.handle(frame(6, 4, 0.004))
        #expect(record.captures.withLock { $0.map(\.destination) } == [.appExpose, .missionControl])
    }

    @Test func aPreparedStackDoesNotAuthorizeAReplacementOrAnOccludedWindow() throws {
        let point = CGPoint(x: 33, y: 55)
        let target = PendingWindowShortcut.Window(id: 16, pid: 91)
        let panel = PendingWindowShortcut.Window(id: 4, pid: 21)
        let replacement = PendingWindowShortcut.Window(id: 16, pid: 22)
        func row(_ w: PendingWindowShortcut.Window, layer: Int) -> NSDictionary {
            let record = NSMutableDictionary(dictionary: w.windowRecord())
            record[kCGWindowLayer as String] = layer
            return record
        }
        let snapshot = try #require(OverviewFocus.Snapshot(at: point, records: [row(target, layer: 0)]))
        for changed in [[panel.windowRecord(), row(target, layer: 0)], [row(replacement, layer: 0)],
                        [target.windowRecord(visible: false)]] {
            let result = PendingWindowShortcut.verifiedTarget(at: point, original: snapshot.covering,
                                                             hit: target.id) { _, _ in changed }
            #expect(result == .failure(.changed))
        }
        // The same covering stack can deliver a click to a floating panel
        // or to the document beneath it. Only the live hit distinguishes them.
        let stack = [row(panel, layer: 3), row(target, layer: 0)]
        let higher = try #require(OverviewFocus.Snapshot(at: point, records: stack))
        #expect(higher.covering == [panel, target])
        #expect(higher.matchesHint(panel, hit: panel, at: point))
        #expect(!higher.matchesHint(panel, hit: target, at: point))
        #expect(!higher.matchesHint(target, hit: replacement, at: point))
        #expect(!higher.matchesHint(target, hit: target, at: .zero))
        #expect(!higher.matchesHint(replacement, hit: replacement, at: point))
        for hit in [panel, target] {
            let result = PendingWindowShortcut.verifiedTarget(at: point, original: higher.covering, hit: hit.id) { _, _ in stack }
            #expect(result == .success(hit))
        }
        #expect(PendingWindowShortcut.verifiedTarget(at: point, original: higher.covering,
                                                     hit: nil) { _, _ in stack } == .failure(.unavailable))
        #expect(OverviewFocus.Snapshot(at: point, records: []) == nil)
    }

    @Test func crossApplicationEntrySkipsOnlyTheInitialResponderRead() {
        let swipe = OverviewFocus.Trigger.swipe(.init(destination: .appExpose, fingers: 4, builtIn: true))
        #expect(!swipe.forcesAppActivation(foreground: 11, target: 11))
        for exact in [true, false] {
            var steps: [String] = []
            let result = WindowFocus.ensure(isCurrent: { true },
                initiallyDifferent: swipe.forcesAppActivation(foreground: 11, target: 22), readFocus: {
                steps.append("verify")
                return exact ? .matched : .different
            }, activate: { steps.append("activate"); return true }, beforeRetry: { _ in false },
               wait: { Issue.record("Unexpected retry") })
            #expect(result == exact)
            #expect(steps == ["activate", "verify"])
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

extension OverviewPipelineTests {
    @Test func invalidPositionCannotRequestContactFocus() {
        let record = Recorder(), pipeline = record.pipeline(focusAtContact: true)
        pipeline.apply(.init(enabled: true, frontmostPID: 11, overview: bindings))
        var bad = frame(1)
        bad.touches[0].x = .nan
        pipeline.handle(bad)
        pipeline.handle(frame(2))
        pipeline.handle(frame(3, 4, 0.03))
        #expect(record.captures.withLock { $0.isEmpty })
        pipeline.handle(frame(4, 0))
        pipeline.handle(frame(5))
        #expect(record.captures.withLock { $0.count } == 1)
    }

    @Test(arguments: [3, 4], [true, false])
    func interruptedTipTapRequiresAFullVerticalSwipe(firstGroup: Int, up: Bool) {
        let record = Recorder(), pipeline = record.pipeline(focusAtContact: true)
        pipeline.apply(.init(enabled: true, bindings: [.tipTapRight: .shortcut(.commandW), .threeFingerTap: .commandClick],
                             frontmostPID: 11, overview: bindings))
        func send(_ i: Int, _ count: Int, _ displacement: Double = 0) {
            var input = frame(i, count, up ? displacement : -displacement)
            if i > 1 { input.timestamp += 0.2 }
            pipeline.handle(input)
        }
        send(1, 1)
        send(2, 2)
        send(3, firstGroup)
        #expect(pipeline.latestEventID() == 1) // Extra fingers cancelled the one-anchor candidate.
        send(4, 4)
        send(5, 4, 0.004)
        #expect(record.captures.withLock { $0.isEmpty })
        send(6, 4, 0.018)
        send(7, 5, 0.020)
        send(8, 0)
        #expect(record.captures.withLock { $0.map(\.destination) } == [up ? .missionControl : .appExpose])
        #expect(record.gestures.withLock { $0.isEmpty })
        send(9, 4)
        #expect(record.captures.withLock { $0.last?.destination } == .onContact)
    }

    @Test func anIsolatedEdgeStillVetoesAnInterruptedTipTap() {
        let record = Recorder(), pipeline = record.pipeline(focusAtContact: true)
        pipeline.apply(.init(enabled: true, bindings: [.tipTapRight: .commandClick], frontmostPID: 11, overview: bindings))
        pipeline.handle(frame(1, 1))
        for i in 2...4 {
            var input = frame(i, i == 2 ? 2 : 4, i == 4 ? 0.02 : 0)
            input.timestamp += 0.2
            if i >= 3 { input.touches[3].x = 0.98 }
            pipeline.handle(input)
        }
        #expect(pipeline.latestEventID() == 1)
        #expect(record.captures.withLock { $0.isEmpty })
        #expect(record.gestures.withLock { $0.isEmpty })
    }
}
