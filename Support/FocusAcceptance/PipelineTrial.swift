import AppKit
import GestureCore
import os

/// Drive the production queues from synthetic touches. No touch
/// listener or event tap is linked. Only the restricted Receiver can get keys.
final class PipelineTrial {
    enum Failure: Error { case missingAction, missingOutcome, invalidHistory }

    private struct State {
        var recognized: UInt64?
        var captured: UInt64?
        var captures = 0
        var outcomes: [GestureOutcome] = []
        var history = GestureHistory()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let done = DispatchSemaphore(value: 0)
    private let pipeline: TouchPipeline
    private var release: TouchFrame?
    private var expected = Gesture.twoAnchorTipTapLeft
    private var frameID = 0
    private var time = 0.0
    private var count = 0

    convenience init(foreground: pid_t, shortcut: KeyShortcut) {
        self.init(foreground: foreground, bindings: [.twoAnchorTipTapLeft: .focusedShortcut(shortcut)])
        prime(.twoAnchorTipTapLeft, repeating: false)
    }

    init(foreground: pid_t, bindings: [Gesture: GestureAction], exclusions: Set<String> = []) {
        let routing = ShortcutSender.production
        let sender = ShortcutSender(prepare: { [state] action, context, deadline in
            state.withLock {
                $0.recognized = context.recognizedAt.uptimeNanoseconds
                $0.captures += 1
            }
            let prepared = routing.prepare(action, context, deadline)
            // The dispatcher wakes another queue as soon as we return the closure.
            // Sampling outside capture() could place this timestamp after dispatch.
            state.withLock { $0.captured = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
            return prepared
        }, invalidate: routing.invalidate)
        pipeline = TouchPipeline(sender: sender, hardwareButtonDown: { _ in false })
        pipeline.setEventHandler { [state, done] event in
            state.withLock {
                $0.outcomes.append(event.outcome)
                $0.history.record(event)
            }
            if event.outcome != .pending { done.signal() }
        }
        var settings = TouchPipeline.Settings(enabled: true, bindings: bindings, excludedBundleIDs: exclusions,
            frontmostPID: foreground, optimizeThreeFingerDrag: true, nativeThreeFingerDragEnabled: true)
        settings.tuning.tipTapAnchorMinHold = 0.10
        pipeline.apply(settings)
    }

    /// Repeats keep their resting fingers down across both recognition decisions.
    func prime(_ gesture: Gesture, repeating: Bool) {
        precondition(release == nil && (!repeating || expected == gesture))
        expected = gesture
        func frame(_ delay: Double, _ touches: [TouchPoint]) -> TouchFrame {
            time += delay
            frameID += 1
            return .init(timestamp: time, frameID: frameID, deviceID: 1, builtIn: true, touches: touches)
        }
        let anchors = [TouchPoint(id: 1, phase: .touching, x: 0.5, y: 0.5),
                       TouchPoint(id: 2, phase: .touching, x: 0.7, y: 0.5)]
        if !repeating && frameID > 0 { pipeline.handle(frame(0.02, [])) }
        if case .tipTap(let layout, let right) = gesture.kind {
            let rest = Array(anchors.prefix(layout == .twoAnchors ? 2 : 1))
            if !repeating { pipeline.handle(frame(0.1, rest)) }
            let tap = TouchPoint(id: 3, phase: .touching, x: right ? 0.85 : 0.3, y: 0.5)
            pipeline.handle(frame(repeating ? 0.11 : 0.2, rest + [tap]))
            release = frame(0.05, rest)
        } else {
            precondition(gesture == .threeFingerTap)
            pipeline.handle(frame(0.11, anchors + [TouchPoint(id: 3, phase: .touching, x: 0.3, y: 0.5)]))
            release = frame(0.05, [])
        }
    }

    func dispatch() throws -> (GestureEvent, UInt64, UInt64) {
        guard let release, let capture = pipeline.prepare(release) else { throw Failure.missingAction }
        self.release = nil
        count += 1
        capture()
        guard done.wait(timeout: .now() + 2) == .success else { throw Failure.missingOutcome }
        return try state.withLock { [count, expected] in
            guard $0.captures == count, let recognized = $0.recognized, let captured = $0.captured,
                  $0.history.entries.count == min(count, 80), let event = $0.history.entries.first,
                  event.id == UInt64(count), event.gesture == expected, event.outcome != .pending,
                  $0.outcomes == [.pending, event.outcome] else { throw Failure.invalidHistory }
            $0.outcomes.removeAll(keepingCapacity: true)
            return (event, recognized, captured)
        }
    }
}

extension AcceptanceSender {
    /// Receiver and Host are already authenticated by run(). This mode keeps one
    /// pipeline and one visible Receiver per block, including its 80-row history.
    static func interactions(version: String, first: Int, repeats: Int, pid: pid_t) throws {
        let bindings: [Gesture: GestureAction] = try [
            .twoAnchorTipTapLeft: .focusedShortcut(KeyShortcut(parsing: "cmd+w")),
            .twoAnchorTipTapRight: .focusedShortcut(KeyShortcut(parsing: "cmd+t")),
            .tipTapLeft: .focusedShortcut(KeyShortcut(parsing: "cmd+[")),
            .tipTapRight: .focusedShortcut(KeyShortcut(parsing: "cmd+]")),
            .threeFingerTap: .commandClick
        ]
        let cases: [(String, Gesture)] = [("close", .twoAnchorTipTapLeft), ("new", .twoAnchorTipTapRight),
                                         ("back", .tipTapLeft), ("forward", .tipTapRight), ("click", .threeFingerTap)]
        let sequence = cases.flatMap { [($0.0, $0.1), ($0.0 + "-repeat", $0.1)] } + [("activate", Gesture.tipTapRight)]
        let pipeline = PipelineTrial(foreground: pid, bindings: bindings, exclusions: ["local.bettergestures.unrelated"])
        var trial = first
        var rows = [[String: Any]]()
        let ledger = try FileHandle(forReadingFrom: Probe.directory.appendingPathComponent("receipts.jsonl"))
        defer { try? ledger.close() }
        var last: UInt64?
        try hostCommand(trial: trial, panel: false)
        try write("activation.json", ["trial": trial, "pid": pid])
        try wait("controlled foreground", seconds: 5) { foregroundPID() == pid }
        // Give both senders the same interval after initial fixture activation.
        Thread.sleep(forTimeInterval: 0.1)

        func setup(_ scenario: String) throws -> (CGWindowID, CGWindowID, CGPoint, CGPoint) {
            try write("request.json", ["trial": trial, "scenario": scenario, "senderPID": getpid()])
            try wait("interaction setup") { read("ready.json")?["trial"] as? Int == trial }
            guard let ready = read("ready.json"), ready["setupReady"] as? Bool == true,
                  ready["pid"] as? Int32 == pid, let target = ready["window"] as? UInt32,
                  let key = ready["keyWindow"] as? UInt32, key > 0, target > 0,
                  (key != target) == (scenario == "sibling"), ready["hitWindow"] as? UInt32 == target,
                  let x = ready["x"] as? Double, let y = ready["y"] as? Double,
                  let localX = ready["localX"] as? Double, let localY = ready["localY"] as? Double else {
                throw Failure.failed("Unproven initial focus in trial \(trial)")
            }
            if scenario == "sibling" {
                let before = try observedState(trial: trial, phase: 3)
                let ax = axSnapshot(pid: pid, checkWindowList: false)
                guard before.receiver["keyWindow"] as? UInt32 == key, ax["appWindowPID"] as? Int32 == pid,
                      ax["appWindowNumber"] as? UInt32 == key, ax["frontmostValue"] as? Bool == true else {
                    throw Failure.failed("The activation trial lost its initial sibling before the lift")
                }
            }
            return (target, key, CGPoint(x: x, y: y), CGPoint(x: localX, y: localY))
        }
        func ambient() throws -> UInt64 {
            let flags = CGEventSource.flagsState(.combinedSessionState)
            let keys: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskAlphaShift,
                                      .maskSecondaryFn, .maskNumericPad, .maskHelp]
            guard flags.union(CGEventSource.flagsState(.hidSystemState)).intersection(keys).isEmpty,
                  !CGEventSource.buttonState(.hidSystemState, button: .left),
                  !CGEventSource.buttonState(.hidSystemState, button: .right) else {
                throw Failure.failed("Input in progress")
            }
            return flags.rawValue & 0xffff0000
        }
        for iteration in 0..<repeats {
            var (window, initial, point, local) = try setup("ordinary")
            for (scenario, gesture) in sequence {
                if scenario == "activate" { (window, initial, point, local) = try setup("sibling") }
                let repeating = scenario.hasSuffix("-repeat")
                let click = gesture == .threeFingerTap
                if let last, scenario != "activate" {
                    let at = last + (repeating ? 160_000_000 : 330_000_000)
                    let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    if now < at { Thread.sleep(forTimeInterval: Double(at - now) / 1e9) }
                }
                let before = foregroundPID()
                guard before == pid, Probe.accepts(pid),
                      let hit = PendingWindowShortcut.captureOnMain(until: .now() + .milliseconds(300), read: {
                          [point] in PendingWindowShortcut.interactiveWindow(at: point)
                      })(), hit == window else { throw Failure.failed("Receiver lost focus or pointer target") }
                let flags = try ambient()
                let target = Probe.Target(trial: trial, pid: pid, window: window, point: point, localClick: click ? local : nil)
                Probe.state.withLock { $0 = .init(target: target) }
                let offset = try ledger.seekToEnd()
                pipeline.prime(gesture, repeating: repeating)
                let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                last = start
                let (event, recognized, captured) = try pipeline.dispatch()
                let end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let state = Probe.state.withLock { $0 }
                guard event.action == bindings[gesture], event.sent, state.posts == (click ? 2 : 4),
                      state.deniedPosts == 0, state.rejectedTargets == 0 else {
                    throw Failure.failed("Trial \(trial) \(scenario): \(event.outcome.receiptName), posts \(state.posts), denied \(state.deniedPosts)")
                }
                var events: [[String: Any]] = []
                try wait("event pair for \(scenario) \(trial)") {
                    guard (try? ledger.seek(toOffset: offset)) != nil,
                          let data = try? ledger.readToEnd(), data.last == 10 else { return false }
                    events = data.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    return events.count >= state.posts
                }
                let primary = events[click ? 0 : 1]
                let after = foregroundPID(), finalFlags = try ambient()
                guard events.count == state.posts, after == pid, flags == finalFlags,
                      let time = primary["monitorEntryNS"] as? UInt64,
                      let resolved = state.targetResolved, let post = state.firstPost, let main = state.mainKeyPost,
                      start <= recognized, recognized <= captured, captured <= resolved, resolved <= post, post <= main, main <= time,
                      let capture = event.timing.capture, let queue = event.timing.queue, let dispatch = event.timing.dispatch,
                      events.allSatisfy({ $0["trial"] as? Int == trial && $0["receiverPID"] as? Int32 == pid && $0["sourcePID"] as? Int32 == getpid() &&
                          $0["keyWindow"] as? UInt32 == window && $0["window"] as? UInt32 == window &&
                          $0["foregroundPID"] as? Int32 == pid }) else {
                    throw Failure.failed("Invalid receipt or timing for \(scenario) \(trial)")
                }
                func ms(_ a: UInt64, _ b: UInt64) -> Double { Double(b - a) / 1e6 }
                let stages = ["captureCall": ms(recognized, captured), "targetResolved": ms(recognized, resolved),
                              "targetToFirstPost": ms(resolved, post), "firstPostToMainPost": ms(post, main),
                              "mainPostToReceiver": ms(main, time), "startToReceiver": ms(recognized, time)]
                let pipelineMS = ["recognition": event.timing.recognition * 1000, "capture": capture * 1000,
                                  "queue": queue * 1000, "dispatch": dispatch * 1000, "frameToReceiver": ms(start, time)]
                let types = events.compactMap { $0["type"] as? Int }
                let expectedTypes = click ? [1, 2] : [12, 10, 11, 12]
                let command = CGEventFlags.maskCommand.rawValue
                let expectedFlags = click ? [command, command] : [flags | command, command, command, flags]
                let receivedFlags = events.compactMap { ($0["flags"] as? UInt64).map { $0 & 0xffff0000 } }
                let correct: Bool
                if case .focusedShortcut(let key) = event.action {
                    correct = events.compactMap { $0["keyCode"] as? Int } == [55, Int(key.keyCode), Int(key.keyCode), 55]
                } else {
                    correct = click && events.allSatisfy { $0["clickCount"] as? Int == 1 }
                }
                guard types == expectedTypes, receivedFlags == expectedFlags, correct else {
                    throw Failure.failed("Incomplete or mismatched input sequence in \(trial)")
                }
                let hostEvents = receipts(trial: trial, host: true)
                guard hostEvents.isEmpty else { throw Failure.failed("Unexpected Host receipt") }
                let row: [String: Any] = [
                    "version": version, "firstTrial": first, "trial": trial, "phase": "interactions", "iteration": iteration,
                    "scenario": scenario, "senderPID": getpid(), "targetPID": pid, "targetWindow": window,
                    "initialKeyWindow": initial, "outcome": event.outcome.receiptName, "onsetNS": start,
                    "elapsedMS": ms(start, end), "firstKeyReceiptMS": ms(start, time), "pipelineMS": pipelineMS, "stagesMS": stages,
                    "windowListReads": state.windowListReads, "receipts": events, "hostReceipts": hostEvents,
                    "posts": state.posts, "deniedPosts": state.deniedPosts, "rejectedTargets": state.rejectedTargets,
                    "foregroundBefore": before, "foregroundAfter": after, "ambientFlags": flags, "ambientAfter": finalFlags,
                    "expectedDelivery": true, "modifiersBalanced": receivedFlags == expectedFlags, "passed": true,
                    "correctKeyPair": !click && correct, "completeChord": !click && types == expectedTypes
                ]
                rows.append(row)
                trial += 1
            }
            try write("\(version)-interactions-\(first)-results.json", ["results": rows])
        }
    }
}
