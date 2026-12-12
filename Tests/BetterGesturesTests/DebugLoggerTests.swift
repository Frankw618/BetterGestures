import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

struct DebugLoggerTests {
    enum Restart: CaseIterable { case rescan, toggle }

    private final class WeakSession {
        weak var value: DebugLogger.FrameSession?
        init(_ value: DebugLogger.FrameSession) { self.value = value }
    }

    @Test func aBlockedWriterRetainsOnlySessionsWithAnAcceptedFrame() throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let lastFrame = DispatchSemaphore(value: 0)
        let drained = DispatchSemaphore(value: 0)
        let logger = DebugLogger { line in
            if line == "pause" {
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            } else if line == "done" {
                drained.signal()
            } else if line.contains("#63 ") {
                lastFrame.signal()
            }
        }
        logger.enqueue("pause")
        defer { release.signal() }
        try #require(entered.wait(timeout: .now() + 2) == .success)
        let finger = TouchPoint(id: 1, phase: .touching, x: 0.3, y: 0.5)
        var sessions: [WeakSession] = []
        for i in 1...100 {
            let session = DebugLogger.FrameSession()
            sessions.append(WeakSession(session))
            logger.enqueue(TouchFrame(timestamp: Double(i), frameID: i, touches: [finger]), in: session)
        }
        // The blocked line already occupies the first of 64 slots.
        #expect(sessions.count { $0.value != nil } == 63)
        release.signal()
        try #require(lastFrame.wait(timeout: .now() + 2) == .success)
        logger.enqueue("done")
        try #require(drained.wait(timeout: .now() + 2) == .success)
        #expect(sessions.allSatisfy { $0.value == nil })
    }

    @Test(arguments: Restart.allCases)
    func queuedFramesKeepTheirSessionWhenLoggingRestarts(_ restart: Restart) throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let output = OSAllocatedUnfairLock(initialState: [String]())
        let logger = DebugLogger { line in
            switch line {
            case "pause":
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            case "done": done.signal()
            default: output.withLock { $0.append(line) }
            }
        }
        let pipeline = TouchPipeline(logger: logger)
        var settings = TouchPipeline.Settings(debug: true)
        pipeline.apply(settings)
        logger.enqueue("pause")
        defer { release.signal() }
        try #require(entered.wait(timeout: .now() + 2) == .success)
        let finger = TouchPoint(id: 1, phase: .touching, x: 0.3, y: 0.5)
        func frame(_ time: Int, pressed: Bool) -> TouchFrame {
            TouchFrame(timestamp: Double(time), frameID: time, deviceID: 1, touches: pressed ? [finger] : [])
        }
        pipeline.handle(frame(10, pressed: true))
        switch restart {
        case .rescan: pipeline.beginDeviceDrain(); pipeline.reset()
        case .toggle:
            settings.debug = false
            pipeline.apply(settings)
            settings.debug = true
            pipeline.apply(settings)
        }
        // Same physical ID, but its old start time and frame counter belong to the old session.
        pipeline.handle(frame(75, pressed: false))
        pipeline.handle(frame(80, pressed: true))
        pipeline.handle(frame(81, pressed: false))
        logger.enqueue("done")
        release.signal()
        try #require(done.wait(timeout: .now() + 2) == .success)
        let lines = output.withLock { $0 }
        #expect(lines.count == 3)
        #expect(lines.first?.contains("#10") == true)
        #expect(lines.last?.contains("duration=1000ms frames=1") == true)
    }
}

extension DebugLoggerTests {
    @Test func longestStepIncludesCaptureAndQueueWithoutAddingOverlappingIntervals() {
        var timing = RouteTiming(longest: .verify, duration: 0.012)
        timing.include(.capture, 0.035)
        timing.include(.queue, nil)
        #expect(timing.longest == .capture && timing.duration == 0.035)
        timing.include(.queue, 0.048)
        timing.include(.focus, 0.002)
        #expect(timing.longest == .queue && timing.duration == 0.048)
    }

    @Test @MainActor func diagnosticsAreScopedToOneLaunch() throws {
        let name = "BetterGesturesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(false, forKey: "enabled")
        for legacy: Bool? in [nil, false, true] {
            defaults.set(legacy, forKey: "debug")
            for flags in [[], ["--debugging"], ["--settings", "--debug"], []] {
                var settings = AppState.launchSettings(defaults: defaults, arguments: ["BetterGestures"] + flags)
                let requested = flags.contains("--debug")
                #expect(settings.debug == requested && settings.needsTouchFrames == requested)
                #expect(defaults.object(forKey: "debug") as? Bool == legacy)
                // No actual hardware, configuration, events or console output.
                let raw = OSAllocatedUnfairLock(initialState: false)
                let flushed = DispatchSemaphore(value: 0)
                let logger = DebugLogger { line in
                    if line.contains("pos(") { raw.withLock { $0 = true } }
                    if line == "flush" { flushed.signal() }
                }
                let trace = OSAllocatedUnfairLock<Bool?>(initialState: nil)
                let pipeline = TouchPipeline(logger: logger, captureAction: { _, context, _ in
                    trace.withLock { $0 = context.trace != nil }
                    return { .sent }
                })
                settings.enabled = true
                settings.bindings = [.threeFingerTap: .commandClick]
                pipeline.apply(settings)
                let fingers = (1...3).map { TouchPoint(id: $0, phase: .touching, x: Double($0)/4, y: 0.6) }
                pipeline.handle(.init(timestamp: 1, touches: fingers))
                pipeline.handle(.init(timestamp: 1.04, touches: []))
                logger.enqueue("flush")
                try #require(flushed.wait(timeout: .now() + 2) == .success)
                #expect(raw.withLock { $0 } == requested && trace.withLock { $0 } == requested)
            }
        }
    }

    @Test func dailyFailuresAndSlowSuccessesContainStagesButNoRecordedKey() throws {
        let action = try GestureAction(parsing: "focus+control+keycode:37")
        var event = GestureEvent(id: 1, date: Date(), gesture: .tipTapRight, action: action,
                                 outcome: .sent, timing: .init(recognition: 0.001, delivery: 0.099))
        func line(_ stage: RouteStage = .send, debug: Bool = false) -> String? {
            GestureActionDispatcher.logLine(event, debug: debug, stage: stage)
        }
        for quiet: GestureOutcome in [.sent, .close(.alreadyFocused), .close(.restored), .close(.targetStillVisible)] {
            event.outcome = quiet
            #expect(line() == nil)
            #expect(line(debug: true)?.contains(action.text) == true)
        }
        event.timing.delivery = 0.1
        #expect(line()?.contains("delivery=100.00ms") == true)
        event.timing.delivery = 0.01
        event.timing.focusReturn = 0.15
        #expect(line(.restore)?.contains("return=150.00ms") == true)
        event.timing.focusReturn = nil
        for failure: GestureOutcome in [.cancelled, .timedOut, .permissionDenied, .targetUnavailable,
            .targetChanged, .focusFailed, .eventCreationFailed, .close(.originUnavailable), .close(.restoreFailed),
            .close(.unconfirmed), .closeNotSent(.cancelled, .restored)] {
            event.outcome = failure
            let output = try #require(line(.activation))
            #expect(output.contains("stage=activation") && output.contains(failure.receiptName))
            #expect(!output.contains("keycode") && !output.contains("control"))
        }
        event.outcome = .pending
        #expect(line(debug: true) == nil)
    }

    @Test func aFailedFocusKeepsItsLastStageWithoutAllocatingATrace() {
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: nil, requiresOriginalForeground: false,
                                    isCurrent: { true })
        let check = DispatchCheck(context, .now() + .seconds(1))
        let outcome = ShortcutRouter.postFocusedShortcut(.commandW, check: check, heldFlags: { [] },
            focus: { _, _ in context.enter(.activation); return false },
            trusted: { true }, post: { _ in Issue.record("Unexpected post") })
        #expect(outcome == .focusFailed && context.stage == .activation && context.trace == nil)
    }
}

extension DebugLoggerTests {
    @Test func durationOfTheSlowestRouteStepSurvivesLaterStepsAndFocusReturn() throws {
        let t = DispatchTime.now()
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: nil, requiresOriginalForeground: false, isCurrent: { true })
        context.enter(.resolve, at: t)
        context.enter(.focus, at: t + .milliseconds(5))
        context.enter(.activation, at: t + .milliseconds(8))
        context.enter(.activation, at: t + .milliseconds(41))
        context.enter(.verify, at: t + .milliseconds(111))
        context.enter(.send, at: t + .milliseconds(123))
        let route = context.routeTiming(at: t + .milliseconds(124))
        #expect(route.longest == .activation)
        #expect(abs(route.duration - 0.103) < 1e-7)
        let timing = GestureTiming(recognition: 0.0001, focusReturn: 0.03, delivery: 0.124, route: route)
        let e = GestureEvent(id: 1, date: Date(), gesture: .twoAnchorTipTapLeft, action: .focusedShortcut(.commandW),
                             outcome: .close(.restored), timing: timing)
        let line = try #require(GestureActionDispatcher.logLine(e, debug: false, stage: .restore))
        #expect(line.contains("stage=restore") && line.contains("longest=activation") && line.contains("103.00ms"))
        #expect(!line.contains("cmd+w") && !line.contains("window="))
    }

    @Test func stalledFocusIsDistinguishableFromAnUnresolvedTarget() throws {
        let t = DispatchTime.now()
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: nil, requiresOriginalForeground: false, isCurrent: { true })
        context.recordFocusWait(.different, at: t)
        context.recordFocusWait(.unavailable(.axError(-25204)), at: t + .milliseconds(15))
        context.recordPresence(.offscreen)
        let route = context.routeTiming(at: t + .milliseconds(483))
        #expect(route.focusPolls == 2 && route.longest == .focusWait)
        let e = GestureEvent(id: 2, date: Date(), gesture: .tipTapRight, action: .focusedShortcut(.commandW),
                             outcome: .timedOut, timing: .init(recognition: 0.001, delivery: 0.5, route: route))
        let line = try #require(GestureActionDispatcher.logLine(e, debug: false, stage: context.stage))
        #expect(line.contains("stage=focusWait") && line.contains("polls=2") && line.contains("-25204"))
        #expect(line.contains("presence=offscreen"))
        #expect(context.trace == nil)
    }
}
