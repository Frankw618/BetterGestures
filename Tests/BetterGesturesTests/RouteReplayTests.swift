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
        case stable, slowHit, windowChange, stackChange, stackDuringHit, foregroundDuringHit
        case deadline, queuedDeadline
        case cancelledDuringHit, permissionLostDuringHit, unavailable, pressDuringPoint, pressDuringHit, keyboardDuringHit
    }

    struct State {
        var capturedPoint = false
        var finalRequested = false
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
        inputStamp: {
            .init(leftDown: scenario == .pressDuringPoint && state.withLock({ $0.capturedPoint }) ? 2 : 1,
                  rightDown: 2, otherDown: scenario == .pressDuringHit && finishedHit() ? 4 : 3,
                  keyDown: scenario == .keyboardDuringHit && finishedHit() ? 6 : 5)
        },
        website: { _, _, _ in .ordinary },
        postPair: { down, up in
            for event in [down, up] {
                let edge = event.type
                let valid = event.flags == .maskCommand && event.location == point &&
                    event.getIntegerValueField(.mouseEventClickState) == 1 &&
                    event.getIntegerValueField(.eventSourceUserData) == CommandClickSender.eventTag
                state.withLock { s in
                    s.edges.append(edge)
                    s.valid = s.valid && valid
                }
            }
            return true
        })
        // Model the two ways a final read can time out without relying on
        // scheduling order on the global queue. In both cases the router
        // must return before we let the query finish, without emitting a click.
        let finalQueue = DispatchQueue(label: "test.bettergestures.final-read")
        let release = DispatchSemaphore(value: 0)
        let expiring = scenario == .deadline || scenario == .queuedDeadline
        var simulated = click
        if expiring {
            simulated.capture = { pos, check in
                if !state.withLock({ $0.hits == 1 }) { return click.capture(pos, check) }
                state.withLock { $0.finalRequested = true }
                let stall: @Sendable () -> Void = {
                    #expect(release.wait(timeout: check.deadline + .seconds(2)) == .success)
                }
                if scenario == .queuedDeadline { finalQueue.async(execute: stall) }
                return captureBeforeDeadline(on: finalQueue, until: check.deadline, while: check.current) {
                    state.withLock { $0.hits += 1 }
                    if scenario == .deadline { stall() }
                    return PointerClickTarget(window: 11, foregroundPID: 42, foregroundBundleID: "test")
                }
            }
        }
        let sender = ShortcutSender(router: .init(coordinator: .init(), click: simulated, point: {
            state.withLock { $0.capturedPoint = true }
            return point
        }))
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 42, requiresOriginalForeground: true,
                                    isCurrent: { scenario != .cancelledDuringHit || !finishedHit() })
        let result = sender.prepare(.commandClick, context, .now() + .milliseconds(500))()
        if expiring {
            release.signal()
            finalQueue.sync {} // Include any late read in the assertion below.
            #expect(state.withLock { $0.finalRequested })
        }
        let expected: GestureOutcome = switch scenario {
        case .stable, .slowHit, .keyboardDuringHit: .sent
        case .deadline, .queuedDeadline: .timedOut
        case .cancelledDuringHit: .cancelled
        case .permissionLostDuringHit: .permissionDenied
        case .unavailable: .targetUnavailable
        default: .targetChanged
        }
        let observed = state.withLock { $0 }
        #expect(result == expected)
        #expect(observed.valid)
        #expect(observed.edges == (expected == .sent ? [.leftMouseDown, .leftMouseUp] : []))
        let expectedHits = (scenario == .unavailable || scenario == .queuedDeadline) ? 1 : 2
        #expect(observed.hits == expectedHits)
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
        let sent = KeyboardEventSender.postShortcut(.commandW, heldFlags: [],
            beforeModifiers: { Issue.record("Modifier validation without a source"); return true },
            beforeKey: { _ in Issue.record("Key validation without a source"); return true },
            keyboard: { _ in
                Issue.record("Release attempted without a source")
                return .init(keyIsPhysicallyDown: false, sessionFlags: [], hardwareFlags: [])
            }, makeSource: { nil },
            makeEvent: { _, _, _ in Issue.record("Allocation without a source"); return nil },
            post: { _ in Issue.record("Input posted without a source") })
        #expect(!sent)
    }

    enum HeldModifiers: CaseIterable { case none, optionAndCommand, all }

    /// Fail each allocation in turn, including releases reserved before the first press.
    /// The successful run identifies exactly which allocated object supplies each edge.
    @Test(arguments: HeldModifiers.allCases)
    func keyboardAllocationIsAllOrNothing(held: HeldModifiers) throws {
        let shortcut = try KeyShortcut(parsing: "ctrl+opt+shift+cmd+fn+w")
        let requested: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand, .maskSecondaryFn]
        let borrowed: CGEventFlags = switch held {
        case .none: []
        case .optionAndCommand: [.maskAlternate, .maskCommand]
        case .all: requested
        }
        let modifiers: [(CGKeyCode, CGEventFlags)] = [
            (59, .maskControl), (58, .maskAlternate), (56, .maskShift), (55, .maskCommand), (63, .maskSecondaryFn)
        ]
        let owned = modifiers.filter { !borrowed.contains($0.1) }.map(\.0)
        let allocationOrder = owned.flatMap { [$0, $0] } + [shortcut.keyCode, shortcut.keyCode]
        let count = allocationOrder.count
        // One past the last allocation is the success control.
        for failAt in 0...count {
            var attempted: [CGKeyCode] = []
            var allocated: [CGEvent] = []
            var posted: [CGEvent] = []
            var validations: [Int] = []
            var releaseChecks: [CGKeyCode] = []
            let trace = RouteTrace(start: .now())
            let sent = KeyboardEventSender.postShortcut(shortcut, heldFlags: borrowed,
                beforeModifiers: {
                    #expect(allocated.count == count)
                    validations.append(posted.count)
                    return true
                }, beforeKey: { ownsModifiers in
                    #expect(allocated.count == count)
                    #expect(ownsModifiers == !owned.isEmpty)
                    validations.append(posted.count)
                    return true
                }, keyboard: { key in
                    releaseChecks.append(key)
                    return .init(keyIsPhysicallyDown: false, sessionFlags: requested, hardwareFlags: borrowed)
                }, makeEvent: { source, code, down in
                    attempted.append(code)
                    guard attempted.count - 1 != failAt else { return nil }
                    guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
                    else { Issue.record("Unexpected failure allocating a control event"); return nil }
                    allocated.append(event)
                    return event
                }, trace: trace, post: { posted.append($0) })

            #expect(attempted == Array(allocationOrder.prefix(failAt + 1)))
            #expect(allocated.count == failAt)
            if failAt < count {
                #expect(!sent && posted.isEmpty, "Unexpected input after failure at allocation \(failAt)")
                #expect(validations.isEmpty && releaseChecks.isEmpty)
                #expect(trace.summary().isEmpty)
                continue
            }

            try #require(sent && allocated.count == count && posted.count == count)
            #expect(validations == (owned.isEmpty ? [0] : [0, owned.count]))
            #expect(releaseChecks == Array(owned.reversed()))
            let presses = owned.indices.map { 2 * $0 }
            let releases = presses.reversed().map { $0 + 1 }
            let deliveryOrder = presses + [count - 2, count - 1] + releases
            var flags = borrowed
            for (event, index) in zip(posted, deliveryOrder) {
                #expect(event === allocated[index])
                #expect(event.getIntegerValueField(.keyboardEventKeycode) == Int64(allocationOrder[index]))
                let type: CGEventType = index == count - 2 ? .keyDown : index == count - 1 ? .keyUp : .flagsChanged
                #expect(event.type == type)
                if type == .flagsChanged {
                    let modifier = try #require(modifiers.first { $0.0 == allocationOrder[index] })
                    if index.isMultiple(of: 2) { flags.insert(modifier.1) } else { flags.remove(modifier.1) }
                }
                #expect(event.flags == (type == .flagsChanged ? flags : requested))
            }
            #expect(flags == borrowed)
        }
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
