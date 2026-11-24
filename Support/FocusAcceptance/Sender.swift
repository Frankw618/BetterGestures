import AppKit
import ApplicationServices
import Foundation
import GestureCore
import os

enum Probe {
    struct Target: Sendable {
        var trial: Int
        var pid: pid_t
        var window: CGWindowID
        var point: CGPoint
    }
    struct State: Sendable {
        var target: Target?
        var posts = 0
        var deniedPosts = 0
    }
    static let state = OSAllocatedUnfairLock(initialState: State())
    static let directory = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    static var point: CGPoint? { state.withLock { $0.target?.point } }
    static func accepts(_ pid: pid_t) -> Bool {
        pid > 0 && NSRunningApplication(processIdentifier: pid)?.bundleURL?.standardizedFileURL
            == directory.appendingPathComponent("Receiver.app")
    }
    static func permits(_ window: PendingWindowShortcut.Window) -> Bool {
        guard let target = state.withLock({ $0.target }) else { return false }
        return window.id == target.window && window.pid == target.pid && accepts(target.pid)
    }
    static func rejectGlobal(_ event: CGEvent) { state.withLock { $0.deniedPosts += 1 } }
    static func post(_ event: CGEvent, recipient: pid_t) {
        guard let target = state.withLock({ $0.target }), recipient == target.pid,
              accepts(recipient), [.keyDown, .keyUp, .flagsChanged].contains(event.type) else {
            state.withLock { $0.deniedPosts += 1 }
            return
        }
        // This is the only event sink. It never posts to a global event tap.
        event.setIntegerValueField(.eventSourceUserData, value: Int64(0x4247462800000000 | UInt64(target.trial)))
        event.postToPid(recipient)
        state.withLock { $0.posts += 1 }
    }
}

@main enum AcceptanceSender {
    static func errorLine(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
    @MainActor
    static func main() {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--cleanup" {
            do { exit(try cleanup(URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL)) }
            catch { errorLine("\(error)"); exit(2) }
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--prepare" {
            guard let current = NSWorkspace.shared.frontmostApplication, current.processIdentifier > 0,
                  let bundle = current.bundleURL?.standardizedFileURL,
                  !(current.bundleIdentifier ?? "").hasPrefix("local.bettergestures.focus28.") else {
                errorLine("Cannot identify the original foreground application before opening fixtures.")
                exit(2)
            }
            do {
                let data = try JSONSerialization.data(withJSONObject: ["pid": current.processIdentifier, "bundleURL": bundle.path], options: [.sortedKeys])
                try data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("original-foreground.json"), options: .atomic)
                exit(0)
            } catch { errorLine("\(error)"); exit(2) }
        }
        if CommandLine.arguments.dropFirst().first == "--preflight" {
            let trusted = AXIsProcessTrusted(), post = CGPreflightPostEventAccess()
            print("AX=\(trusted) post=\(post)")
            exit(trusted && post ? 0 : 2)
        }
        guard CommandLine.arguments.count == 5 else {
            errorLine("usage: sender DIRECTORY baseline|candidate FIRST_TRIAL REPETITIONS")
            exit(2)
        }
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            errorLine("Accessibility/event-post permission missing; no permission prompt was requested.")
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        // NSWorkspace's activation notifications must be attached to the running main loop.
        // Initializing it on this sender's worker can leave its foreground snapshot stale.
        _ = NSWorkspace.shared.frontmostApplication
        DispatchQueue.global(qos: .userInitiated).async {
            do { try run(); exit(0) }
            catch { errorLine("\(error)"); exit(1) }
        }
        app.run()
    }

    /// Retire only this run's two UI fixtures. Recheck both identity and path before force-exit;
    /// no process-name matching, shell kill, permission request or UI launch is involved.
    @MainActor
    static func cleanup(_ directory: URL) throws -> Int32 {
        let expected = [
            "local.bettergestures.focus28.host": directory.appendingPathComponent("Host.app"),
            "local.bettergestures.focus28.receiver": directory.appendingPathComponent("Receiver.app")
        ]
        func matches(_ app: NSRunningApplication) -> Bool {
            guard let id = app.bundleIdentifier, let path = expected[id] else { return false }
            return app.bundleURL?.standardizedFileURL == path && !app.isTerminated
        }
        let initial = NSWorkspace.shared.runningApplications.filter(matches)
        let originalPIDs = Set(initial.map(\.processIdentifier))
        func remaining() -> [NSRunningApplication] {
            NSWorkspace.shared.runningApplications.filter { originalPIDs.contains($0.processIdentifier) && matches($0) }
        }
        func waitForExit(seconds: TimeInterval = 2) {
            let deadline = Date().addingTimeInterval(seconds)
            while !remaining().isEmpty && Date() < deadline {
                // Keep NSRunningApplication's main-loop-backed liveness state current.
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
        }
        try Data().write(to: directory.appendingPathComponent("done"), options: .atomic)
        // Let the receiver's 150 ms foreground-restoration callback finish before requesting exit.
        waitForExit(seconds: 0.25)
        let requested = remaining().map { ["pid": $0.processIdentifier, "accepted": $0.terminate()] as [String: Any] }
        waitForExit()
        let forced = remaining().map { ["pid": $0.processIdentifier, "accepted": $0.forceTerminate()] as [String: Any] }
        waitForExit()
        let left = remaining().map(\.processIdentifier)
        let report: [String: Any] = ["directory": directory.path, "terminate": requested,
                                      "forceTerminate": forced, "remainingPIDs": left]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        FileHandle.standardOutput.write(data + Data([10]))
        return left.isEmpty ? 0 : 1
    }

    enum Failure: Error { case failed(String) }
    static func read(_ name: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: Probe.directory.appendingPathComponent(name)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    static func write(_ name: String, _ value: [String: Any]) throws {
        let bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        try bytes.write(to: Probe.directory.appendingPathComponent(name), options: .atomic)
    }
    static func wait(_ label: String, seconds: Double = 2, until predicate: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !predicate() {
            guard Date() < deadline else { throw Failure.failed("Timed out waiting for \(label)") }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
    static func foregroundPID() -> pid_t {
        PendingWindowShortcut.captureOnMain(until: .now() + .milliseconds(300)) {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }() ?? 0
    }
    static func receipts(trial: Int) -> [[String: Any]] {
        guard let text = try? String(contentsOf: Probe.directory.appendingPathComponent("receipts.jsonl"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            guard let object = try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any],
                  object["trial"] as? Int == trial else { return nil }
            return object
        }
    }
    static func run() throws {
        let version = CommandLine.arguments[2]
        guard ["baseline", "candidate"].contains(version),
              var trial = Int(CommandLine.arguments[3]), let repeats = Int(CommandLine.arguments[4]),
              (1...5).contains(repeats), let receiver = read("receiver.json"),
              let pid = receiver["pid"] as? Int32, Probe.accepts(pid),
              let host = read("host.json"), let hostPID = host["pid"] as? Int32,
              NSRunningApplication(processIdentifier: hostPID)?.bundleURL?.standardizedFileURL
                == Probe.directory.appendingPathComponent("Host.app") else {
            throw Failure.failed("Invalid fixture identity or arguments")
        }
        var results: [[String: Any]] = []
        for _ in 0..<repeats {
            for scenario in ["ordinary", "sibling", "empty", "custom", "sheet", "panel"] {
                defer { trial += 1 }
                let held = CGEventSource.flagsState(.hidSystemState)
                guard held.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]).isEmpty else {
                    throw Failure.failed("A physical modifier is held; stopped before generating input")
                }
                let desiredForeground = scenario == "panel" ? hostPID : pid
                let activationStarted = ProcessInfo.processInfo.systemUptime
                try write("activation.json", ["trial": trial, "pid": desiredForeground])
                do {
                    try wait("cooperative fixture activation", seconds: 5) {
                        foregroundPID() == desiredForeground
                    }
                } catch {
                    try write("activation-failure.json", ["trial": trial, "scenario": scenario,
                        "expectedForegroundPID": desiredForeground, "observedForegroundPID": foregroundPID(),
                        "elapsedMS": (ProcessInfo.processInfo.systemUptime - activationStarted) * 1_000])
                    throw error
                }
                let activationMS = (ProcessInfo.processInfo.systemUptime - activationStarted) * 1_000
                try write("request.json", ["trial": trial, "scenario": scenario,
                                           "senderPID": ProcessInfo.processInfo.processIdentifier])
                try wait("receiver setup") { read("ready.json")?["trial"] as? Int == trial }
                guard let ready = read("ready.json"), let window = ready["window"] as? UInt32,
                      ready["setupReady"] as? Bool == true,
                      let initialKeyWindow = ready["keyWindow"] as? UInt32,
                      let expectedKeyWindow = ready["expectedKeyWindow"] as? UInt32,
                      let x = ready["x"] as? Double, let y = ready["y"] as? Double,
                      ready["pid"] as? Int32 == pid else { throw Failure.failed("Invalid ready metadata") }
                guard initialKeyWindow == expectedKeyWindow,
                      scenario == "sibling" ? expectedKeyWindow != window : expectedKeyWindow == window else {
                    throw Failure.failed("Fixture did not establish the requested initial key window for \(scenario)")
                }
                let frontBefore = foregroundPID()
                if scenario == "panel", frontBefore != hostPID {
                    throw Failure.failed("Fixture failed to create a cross-process nonactivating panel")
                }
                let point = CGPoint(x: x, y: y)
                let hit = PendingWindowShortcut.captureHit(at: point, until: .now() + .milliseconds(500))()
                guard hit == window else { throw Failure.failed("Controlled point does not hit requested window in \(scenario)") }
                let target = Probe.Target(trial: trial, pid: pid, window: window, point: point)
                Probe.state.withLock { $0 = .init(target: target) }
                let context = ActionContext(excludedBundleIDs: [], frontmostPID: frontBefore,
                    requiresOriginalForeground: false, isCurrent: { Probe.accepts(pid) })
                let started = DispatchTime.now().uptimeNanoseconds
                let deadline = DispatchTime.now() + .milliseconds(500)
                let prepared = ShortcutSender.capture(.focusedShortcut(try KeyShortcut(parsing: "cmd+w")),
                                                       context: context, until: deadline)
                let outcome = prepared()
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                if outcome == .sent {
                    try wait("key-up receipt", seconds: 1) {
                        receipts(trial: trial).contains { $0["type"] as? Int == Int(CGEventType.keyUp.rawValue) }
                    }
                } else { Thread.sleep(forTimeInterval: 0.03) }
                let events = receipts(trial: trial)
                let keys = events.filter { [Int(CGEventType.keyDown.rawValue), Int(CGEventType.keyUp.rawValue)].contains($0["type"] as? Int ?? -1) }
                let keyTypes = keys.compactMap { $0["type"] as? Int }
                let correctPair = keyTypes == [Int(CGEventType.keyDown.rawValue), Int(CGEventType.keyUp.rawValue)] &&
                    keys.allSatisfy { $0["window"] as? UInt32 == window && $0["sourcePID"] as? Int32 == ProcessInfo.processInfo.processIdentifier }
                let state = Probe.state.withLock { $0 }
                let frontAfter = foregroundPID()
                let preserved = scenario != "panel" || (frontAfter == hostPID && events.allSatisfy { $0["foregroundPID"] as? Int32 == hostPID })
                let passed = outcome == .sent && correctPair && preserved && state.deniedPosts == 0
                let result: [String: Any] = ["version": version, "trial": trial, "scenario": scenario,
                    "outcome": String(describing: outcome), "elapsedMS": elapsed, "passed": passed,
                    "activationMS": activationMS,
                    "targetPID": pid, "targetWindow": window, "foregroundBefore": frontBefore,
                    "initialKeyWindow": initialKeyWindow, "expectedKeyWindow": expectedKeyWindow,
                    "foregroundAfter": frontAfter, "foregroundPreserved": preserved,
                    "correctKeyPair": correctPair, "posts": state.posts, "deniedPosts": state.deniedPosts,
                    "receipts": events]
                results.append(result)
                try write("\(version)-results.json", ["results": results])
                let line = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                FileHandle.standardOutput.write(line + Data([10]))
            }
        }
        if version == "candidate", results.contains(where: { $0["passed"] as? Bool != true }) {
            throw Failure.failed("Candidate did not pass all controlled focus cases; inspect candidate-results.json")
        }
        if version == "baseline", !results.contains(where: { $0["scenario"] as? String == "panel" && $0["passed"] as? Bool == false }) {
            throw Failure.failed("Baseline unexpectedly passed panel behavior; this fixture did not reproduce the old restriction")
        }
    }
}
