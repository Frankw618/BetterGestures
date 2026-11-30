import Darwin
import Dispatch
import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

/// Optional, isolated latency/footprint measurement. No listener, real windows or system input.
struct ActionQueueStressTests {
    private enum Stall: String, CaseIterable { case slotCancellation, queuedCaptureCancellation, expiration }

    private struct Counts {
        var submitted = 0, pending = 0, terminals = 0, peakOutstanding = 0
        var reads = 0, sends = 0, livePayloads = 0
        var outcomes: [UInt64: GestureOutcome] = [:]
        var queueMS: [Double] = []
        var freshCompletion: DispatchTime?
    }

    private final class Payload: Sendable {
        // A known, touched payload makes retained action closures visible to the VM ledger.
        let bytes: Data
        let counts: OSAllocatedUnfairLock<Counts>
        init(_ counts: OSAllocatedUnfairLock<Counts>) {
            self.counts = counts
            bytes = Data(repeating: 0xA5, count: 16_384)
            counts.withLock { $0.livePayloads += 1 }
        }
        deinit { counts.withLock { $0.livePayloads -= 1 } }
    }

    private func footprint() throws -> UInt64 {
        var info = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let capacity = Int(size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
            }
        }
        try #require(status == KERN_SUCCESS)
        return info.phys_footprint
    }

    private func measure(_ stall: Stall, count: Int) throws -> [String: Any] {
        let counts = OSAllocatedUnfairLock(initialState: Counts())
        let completed = DispatchGroup()
        let captureQueue = DispatchQueue(label: "test.bettergestures.blocked-window-capture")
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        captureQueue.async { started.signal(); _ = release.wait(timeout: .now() + .seconds(4)) }
        defer { release.signal() }
        try #require(started.wait(timeout: .now() + 2) == .success)
        let closedQueue = stall == .queuedCaptureCancellation
        let lifetime: DispatchTimeInterval = stall == .expiration ? .milliseconds(300) : .seconds(2)
        let dispatcher = GestureActionDispatcher(lifetime: lifetime, captureAction: { action, context, deadline in
            let payload = Payload(counts)
            let reader: (@Sendable () -> Bool?)?
            if case .focusedShortcut = action, closedQueue {
                let read: @Sendable () -> Bool? = { counts.withLock { $0.reads += 1 }; return true }
                #if ROUTING_BUILD35
                reader = captureBeforeDeadline(on: captureQueue, until: deadline, read: read)
                #else
                reader = captureBeforeDeadline(on: captureQueue, until: deadline, while: context.isCurrent, read: read)
                #endif
            } else { reader = nil }
            return {
                withExtendedLifetime(payload) {
                    if let reader { _ = reader() }
                    guard context.isCurrent() else { return .cancelled }
                    guard DispatchTime.now() < deadline else { return .timedOut }
                    counts.withLock { $0.sends += 1 }
                    return .sent
                }
            }
        }, logger: DebugLogger())
        dispatcher.setEventHandler { event in
            if event.outcome == .pending { counts.withLock { $0.pending += 1 }; return }
            counts.withLock {
                $0.terminals += 1
                $0.outcomes[event.id] = event.outcome
                if let queue = event.timing.queue { $0.queueMS.append(queue * 1_000) }
                if event.id == UInt64(count + 1) { $0.freshCompletion = .now() }
            }
            completed.leave()
        }
        let chord = try KeyShortcut(parsing: "cmd+w")
        func reserve(_ id: Int, _ action: GestureAction, at recognition: DispatchTime) -> TouchPipeline.Work {
            completed.enter()
            counts.withLock {
                $0.submitted += 1
                $0.peakOutstanding = max($0.peakOutstanding, $0.submitted - $0.terminals)
            }
            let event = TouchPipeline.Event(id: UInt64(id), date: Date(), gesture: .threeFingerTap, action: action,
                                             outcome: .pending, timing: .init(recognition: 0))
            dispatcher.publish(event, debug: false)
            return dispatcher.reserve(event, action: action, recognizedAt: recognition, excludedBundleIDs: [], debug: false)
        }
        let before = try footprint()
        let batchTime = DispatchTime.now()
        var first: TouchPipeline.Work? = reserve(1, .focusedShortcut(chord), at: batchTime)
        if closedQueue { first?(); first = nil }
        for id in 2...count { reserve(id, .focusedShortcut(chord), at: batchTime)() }
        let loaded = try footprint()
        let peakPayloads = counts.withLock { $0.livePayloads }
        if stall == .expiration { Thread.sleep(forTimeInterval: 0.35) }
        else { dispatcher.invalidateActions() }
        let freshStart = DispatchTime.now()
        reserve(count + 1, .shortcut(chord), at: freshStart)()
        if stall != .expiration { Thread.sleep(forTimeInterval: 0.18) }
        release.signal()
        if !closedQueue { first?(); first = nil }
        try #require(completed.wait(timeout: .now() + .seconds(4)) == .success)
        captureQueue.sync {} // Include late, skipped work in the query count.
        let drained = try footprint()
        Thread.sleep(forTimeInterval: 0.20)
        let cooled = try footprint()
        let final = counts.withLock { $0 }
        try #require(final.pending == count + 1 && final.terminals == final.pending && final.outcomes.count == final.pending)
        try #require(final.livePayloads == 0)
        try #require(final.sends == 1)
        try #require(final.outcomes[UInt64(count + 1)] == .sent)
        let oldOutcome: GestureOutcome = stall == .expiration ? .timedOut : .cancelled
        try #require((1...count).allSatisfy { final.outcomes[UInt64($0)] == oldOutcome })
        let freshFinished = try #require(final.freshCompletion)
        let ordered = final.queueMS.sorted()
        let index = Int(ceil(0.95 * Double(ordered.count))) - 1
        return ["scenario": stall.rawValue, "oldActions": count, "submitted": final.submitted,
                "peakOutstandingUntilTerminalCallback": final.peakOutstanding, "pendingEvents": final.pending,
                "terminalEvents": final.terminals, "expired": stall == .expiration ? count : 0,
                "cancelled": stall == .expiration ? 0 : count, "sends": final.sends, "platformReads": final.reads,
                "queueTimeSamples": ordered.count, "queueP95MS": ordered[index],
                "freshActionToTerminalMS": GestureTiming.elapsed(freshStart, freshFinished) * 1_000,
                "bytesPerPreparedPayload": 16_384, "livePayloadsAtLoad": peakPayloads, "livePayloadsAfterDrain": final.livePayloads,
                "physicalFootprintBytes": ["before": before, "loaded": loaded, "drained": drained, "after200ms": cooled]]
    }

    private struct UIState {
        var history = GestureHistory()
        var enqueued = 0, delivered = 0, peakPending = 0, maxHistory = 0
        var phases: [UInt64: [GestureOutcome]] = [:]
        var latenciesMS: [Double] = []
    }

    private func measureUI(count: Int) throws -> [String: Any] {
        let ui = DispatchQueue(label: "test.bettergestures.history-ui")
        let release = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        ui.async { entered.signal(); _ = release.wait(timeout: .now() + .seconds(5)) }
        defer { release.signal() }
        try #require(entered.wait(timeout: .now() + 2) == .success)
        let queued = DispatchGroup(), delivered = DispatchGroup()
        let counts = OSAllocatedUnfairLock(initialState: Counts())
        let state = OSAllocatedUnfairLock(initialState: UIState())
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(4), captureAction: { _, _, _ in
            let payload = Payload(counts)
            return { withExtendedLifetime(payload) { .sent } }
        }, logger: DebugLogger())
        dispatcher.setEventHandler { event in
            let start = DispatchTime.now()
            state.withLock {
                $0.enqueued += 1
                $0.peakPending = max($0.peakPending, $0.enqueued - $0.delivered)
            }
            // Same handoff and record operation as AppState, on a gateable serial queue.
            ui.async {
                state.withLock {
                    $0.latenciesMS.append(GestureTiming.elapsed(start, .now()) * 1_000)
                    $0.phases[event.id, default: []].append(event.outcome)
                    $0.history.record(event)
                    $0.maxHistory = max($0.maxHistory, $0.history.entries.count)
                    $0.delivered += 1
                }
                delivered.leave()
            }
            queued.leave()
        }
        let before = try footprint()
        let action = GestureAction.shortcut(try KeyShortcut(parsing: "cmd+w"))
        for id in 1...count {
            queued.enter(); queued.enter(); delivered.enter(); delivered.enter()
            let event = TouchPipeline.Event(id: UInt64(id), date: Date(), gesture: .threeFingerTap, action: action,
                                             outcome: .pending, timing: .init(recognition: 0))
            dispatcher.publish(event, debug: false)
            dispatcher.reserve(event, action: action, recognizedAt: .now(), excludedBundleIDs: [], debug: false)()
        }
        try #require(queued.wait(timeout: .now() + .seconds(3)) == .success)
        let loaded = try footprint()
        try #require(state.withLock { $0.delivered == 0 && $0.peakPending == 2 * count })
        Thread.sleep(forTimeInterval: 0.08)
        release.signal()
        try #require(delivered.wait(timeout: .now() + .seconds(2)) == .success)
        ui.sync {}
        let drained = try footprint()
        Thread.sleep(forTimeInterval: 0.2)
        let cooled = try footprint()
        let final = state.withLock { $0 }
        let errors = final.phases.values.filter { $0 != [.pending, .sent] }.count
        try #require(final.delivered == count * 2 && final.phases.count == count && errors == 0)
        try #require(final.maxHistory == 80 && final.history.entries.map(\.id) == (count - 79...count).reversed().map(UInt64.init))
        try #require(final.history.entries.allSatisfy { $0.outcome == .sent } && counts.withLock { $0.livePayloads } == 0)
        return ["scenario": "blockedHistoryUI", "actions": count, "uiEnqueued": final.enqueued, "uiDelivered": final.delivered,
                "peakWaitingForUI": final.peakPending, "uiPendingAfterDrain": final.enqueued - final.delivered,
                "distinctActionIDs": final.phases.count, "duplicateMissingOrOutOfOrderPhases": errors,
                "peakHistoryRows": final.maxHistory, "finalHistoryRows": final.history.entries.count,
                "queueP95MS": final.latenciesMS.sorted()[Int(ceil(Double(final.delivered) * 0.95)) - 1],
                "livePayloadsAfterDrain": counts.withLock { $0.livePayloads },
                "physicalFootprintBytes": ["before": before, "loaded": loaded, "drained": drained, "after200ms": cooled]]
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BG_ROUTING_STRESS_OUTPUT"] != nil))
    func measureBlockedActionBursts() throws {
        let path = try #require(ProcessInfo.processInfo.environment["BG_ROUTING_STRESS_OUTPUT"])
        var rows: [[String: Any]] = []
        for stall in Stall.allCases { rows.append(try measure(stall, count: 256)) }
        rows.append(try measureUI(count: 256))
        let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }
}
