import Dispatch
import CoreGraphics
import GestureCore
import Testing
import os
@testable import BetterGestures

/// Observe the same gesture decisions as the Live pane without sending system input.
struct TouchPipelineModeTests {
    private func frame(_ time: Double, device: UInt64, fingers: Int) -> TouchFrame {
        let touches = (0..<fingers).map {
            TouchPoint(id: $0, phase: .touching, x: 0.2 + 0.1 * Double($0), y: 0.5)
        }
        return TouchFrame(timestamp: time, deviceID: device, touches: touches)
    }

    enum QueuedChange: CaseIterable {
        case none, disableAndEnable, enterAndLeavePreview, enterAndLeaveExcludedApp, removeAndRestoreBinding
        case changeForeground, changeForegroundAndReturn, revokeAndRestorePermission, resetDevices
        case freshForegroundDiffers, freshPermissionDenied, freshForegroundExcluded, deadlineExpired
    }

    @Test(arguments: QueuedChange.allCases)
    func ordinaryShortcutChecksItsOriginalContextOnTheSendingQueue(change: QueuedChange) throws {
        let chord = try KeyShortcut(parsing: "cmd+w")
        let finished = DispatchSemaphore(value: 0)
        let keys = OSAllocatedUnfairLock(initialState: [CGEventType]())
        let outcomes = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
        let livePID: pid_t = change == .freshForegroundDiffers ? 20 : 10
        let pipeline = TouchPipeline { _, context, deadline in
            {
                ShortcutSender.postPlainShortcut(chord, context: context, until: deadline,
                    trusted: { change != .freshPermissionDenied }, foreground: {
                        (livePID, change == .freshForegroundExcluded ? "excluded" : "allowed")
                    }, postEvent: { event in
                        let type = event.type
                        keys.withLock { $0.append(type) }
                    })
            }
        }
        pipeline.setEventHandler { event in
            if event.outcome != .pending {
                outcomes.withLock { $0.append(event.outcome) }
                finished.signal()
            }
        }
        var settings = TouchPipeline.Settings(enabled: true, bindings: [.threeFingerTap: .shortcut(chord)],
                                              excludedBundleIDs: ["excluded"], frontmostPID: 10)
        pipeline.apply(settings)
        pipeline.handle(frame(1, device: 1, fingers: 3))
        let capture = try #require(pipeline.prepare(frame(1.05, device: 1, fingers: 0)))
        let original = settings
        switch change {
        case .disableAndEnable: settings.enabled = false
        case .enterAndLeavePreview: settings.previewing = true
        case .enterAndLeaveExcludedApp:
            settings.frontmostPID = 20
            settings.frontmostExcluded = true
        case .changeForeground, .changeForegroundAndReturn:
            pipeline.updateFrontmostPID(20)
            if change == .changeForeground { settings.frontmostPID = 20 }
        case .revokeAndRestorePermission: settings.accessibilityTrusted = false
        case .removeAndRestoreBinding: settings.bindings.removeAll()
        case .resetDevices: pipeline.reset()
        default: break
        }
        pipeline.apply(settings)
        if change != .changeForeground { pipeline.apply(original) }
        if change != .deadlineExpired { capture() }
        try #require(finished.wait(timeout: .now() + 4) == .success)
        if change == .deadlineExpired { capture() }
        let expected: GestureOutcome
        switch change {
        case .none: expected = .sent
        case .freshPermissionDenied: expected = .permissionDenied
        case .freshForegroundDiffers: expected = .targetChanged
        case .freshForegroundExcluded: expected = .excludedApplication
        case .deadlineExpired: expected = .timedOut
        default: expected = .cancelled
        }
        #expect(outcomes.withLock { $0 } == [expected])
        #expect(keys.withLock { $0.contains(.keyDown) } == (change == .none))
    }

    @Test func focusMayActivateOriginalBackgroundWindowButCannotOutlivePreviewOrExclusion() throws {
        let saved = OSAllocatedUnfairLock<ActionContext?>(initialState: nil)
        let pipeline = TouchPipeline { _, context, _ in
            saved.withLock { $0 = context }
            return { .sent }
        }
        var settings = TouchPipeline.Settings(enabled: true,
                                              bindings: [.threeFingerTap: try .init(parsing: "focus+cmd+w")],
                                              excludedBundleIDs: ["excluded"], frontmostPID: 10)
        pipeline.apply(settings)
        pipeline.handle(frame(1, device: 1, fingers: 3))
        pipeline.handle(frame(1.05, device: 1, fingers: 0))
        let context = try #require(saved.withLock { $0 })
        settings.frontmostPID = 20
        pipeline.apply(settings)
        #expect(context.denial(trusted: { true }, foreground: { (20, "original.target") }) == nil)
        #expect(context.denial(trusted: { true }, foreground: { (30, "excluded") }) == .excludedApplication)
        #expect(context.denial(trusted: { true }, foreground: {
            settings.previewing = true
            pipeline.apply(settings)
            return (20, "original.target")
        }) == .cancelled)
        settings.previewing = false
        pipeline.apply(settings)
        #expect(!context.isCurrent())
    }

    @Test(arguments: [false, true])
    func liveWaitsForTheShortcutSenderToReportItsResult(sent: Bool) throws {
        let shortcut = GestureAction.shortcut(try KeyShortcut(parsing: "cmd+t"))
        let release = DispatchSemaphore(value: 0)
        let observed = DispatchSemaphore(value: 0)
        let reported = OSAllocatedUnfairLock(initialState: [TouchPipeline.Event]())
        let pipeline = TouchPipeline { action, _, _ in
            #expect(action == shortcut)
            return {
                _ = release.wait(timeout: .now() + 3)
                return sent ? .sent : .targetChanged
            }
        }
        pipeline.setEventHandler { event in
            reported.withLock { $0.append(event) }
            observed.signal()
        }
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerTap: shortcut]))
        pipeline.handle(frame(10, device: 1, fingers: 3))
        pipeline.handle(frame(10.05, device: 1, fingers: 0))
        try #require(observed.wait(timeout: .now() + 3) == .success)
        #expect(reported.withLock { $0.map(\.outcome) } == [.pending])
        release.signal()
        try #require(observed.wait(timeout: .now() + 3) == .success)
        let events = reported.withLock { $0 }
        try #require(events.count == 2)
        #expect(events.map(\.outcome) == [.pending, sent ? .sent : .targetChanged])
        #expect(events[1].id == events[0].id)
        #expect(events[1].date == events[0].date)
        #expect(events[1].action == shortcut)
        #expect(events[1].timing.capture != nil && events[1].timing.queue != nil && events[1].timing.dispatch != nil)
    }

    @Test(arguments: [GestureCore.Gesture.twoAnchorTipTapLeft, .twoAnchorTipTapRight],
          [GestureOutcome.preview, .sent, .cancelled])
    func mappedTipTapRequestsOnePulseOnLiftBeforeTargetCapture(gesture: GestureCore.Gesture, final: GestureOutcome) throws {
        let received = DispatchSemaphore(value: 0)
        let events = OSAllocatedUnfairLock(initialState: [TouchPipeline.Event]())
        let pipeline = TouchPipeline(actionLifetime: .seconds(5)) { _, _, _ in { .sent } }
        pipeline.setEventHandler { event in
            events.withLock { $0.append(event) }
            received.signal()
        }
        var settings = TouchPipeline.Settings(enabled: true, previewing: final == .preview,
                                              bindings: [gesture: try .init(parsing: "focus+cmd+w")])
        pipeline.apply(settings)
        let anchors = frame(1, device: 1, fingers: 2)
        let tapper = TouchPoint(id: 2, phase: .touching, x: gesture == .twoAnchorTipTapLeft ? 0.1 : 0.4, y: 0.5)
        pipeline.handle(anchors)
        pipeline.handle(.init(timestamp: 1.3, deviceID: 1, touches: anchors.touches + [tapper]))
        #expect(pipeline.latestEventID() == 0)
        let work = pipeline.prepare(frame(1.35, device: 1, fingers: 2))

        // Hold the actual capture work until the recognition feedback has arrived.
        try #require(received.wait(timeout: .now() + 2) == .success)
        let first = try #require(events.withLock { $0.first })
        #expect(first.gesture == gesture)
        #expect(first.requestsHapticFeedback)
        if final == .preview {
            #expect(first.outcome == .preview)
            #expect(work == nil)
            return
        }
        #expect(first.outcome == .pending)
        let capture = try #require(work)
        if final == .cancelled {
            settings.enabled = false
            pipeline.apply(settings)
        }
        capture()
        try #require(received.wait(timeout: .now() + 2) == .success)
        let updates = events.withLock { $0 }
        #expect(updates.map(\.outcome) == [.pending, final])
        #expect(updates.allSatisfy { $0.id == first.id })
        #expect(updates.filter(\.requestsHapticFeedback).count == 1)
    }

    @Test func feedbackRespectsTheGestureBindingAndOutcome() throws {
        let chord = try KeyShortcut(parsing: "cmd+t")
        func requestsFeedback(_ gesture: GestureCore.Gesture, _ action: GestureAction?, _ outcome: GestureOutcome) -> Bool {
            TouchPipeline.Event(id: 1, date: .now, gesture: gesture, action: action, outcome: outcome,
                                timing: .init(recognition: 0)).requestsHapticFeedback
        }
        #expect(!requestsFeedback(.twoAnchorTipTapLeft, nil, .preview))
        for outcome in [GestureOutcome.disabled, .excludedApplication, .permissionDenied, .rejected(.anchorLifted)] {
            #expect(!requestsFeedback(.twoAnchorTipTapLeft, .commandClick, outcome))
        }
        for action in [GestureAction.shortcut(chord), .commandClick] {
            #expect(requestsFeedback(.twoAnchorTipTapRight, action, .pending))
            #expect(!requestsFeedback(.twoAnchorTipTapRight, action, .sent))
        }
        for action in [GestureAction.focusedShortcut(chord), .commandClick] {
            #expect(!requestsFeedback(.threeFingerTap, action, .pending))
            #expect(!requestsFeedback(.threeFingerTap, action, .preview))
            #expect(!requestsFeedback(.threeFingerTap, action, .targetChanged))
            #expect(requestsFeedback(.threeFingerTap, action, .sent))
        }
        #expect(!requestsFeedback(.threeFingerTap, .shortcut(chord), .sent))
    }

    @Test func leavingPreviewDiscardsAnAlreadyLiftedTapBeforeTheTimerFires() {
        let pipeline = TouchPipeline { _, _, _ in { .sent } }
        let decisions = OSAllocatedUnfairLock(initialState: [GestureCore.Gesture]())
        let liveTimerFired = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            guard event.outcome != .pending, event.recognized else { return }
            decisions.withLock { $0.append(event.gesture) }
            if event.gesture == .fourFingerTap { liveTimerFired.signal() }
        }
        // The four-finger single on another device proves that its live timer ran after the switch.
        var settings = TouchPipeline.Settings(enabled: true, previewing: true,
                                              bindings: [.threeFingerTap: .commandClick, .threeFingerDoubleTap: .commandClick,
                                                         .fourFingerTap: .commandClick, .fourFingerDoubleTap: .commandClick])
        pipeline.apply(settings)
        pipeline.handle(frame(10, device: 1, fingers: 3))
        pipeline.handle(frame(10.05, device: 1, fingers: 0))
        settings.previewing = false
        pipeline.apply(settings)
        pipeline.handle(frame(20, device: 2, fingers: 4))
        pipeline.handle(frame(20.05, device: 2, fingers: 0))

        #expect(liveTimerFired.wait(timeout: .now() + 3) == .success)
        #expect(decisions.withLock { $0 } == [.fourFingerTap])
    }

    @Test func slowCaptureAllowsOtherFramesAndKeepsRecognitionOrderAndOriginalTargets() throws {
        let slowStarted = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let originalTargets = OSAllocatedUnfairLock(initialState: [String]())
        let pointer = OSAllocatedUnfairLock(initialState: "first")
        let finished = DispatchSemaphore(value: 0)
        let first: GestureAction = try .init(parsing: "focus+cmd+w")
        let second: GestureAction = try .init(parsing: "focus+cmd+t")
        let pipeline = TouchPipeline(actionLifetime: .seconds(5)) { action, _, _ in
            let captured = pointer.withLock { $0 }
            if action == first {
                slowStarted.signal()
                _ = resume.wait(timeout: .now() + 5)
            }
            return {
                originalTargets.withLock { $0.append(captured) }
                return .sent
            }
        }
        pipeline.setEventHandler { event in if event.outcome == .sent { finished.signal() } }
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerTap: first, .fourFingerTap: second]))
        pipeline.handle(frame(1, device: 1, fingers: 3))
        let firstCapture = try #require(pipeline.prepare(frame(1.05, device: 1, fingers: 0)))
        DispatchQueue.global().async(execute: firstCapture)
        try #require(slowStarted.wait(timeout: .now() + 2) == .success)

        pointer.withLock { $0 = "second" }
        pipeline.handle(frame(2, device: 2, fingers: 4))
        pipeline.handle(frame(2.05, device: 2, fingers: 0))
        let rawFrames = pipeline.latestFrames()
        #expect(rawFrames[2]?.timestamp == 2.05)
        #expect(pipeline.liveSnapshot().frames == rawFrames)
        #expect(originalTargets.withLock { $0.isEmpty })
        pointer.withLock { $0 = "replacement" }
        resume.signal()
        for _ in 0..<2 { try #require(finished.wait(timeout: .now() + 2) == .success) }
        #expect(originalTargets.withLock { $0 } == ["first", "second"])
    }

    @Test func noMappingPreviewAndDisabledHaveDistinctTerminalEvents() throws {
        let results = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
        let received = DispatchSemaphore(value: 0)
        let pipeline = TouchPipeline { _, _, _ in
            Issue.record("These decisions should never capture a target")
            return { .sent }
        }
        pipeline.setEventHandler { event in
            results.withLock { $0.append(event.outcome) }
            received.signal()
        }
        for preview in [false, true] {
            pipeline.apply(.init(enabled: true, previewing: preview))
            pipeline.handle(frame(0, device: 1, fingers: 3))
            pipeline.handle(frame(0.05, device: 1, fingers: 0))
            #expect(pipeline.latestEventID() == 0)
        }
        let mapped: [GestureCore.Gesture: GestureAction] = [.threeFingerTap: .commandClick]
        let modes = [TouchPipeline.Settings(enabled: true, previewing: true, bindings: mapped),
                     .init(enabled: false, bindings: mapped),
                     .init(enabled: true, bindings: mapped, frontmostExcluded: true),
                     .init(enabled: false, previewing: true, bindings: mapped),
                     .init(enabled: false, previewing: true, bindings: mapped, frontmostExcluded: true)]
        for settings in modes {
            pipeline.apply(settings)
            pipeline.handle(frame(1, device: 1, fingers: 3))
            pipeline.handle(frame(1.05, device: 1, fingers: 0))
            try #require(received.wait(timeout: .now() + 2) == .success)
        }
        #expect(results.withLock { $0 } == [.preview, .disabled, .excludedApplication, .disabled, .excludedApplication])
    }

    @Test func exclusionKeepsMappedPhysicalClicksNativeEvenWhileListening() {
        let pipeline = TouchPipeline { _, _, _ in
            Issue.record("An excluded app cannot reserve a click action")
            return { .sent }
        }
        pipeline.apply(.init(enabled: true, debug: false, previewing: true,
                             bindings: [.threeFingerClick: .commandClick], frontmostExcluded: true,
                             optimizeThreeFingerDrag: true))
        pipeline.handle(frame(1, device: 1, fingers: 3))
        let press = TrackpadPress(device: 1, button: .left, id: 1, generation: pipeline.clickDeviceGeneration)
        #expect(!pipeline.handlePress(press, .down))
        #expect(!pipeline.handlePress(press, .up))
        #expect(pipeline.latestEventID() == 0)
    }

    @Test func enablingGesturesInsideAnExcludedAppKeepsTheExistingRecognition() throws {
        let pipeline = TouchPipeline { _, _, _ in
            Issue.record("An excluded application cannot reserve an action")
            return { .sent }
        }
        let received = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            #expect(event.outcome == .excludedApplication)
            received.signal()
        }
        var settings = TouchPipeline.Settings(bindings: [.threeFingerTap: .commandClick], frontmostExcluded: true)
        pipeline.apply(settings)
        pipeline.handle(frame(1, device: 1, fingers: 3))
        settings.enabled = true
        pipeline.apply(settings)
        pipeline.handle(frame(1.05, device: 1, fingers: 0))
        try #require(received.wait(timeout: .now() + 2) == .success)
    }

    @Test(arguments: [false, true])
    func rapidThreeFingerTapsProduceTwoImmediateCommandClicksWhenDoubleIsUnassigned(preview: Bool) throws {
        let pipeline = TouchPipeline { _, _, _ in { .sent } }
        let finished = DispatchSemaphore(value: 0)
        let events = OSAllocatedUnfairLock(initialState: [TouchPipeline.Event]())
        pipeline.setEventHandler { event in
            if event.outcome != .pending {
                events.withLock { $0.append(event) }
                finished.signal()
            }
        }
        pipeline.apply(.init(enabled: true, previewing: preview, bindings: [.threeFingerTap: .commandClick,
                             .twoAnchorTipTapLeft: .commandClick, .twoAnchorTipTapRight: .commandClick]))
        for (i, start) in [1.0, 1.1].enumerated() {
            pipeline.handle(frame(start, device: 1, fingers: 3))
            pipeline.handle(frame(start + 0.035, device: 1, fingers: 0))
            #expect(pipeline.latestEventID() == UInt64(i + 1)) // no double-tap timer is required
        }
        for _ in 0..<2 { try #require(finished.wait(timeout: .now() + 2) == .success) }
        #expect(events.withLock { $0.map(\.gesture) } == [.threeFingerTap, .threeFingerTap])
        #expect(events.withLock { $0.allSatisfy { $0.action == .commandClick && $0.outcome == (preview ? .preview : .sent) } })
    }

    @Test func anUnassignedPhysicalClickCanFlushAPreviousTapWithoutSwallowingTheButton() {
        let pipeline = TouchPipeline { _, _, _ in { .sent } }
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [
            .threeFingerTap: .commandClick, .threeFingerDoubleTap: .commandClick
        ]))
        pipeline.handle(frame(1, device: 1, fingers: 3))
        pipeline.handle(frame(1.05, device: 1, fingers: 0))
        pipeline.handle(frame(1.1, device: 1, fingers: 3))
        let press = TrackpadPress(device: 1, button: .left, id: 1, generation: pipeline.clickDeviceGeneration)
        #expect(!pipeline.handlePress(press, .down))
        #expect(pipeline.latestEventID() == 1)
        #expect(!pipeline.handlePress(press, .up))
        pipeline.handle(frame(1.15, device: 1, fingers: 0))
        #expect(pipeline.latestEventID() == 1)
    }

    @Test func removingLastDoubleBindingCancelsPendingTapAndDispatchesTheNextSingleOnLift() {
        let pipeline = TouchPipeline { _, _, _ in { .sent } }
        var settings = TouchPipeline.Settings(enabled: true,
                                              bindings: [.threeFingerTap: .commandClick, .threeFingerDoubleTap: .commandClick])
        pipeline.apply(settings)
        pipeline.handle(frame(1, device: 1, fingers: 3))
        #expect(pipeline.prepare(frame(1.05, device: 1, fingers: 0)) == nil)
        settings.bindings.removeValue(forKey: .threeFingerDoubleTap)
        pipeline.apply(settings)
        pipeline.handle(frame(2, device: 1, fingers: 3))
        let work = pipeline.prepare(frame(2.05, device: 1, fingers: 0))
        #expect(work != nil)
        work?()
        #expect(pipeline.latestEventID() == 1)
    }

    @Test(arguments: [false, true])
    func shorteningTheDoubleTapWindowReschedulesALiftedTapWithoutAnotherFrame(slider: Bool) {
        let pipeline = TouchPipeline { _, _, _ in { .sent } }
        let released = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            if event.recognized && event.gesture == .threeFingerTap { released.signal() }
        }
        var settings = TouchPipeline.Settings(enabled: true, bindings: [.threeFingerTap: .commandClick, .threeFingerDoubleTap: .commandClick])
        settings.tuning.doubleTapWindow = 30
        pipeline.apply(settings)
        pipeline.handle(frame(10, device: 1, fingers: 3))
        pipeline.handle(frame(10.05, device: 1, fingers: 0))
        #expect(released.wait(timeout: .now()) == .timedOut)

        settings.tuning.doubleTapWindow = 0.03
        if slider { pipeline.updateTuning(settings.tuning) } else { pipeline.apply(settings) }
        #expect(released.wait(timeout: .now() + 2) == .success)
    }

    @Test(arguments: [false, true])
    func liftedTapAwaitingDoubleDoesNotSurviveForegroundOrPermissionChange(changePermission: Bool) throws {
        let pipeline = TouchPipeline { _, _, _ in
            Issue.record("A completed tap migrated to a new delivery context")
            return { .sent }
        }
        var settings = TouchPipeline.Settings(enabled: true, bindings: [
            .threeFingerTap: .commandClick, .threeFingerDoubleTap: .commandClick
        ], frontmostPID: 10)
        settings.tuning.doubleTapWindow = 5
        pipeline.apply(settings)
        pipeline.handle(frame(1, device: 1, fingers: 3))
        pipeline.handle(frame(1.05, device: 1, fingers: 0))
        #expect(pipeline.latestEventID() == 0)
        if changePermission {
            settings.accessibilityTrusted = false
            pipeline.apply(settings)
            settings.accessibilityTrusted = true
            pipeline.apply(settings)
        } else {
            pipeline.updateFrontmostPID(20)
            pipeline.updateFrontmostPID(10)
        }
        pipeline.handle(frame(9, device: 1, fingers: 4))
        pipeline.handle(frame(9.05, device: 1, fingers: 0))
        #expect(pipeline.latestEventID() == 0) // the unrelated four-finger tap has no mapping
    }

    @Test func fingersHeldAcrossPreviewExitMustLiftBeforeTheyCanTriggerAgain() throws {
        let pipeline = TouchPipeline { _, _, _ in { .sent } }
        let decisions = OSAllocatedUnfairLock(initialState: [GestureCore.Gesture]())
        let reported = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            if event.recognized && event.outcome != .pending {
                decisions.withLock { $0.append(event.gesture) }
                reported.signal()
            }
        }
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [.threeFingerTap: .commandClick]))
        pipeline.handle(frame(10, device: 1, fingers: 3))
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerTap: .commandClick]))
        pipeline.handle(frame(10.02, device: 1, fingers: 3))
        pipeline.handle(frame(20, device: 2, fingers: 3))
        pipeline.handle(frame(20.04, device: 2, fingers: 0))
        pipeline.handle(frame(10.05, device: 1, fingers: 0))
        try #require(reported.wait(timeout: .now() + 3) == .success)
        #expect(decisions.withLock { $0 } == [.threeFingerTap])

        pipeline.handle(frame(11, device: 1, fingers: 3))
        pipeline.handle(frame(11.05, device: 1, fingers: 0))
        try #require(reported.wait(timeout: .now() + 3) == .success)
        #expect(decisions.withLock { $0 } == [.threeFingerTap, .threeFingerTap])
    }
}
