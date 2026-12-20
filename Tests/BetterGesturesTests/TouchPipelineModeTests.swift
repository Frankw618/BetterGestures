import Dispatch
import CoreGraphics
import Foundation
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

    @Test(arguments: [true, false], [true, false])
    func routeChangesCancelQueuedKeysButKeepSettledAnchors(initialFocus: Bool, changeHover: Bool) throws {
        let posted = OSAllocatedUnfairLock(initialState: [GestureAction]())
        let finished = DispatchSemaphore(value: 0)
        let pipeline = TouchPipeline(captureAction: { action, _, _ in
            { posted.withLock { $0.append(action) }; return .sent }
        })
        pipeline.setEventHandler { event in if event.outcome != .pending { finished.signal() } }
        var settings = TouchPipeline.Settings(enabled: true, bindings: [
            .twoAnchorTipTapRight: initialFocus ? .focusedShortcut(.commandW) : .shortcut(.commandW)
        ])
        pipeline.apply(settings)
        pipeline.handle(frame(1.00, device: 1, fingers: 2))
        pipeline.handle(frame(1.20, device: 1, fingers: 3))
        let old = try #require(pipeline.prepare(frame(1.25, device: 1, fingers: 2)))
        if changeHover { settings.hoverEnabled = true }
        else { settings.bindings[.twoAnchorTipTapRight] = initialFocus ? .shortcut(.commandW) : .focusedShortcut(.commandW) }
        pipeline.apply(settings)
        old()
        try #require(finished.wait(timeout: .now() + 1) == .success)
        #expect(posted.withLock { $0.isEmpty })
        pipeline.handle(frame(1.26, device: 1, fingers: 3))
        pipeline.handle(frame(1.30, device: 1, fingers: 2))
        try #require(finished.wait(timeout: .now() + 1) == .success)
        #expect(posted.withLock { $0 } == Array(settings.bindings.values))
    }

    @Test @MainActor func closeReturnDefaultsOnAndKeepsAnExplicitChoiceAcrossLaunches() throws {
        let name = "BetterGesturesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        func read() -> Bool {
            AppState.launchSettings(defaults: defaults, arguments: ["BetterGestures"]).restoreFocusAfterClose
        }
        #expect(read())
        #expect(defaults.persistentDomain(forName: name)?["restoreFocusAfterClose"] == nil)
        defaults.set(true, forKey: "focusOnMissionControl")
        defaults.set(false, forKey: "focusOnAppExpose")
        for enabled in [false, true] {
            defaults.set(enabled, forKey: "restoreFocusAfterClose")
            #expect(read() == enabled)
            #expect(defaults.bool(forKey: "focusOnMissionControl"))
            #expect(!defaults.bool(forKey: "focusOnAppExpose"))
        }
    }

    @Test func togglingReturnOnlyRetiresTheEarlierFocusedClose() throws {
        let contexts = OSAllocatedUnfairLock(initialState: [ActionContext]())
        let sends = OSAllocatedUnfairLock(initialState: [GestureAction]())
        let events = OSAllocatedUnfairLock(initialState: [GestureEvent]())
        let done = DispatchSemaphore(value: 0)
        let pipeline = TouchPipeline(captureAction: { action, context, _ in
            contexts.withLock { $0.append(context) }
            return {
                sends.withLock { $0.append(action) }
                guard let finish = context.closeCompletion else { return .sent }
                finish(.close(.targetStillVisible))
                return .pending
            }
        }, hardwareButtonDown: { _ in false })
        pipeline.setEventHandler { event in
            if event.outcome != .pending { events.withLock { $0.append(event) }; done.signal() }
        }
        let close = GestureAction.focusedShortcut(.commandW)
        var settings = TouchPipeline.Settings(enabled: true, bindings: [.threeFingerTap: close], frontmostPID: 11)
        pipeline.apply(settings)
        for i in 0..<3 {
            let t = 1.0 + Double(i)
            pipeline.handle(frame(t, device: 1, fingers: 3))
            // A preference-only change must not reset contacts already down.
            settings.restoreFocusAfterClose = i != 1
            pipeline.apply(settings)
            pipeline.handle(frame(t + 0.05, device: 1, fingers: 0))
            try #require(done.wait(timeout: .now() + 1) == .success)
        }
        let saved = contexts.withLock { $0 }
        try #require(saved.count == 3)
        #expect(saved.map { $0.returnIsCurrent() } == [false, false, true])
        #expect(saved.map { $0.closeCompletion != nil } == [true, false, true])
        #expect(saved.allSatisfy { $0.isCurrent() })
        #expect(sends.withLock { $0 } == [close, close, close])
        #expect(events.withLock { $0.map(\.outcome) } == [.close(.targetStillVisible), .sent, .close(.targetStillVisible)])
        #expect(events.withLock { $0.map { $0.timing.focusReturn != nil } } == [true, false, true])
    }

    @Test func changingCloseReturnPreservesUnrelatedQueuedActions() throws {
        let actions: [GestureAction] = [.shortcut(.commandW), try .init(parsing: "focus+cmd+t"),
                                       try .init(parsing: "focus+cmd+shift+w"), .commandClick]
        for action in actions {
            let done = DispatchSemaphore(value: 0)
            let pipeline = TouchPipeline(captureAction: { received, context, _ in
                #expect(action == received && context.closeCompletion == nil)
                return { #expect(context.isCurrent()); return .sent }
            }, hardwareButtonDown: { _ in false })
            pipeline.setEventHandler { event in
                if event.outcome != .pending { #expect(event.outcome == .sent); done.signal() }
            }
            var settings = TouchPipeline.Settings(enabled: true, bindings: [.threeFingerTap: action], frontmostPID: 11)
            pipeline.apply(settings)
            pipeline.handle(frame(1, device: 1, fingers: 3))
            let work = try #require(pipeline.prepare(frame(1.05, device: 1, fingers: 0)))
            settings.restoreFocusAfterClose = false
            pipeline.apply(settings)
            work()
            try #require(done.wait(timeout: .now() + 1) == .success)
        }
    }

    @Test(arguments: QueuedChange.allCases)
    func commandClickStillChecksItsOriginalContextOnTheSendingQueue(change: QueuedChange) throws {
        let finished = DispatchSemaphore(value: 0)
        let clicks = OSAllocatedUnfairLock(initialState: [CGEventType]())
        let outcomes = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
        let livePID: pid_t = change == .freshForegroundDiffers ? 20 : 10
        let click = CommandClickSender(stack: { _ in [] }, capture: { _, _ in
            { PointerClickTarget(window: 11, foregroundPID: 10, foregroundBundleID: "allowed") }
        }, trusted: { change != .freshPermissionDenied }, foreground: {
            (livePID, change == .freshForegroundExcluded ? "excluded" : "allowed")
        }, inputStamp: { .init(leftDown: 0, rightDown: 0, otherDown: 0, keyDown: 0) },
        postPair: { down, up in
            let edges = [down.type, up.type]
            clicks.withLock { $0.append(contentsOf: edges) }
            return true
        })
        let router = ShortcutRouter(coordinator: .init(), click: click, point: { .zero })
        let pipeline = TouchPipeline(sender: .init(router: router), hardwareButtonDown: { _ in false })
        pipeline.setEventHandler { event in
            if event.outcome != .pending {
                outcomes.withLock { $0.append(event.outcome) }
                finished.signal()
            }
        }
        var settings = TouchPipeline.Settings(enabled: true, bindings: [.threeFingerTap: .commandClick],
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
        #expect(clicks.withLock { $0 } == (change == .none ? [.leftMouseDown, .leftMouseUp] : []))
    }

    enum ButtonOrigin: CaseIterable { case external, duringHit, mappedPress }

    @Test(arguments: ButtonOrigin.allCases, [0, 1, 2, 7, 31])
    func commandClickOnlyReplacesItsOwnCapturedButton(origin: ButtonOrigin, index: Int) throws {
        let held = OSAllocatedUnfairLock(initialState: origin != .duringHit)
        let mapped = origin == .mappedPress
        let button: CGMouseButton = index == 1 ? .right : .left
        let clicks = OSAllocatedUnfairLock(initialState: [CGEventType]())
        let result = OSAllocatedUnfairLock<GestureOutcome?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        let click = CommandClickSender(stack: { _ in [.init(id: 11, pid: 10)] }, capture: { _, _ in {
            if origin == .duringHit { held.withLock { $0 = true } }
            return .init(window: 11, foregroundPID: 10, foregroundBundleID: "allowed")
        } }, trusted: { true }, foreground: { (10, "allowed") },
        inputStamp: { .init(leftDown: 1, rightDown: 1, otherDown: 0, keyDown: 0) },
        website: { _, _, _ in .ordinary },
        postPair: { down, up in
            let edges = [down.type, up.type]
            clicks.withLock { $0.append(contentsOf: edges) }
            return true
        })
        let router = ShortcutRouter(coordinator: .init(), click: click, point: { .zero })
        let pipeline = TouchPipeline(sender: .init(router: router),
                                     hardwareButtonDown: { $0 == button && (mapped || index < 2 && held.withLock { $0 }) },
                                     pressedMouseButtons: { held.withLock { $0 ? 1 << index : 0 } })
        pipeline.setEventHandler { event in
            guard event.outcome != .pending else { return }
            result.withLock { $0 = event.outcome }
            done.signal()
        }
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerTap: .commandClick, .threeFingerClick: .commandClick],
                             frontmostPID: 10))
        pipeline.handle(frame(1, device: 1, fingers: 3))
        if mapped {
            #expect(pipeline.handlePress(.init(device: 1, button: button, id: 1, generation: 0), .down))
        } else {
            pipeline.handle(frame(1.05, device: 1, fingers: 0))
        }
        try #require(done.wait(timeout: .now() + 1) == .success)
        let allowed = mapped && index < 2
        #expect(result.withLock { $0 } == (allowed ? .sent : .targetChanged))
        #expect(clicks.withLock { $0 } == (allowed ? [.leftMouseDown, .leftMouseUp] : []))
    }

    @Test(arguments: [GestureCore.Gesture.tipTapLeft, .tipTapRight, .twoAnchorTipTapLeft, .twoAnchorTipTapRight])
    func directTipTapSurvivesForegroundChangesAndHasNoWindowDeadline(gesture: GestureCore.Gesture) throws {
        let two = gesture == .twoAnchorTipTapLeft || gesture == .twoAnchorTipTapRight
        let left = gesture == .tipTapLeft || gesture == .twoAnchorTipTapLeft
        let chord = try KeyShortcut(parsing: two ? (left ? "cmd+w" : "cmd+t") : (left ? "cmd+[" : "cmd+]"))
        let done = DispatchSemaphore(value: 0)
        let events = OSAllocatedUnfairLock(initialState: [GestureEvent]())
        let posted = OSAllocatedUnfairLock(initialState: [CGEventType]())
        let router = ShortcutRouter(coordinator: .init(), point: {
            Issue.record("Direct TipTap read the pointer")
            return nil
        }, postGlobal: { event in
            let type = event.type
            if type == .keyDown || type == .keyUp {
                #expect(event.getIntegerValueField(.keyboardEventKeycode) == Int64(chord.keyCode))
                #expect(event.flags == .maskCommand)
                posted.withLock { $0.append(type) }
            }
        })
        let pipeline = TouchPipeline(actionLifetime: .milliseconds(0), captureAction: { action, context, deadline in
            #expect(action == .shortcut(chord))
            #expect(!context.requiresOriginalForeground)
            #expect(context.frontmostPID == nil)
            #expect(context.closeCompletion == nil)
            #expect(deadline == .distantFuture)
            return router.capture(action, context: context, until: deadline)
        }, hardwareButtonDown: { _ in false })
        pipeline.setEventHandler { event in
            events.withLock { $0.append(event) }
            if event.outcome != .pending { done.signal() }
        }
        pipeline.apply(.init(enabled: true, bindings: [gesture: .shortcut(chord)],
                             excludedBundleIDs: ["excluded"], frontmostPID: 10))
        let anchors = frame(1, device: 1, fingers: two ? 2 : 1)
        let tap = TouchPoint(id: 2, phase: .touching, x: left ? 0.1 : 0.6, y: 0.5)
        pipeline.handle(anchors)
        pipeline.handle(.init(timestamp: 1.3, deviceID: 1, touches: anchors.touches + [tap]))
        let work = try #require(pipeline.prepare(frame(1.35, device: 1, fingers: two ? 2 : 1)))
        pipeline.updateFrontmostPID(20)
        pipeline.updateFrontmostPID(left ? 10 : nil)
        work()
        try #require(done.wait(timeout: .now() + 2) == .success)
        let results = events.withLock { $0 }
        #expect(results.map(\.outcome) == [.pending, .sent])
        #expect(results.allSatisfy { $0.gesture == gesture && $0.action == .shortcut(chord) })
        #expect(posted.withLock { $0 } == [.keyDown, .keyUp])
    }

    @Test(arguments: [QueuedChange.disableAndEnable, .enterAndLeavePreview, .enterAndLeaveExcludedApp,
                      .removeAndRestoreBinding, .revokeAndRestorePermission, .resetDevices])
    func modeChangesStillDiscardOldDirectShortcuts(change: QueuedChange) throws {
        let done = DispatchSemaphore(value: 0)
        let router = ShortcutRouter(coordinator: .init(), postGlobal: { _ in Issue.record("Stale key") })
        let pipeline = TouchPipeline(sender: .init(router: router), hardwareButtonDown: { _ in false })
        pipeline.setEventHandler { event in
            if event.outcome == .pending { return }
            #expect(event.outcome == .cancelled)
            done.signal()
        }
        var settings = TouchPipeline.Settings(enabled: true, bindings: [.threeFingerTap: .shortcut(.commandW)])
        let original = settings
        pipeline.apply(original)
        pipeline.handle(frame(1, device: 1, fingers: 3))
        let work = try #require(pipeline.prepare(frame(1.05, device: 1, fingers: 0)))
        switch change {
        case .disableAndEnable: settings.enabled = false
        case .enterAndLeavePreview: settings.previewing = true
        case .enterAndLeaveExcludedApp: settings.frontmostExcluded = true
        case .removeAndRestoreBinding: settings.bindings.removeAll()
        case .revokeAndRestorePermission: settings.accessibilityTrusted = false
        case .resetDevices: pipeline.reset()
        default: Issue.record("Unexpected change")
        }
        pipeline.apply(settings)
        pipeline.apply(original)
        work()
        try #require(done.wait(timeout: .now() + 2) == .success)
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

    @Test(arguments: [GestureCore.Gesture.twoAnchorTipTapLeft, .twoAnchorTipTapRight,
                      .threeAnchorTipTapLeft, .threeAnchorTipTapRight],
          [GestureOutcome.preview, .sent, .cancelled])
    func mappedTipTapRequestsOnePulseOnLiftBeforeTargetCapture(gesture: GestureCore.Gesture, final: GestureOutcome) throws {
        let received = DispatchSemaphore(value: 0)
        let events = OSAllocatedUnfairLock(initialState: [TouchPipeline.Event]())
        let pipeline = TouchPipeline(actionLifetime: .seconds(5)) { _, _, _ in { .sent } }
        pipeline.setEventHandler { event in
            events.withLock { $0.append(event) }
            received.signal()
        }
        let three = gesture == .threeAnchorTipTapLeft || gesture == .threeAnchorTipTapRight
        let left = gesture == .twoAnchorTipTapLeft || gesture == .threeAnchorTipTapLeft
        let fingers = three ? 3 : 2
        // Ordinary shortcuts, as in the physical F19/F20 trial, must also get a pulse.
        let action = try GestureAction(parsing: three ? "keycode:80" : "focus+cmd+w")
        var settings = TouchPipeline.Settings(enabled: true, previewing: final == .preview, bindings: [gesture: action])
        pipeline.apply(settings)
        let anchors = frame(1, device: 1, fingers: fingers)
        let tapper = TouchPoint(id: fingers, phase: .touching, x: left ? 0.1 : 0.6, y: 0.5)
        pipeline.handle(anchors)
        pipeline.handle(.init(timestamp: 1.3, deviceID: 1, touches: anchors.touches + [tapper]))
        #expect(pipeline.latestEventID() == 0)
        let work = pipeline.prepare(frame(1.35, device: 1, fingers: fingers))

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
        for gesture in [GestureCore.Gesture.twoAnchorTipTapLeft, .twoAnchorTipTapRight,
                        .threeAnchorTipTapLeft, .threeAnchorTipTapRight] {
            #expect(!requestsFeedback(gesture, nil, .pending))
            #expect(!requestsFeedback(gesture, nil, .preview))
            for action in [GestureAction.shortcut(chord), .focusedShortcut(chord), .commandClick] {
                #expect(requestsFeedback(gesture, action, .pending))
                #expect(requestsFeedback(gesture, action, .preview))
                for outcome in [GestureOutcome.disabled, .excludedApplication, .permissionDenied, .rejected(.anchorLifted),
                                .cancelled, .timedOut, .sent, .close(.restored)] {
                    #expect(!requestsFeedback(gesture, action, outcome))
                }
            }
        }
        for action in [GestureAction.focusedShortcut(chord), .commandClick] {
            #expect(!requestsFeedback(.threeFingerTap, action, .pending))
            #expect(!requestsFeedback(.threeFingerTap, action, .preview))
            #expect(!requestsFeedback(.threeFingerTap, action, .targetChanged))
            #expect(requestsFeedback(.threeFingerTap, action, .sent))
        }
        #expect(!requestsFeedback(.threeFingerTap, .shortcut(chord), .sent))
    }

    @Test func previewTapIsFinalOnLiftEvenWhenSettingsImmediatelyLeavesTheForeground() {
        let pipeline = TouchPipeline { _, _, _ in
            Issue.record("A preview tap was dispatched")
            return { .sent }
        }
        var settings = TouchPipeline.Settings(enabled: true, previewing: true, bindings: [.threeFingerTap: .commandClick])
        pipeline.apply(settings)
        pipeline.handle(frame(10, device: 1, fingers: 3))
        #expect(pipeline.prepare(frame(10.05, device: 1, fingers: 0)) == nil)
        #expect(pipeline.latestEventID() == 1)
        settings.previewing = false
        pipeline.apply(settings)
        #expect(pipeline.latestEventID() == 1)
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
        DispatchQueue(label: "test.bettergestures.first-capture").async(execute: firstCapture)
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
    func rapidThreeFingerTapsProduceTwoImmediateCommandClicks(preview: Bool) throws {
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
            #expect(pipeline.latestEventID() == UInt64(i + 1))
        }
        for _ in 0..<2 { try #require(finished.wait(timeout: .now() + 2) == .success) }
        #expect(events.withLock { $0.map(\.gesture) } == [.threeFingerTap, .threeFingerTap])
        #expect(events.withLock { $0.allSatisfy { $0.action == .commandClick && $0.outcome == (preview ? .preview : .sent) } })
    }

    @Test func anUnassignedPhysicalClickPassesAfterACompletedTapWithoutRepeatingIt() {
        let pipeline = TouchPipeline { _, _, _ in { .sent } }
        pipeline.apply(.init(enabled: true, previewing: true, bindings: [
            .threeFingerTap: .commandClick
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
