import CoreGraphics
import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

/// Exercise the real router and click event objects. Both event sinks are memory-only.
@Suite(.serialized)
struct RouteReplayTests {
    enum Scenario: CaseIterable, Sendable {
        case stable, slowHit, windowChange, stackChange, stackDuringHit, foregroundDuringHit, deadline
        case cancelledDuringHit, permissionLostDuringHit, unavailable
    }

    struct State {
        var hits = 0
        var reads = 0
        var edges: [CGEventType] = []
        var valid = true
    }

    @Test(arguments: Scenario.allCases)
    func clickChecksTheFinalStackAndRecipient(scenario: Scenario) {
        let point = CGPoint(x: 10, y: 20)
        let state = OSAllocatedUnfairLock(initialState: State())
        let target = PendingWindowShortcut.Window(id: 11, pid: 42)
        let finishedHit: @Sendable () -> Bool = { state.withLock { $0.hits >= 2 } }
        // Other suites deliberately stall DispatchQueue.main. Isolate these simulated
        // AppKit reads by default. Run the same cases alone on main for desktop acceptance.
        let queue = ProcessInfo.processInfo.environment["BG_REPLAY_ON_MAIN"] == "1"
            ? DispatchQueue.main : DispatchQueue(label: "test.bettergestures.click-hit")
        let click = CommandClickSender(stack: { _ in
            state.withLock { s in
                s.reads += 1
                let changed = (scenario == .stackChange && s.reads > 1) ||
                    (scenario == .stackDuringHit && s.hits >= 2)
                return changed ? [.init(id: 19, pid: 42), target] : [target]
            }
        }, capture: { position, check in
            captureBeforeDeadline(on: queue, until: check.deadline, while: check.current) {
                #expect(position == point)
                let index = state.withLock { $0.hits += 1; return $0.hits }
                if scenario == .unavailable { return nil }
                if index == 2 && scenario == .slowHit { Thread.sleep(forTimeInterval: 0.075) }
                return PointerClickTarget(window: index == 2 && scenario == .windowChange ? 19 : 11,
                                          foregroundPID: 42, foregroundBundleID: "test")
            }
        }, trusted: { scenario != .permissionLostDuringHit || !finishedHit() },
        foreground: { (scenario == .foregroundDuringHit && finishedHit() ? 84 : 42, "test") },
        post: { event in
            let edge = event.type
            let valid = event.flags == .maskCommand && event.location == point &&
                event.getIntegerValueField(.mouseEventClickState) == 1 &&
                event.getIntegerValueField(.eventSourceUserData) == CommandClickSender.eventTag
            state.withLock { s in
                s.edges.append(edge)
                s.valid = s.valid && valid
            }
        })
        var simulated = click
        if scenario == .deadline {
            // Hold the second lookup off the main queue so parallel UI tests remain responsive.
            simulated.capture = { pos, check in
                if !state.withLock({ $0.hits == 1 }) { return click.capture(pos, check) }
                return captureBeforeDeadline(on: .global(), until: check.deadline, while: check.current) {
                    state.withLock { $0.hits += 1 }
                    Thread.sleep(forTimeInterval: 0.60)
                    return PointerClickTarget(window: 11, foregroundPID: 42, foregroundBundleID: "test")
                }
            }
        }
        let sender = ShortcutSender(router: .init(coordinator: .init(), click: simulated, point: { point }))
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 42, requiresOriginalForeground: true,
                                    isCurrent: { scenario != .cancelledDuringHit || !finishedHit() })
        let result = sender.prepare(.commandClick, context, .now() + .milliseconds(500))()
        let expected: GestureOutcome = switch scenario {
        case .stable, .slowHit: .sent
        case .deadline: .timedOut
        case .cancelledDuringHit: .cancelled
        case .permissionLostDuringHit: .permissionDenied
        case .unavailable: .targetUnavailable
        default: .targetChanged
        }
        let observed = state.withLock { $0 }
        #expect(result == expected)
        #expect(observed.valid)
        #expect(observed.edges == (expected == .sent ? [.leftMouseDown, .leftMouseUp] : []))
        #expect(observed.hits == (scenario == .unavailable ? 1 : 2))
    }

    enum Change: CaseIterable { case revoked, excluded, disappeared }
    @Test(arguments: Change.allCases, [true, false])
    func aChangeDuringFinalFocusReadBlocksEveryEdge(change: Change, borrowing: Bool) {
        var changed = false
        var edges: [CGEventType] = []
        let context = ActionContext(excludedBundleIDs: ["excluded"], frontmostPID: 12,
                                    requiresOriginalForeground: false, isCurrent: { true })
        let result = ShortcutRouter.postFocusedShortcut(.init(modifiers: .command, keyCode: 17),
            check: .init(context, .now() + .seconds(1)), heldFlags: { borrowing ? .maskCommand : [] },
            focus: { _, _ in true }, verifyRoute: { changed = true; return change != .disappeared },
            trusted: { !changed || change != .revoked },
            foreground: { (12, changed && change == .excluded ? "excluded" : "receiver") },
            post: { edges.append($0.type) })
        #expect(changed)
        #expect(edges.isEmpty)
        let expected: GestureOutcome = switch change {
        case .revoked: .permissionDenied
        case .excluded: .excludedApplication
        case .disappeared: .targetChanged
        }
        #expect(result == expected)
    }

    @Test func isolatedDispatchersInvalidateOnlyTheirOwnSession() throws {
        let cancelled = OSAllocatedUnfairLock(initialState: [Int]())
        let delivered = DispatchGroup()
        let results = OSAllocatedUnfairLock(initialState: [UInt64: GestureOutcome]())
        func make(_ index: Int) -> GestureActionDispatcher {
            let sender = ShortcutSender(prepare: { _, context, _ in
                #expect(context.trace == nil)
                #expect(context.closeCompletion == nil)
                return { .sent }
            }, invalidate: { cancelled.withLock { $0.append(index) } })
            let dispatcher = GestureActionDispatcher(lifetime: .seconds(1), sender: sender, logger: DebugLogger())
            dispatcher.setEventHandler { event in
                results.withLock { $0[event.id] = event.outcome }
                delivered.leave()
            }
            return dispatcher
        }
        let a = make(1), b = make(2)
        let action = GestureAction.shortcut(.commandW)
        func reserve(_ id: UInt64, _ dispatcher: GestureActionDispatcher) -> @Sendable () -> Void {
            let event = GestureEvent(id: id, date: Date(), gesture: .threeFingerTap, action: action,
                                     outcome: .pending, timing: .init(recognition: 0))
            delivered.enter()
            return dispatcher.reserve(event, action: action, recognizedAt: .now(), excludedBundleIDs: [], debug: false)
        }
        let old = reserve(1, a), other = reserve(2, b)
        a.invalidateActions()
        old()
        other()
        reserve(3, a)()
        try #require(delivered.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(cancelled.withLock { $0 } == [1])
        #expect(results.withLock { $0 } == [1: .cancelled, 2: .sent, 3: .sent])
    }
}

extension RouteReplayTests {
    @Test func eventSourceFailureNeverClaimsModifiers() {
        var started = false
        let sent = KeyboardEventSender.postShortcut(.commandW, heldFlags: [],
            beforeModifiers: { started = true; return true }, makeSource: { nil },
            post: { _ in started = true })
        #expect(!sent)
        #expect(!started)
    }

    @Test(arguments: [true, false])
    func recognitionToReturnPublishesOneFinalRow(cancel: Bool) throws {
        let events = OSAllocatedUnfairLock(initialState: [GestureEvent]())
        let done = DispatchSemaphore(value: 0)
        let sends = OSAllocatedUnfairLock(initialState: 0)
        let sender = ShortcutSender(prepare: { _, context, _ in
            #expect(context.trace != nil)
            return {
                sends.withLock { $0 += 1 }
                context.closeCompletion?(.close(.restored))
                context.closeCompletion?(.close(.restoreFailed))
                return .pending
            }
        }, invalidate: {})
        let pipeline = TouchPipeline(logger: .init(writeLine: { _ in }), sender: sender)
        pipeline.setEventHandler { event in
            events.withLock { $0.append(event) }
            if event.outcome != .pending { done.signal() }
        }
        let settings = TouchPipeline.Settings(enabled: true, debug: true, bindings: [.threeFingerTap: .focusedShortcut(.commandW)])
        pipeline.apply(settings)
        let touches = (1...3).map { TouchPoint(id: $0, phase: .touching, x: Double($0) * 0.15, y: 0.5) }
        pipeline.handle(TouchFrame(timestamp: 1, deviceID: 1, touches: touches))
        let capture = try #require(pipeline.prepare(TouchFrame(timestamp: 1.05, deviceID: 1, touches: [])))
        if cancel { pipeline.apply(.init()) }
        capture()
        try #require(done.wait(timeout: .now() + 2) == .success)
        let rows = events.withLock { $0 }
        #expect(rows.map(\.outcome) == [.pending, cancel ? .cancelled : .close(.restored)])
        #expect(rows.first?.id == rows.last?.id)
        #expect((rows.last?.timing.focusReturn != nil) == !cancel)
        #expect(sends.withLock { $0 } == (cancel ? 0 : 1))
    }
}
