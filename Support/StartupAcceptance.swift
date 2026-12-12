import AppKit
import Foundation

struct StartupFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

/// Require a single candidate, a real touch device and a working event tap
/// through at least one two-second AppState status poll.
struct StartupReadiness {
    struct Sample {
        let pid: pid_t
        let launched: Bool
        let activeTap: Bool
    }

    private(set) var pid: pid_t?
    private(set) var readySince: TimeInterval?
    private(set) var bindings: Int?
    private(set) var hasDevice = false

    mutating func observe(_ sample: Sample?, at now: TimeInterval, output: String) throws -> Bool {
        guard let sample else {
            if pid != nil { throw StartupFailure("Candidate exited during startup") }
            return false
        }
        if let pid, pid != sample.pid { throw StartupFailure("Candidate process changed") }
        pid = sample.pid
        if bindings == nil || !hasDevice {
            for line in output.split(separator: "\n") {
                if line.hasPrefix("[config] "), line.hasSuffix(" gestures loaded") {
                    bindings = Int(line.split(separator: " ")[1])
                }
                if line.hasPrefix("[device] "), line.contains(" family=") { hasDevice = true }
            }
        }
        guard sample.launched, sample.activeTap, bindings != nil, hasDevice else {
            if readySince != nil { throw StartupFailure("Candidate lost its event tap or launch state") }
            return false
        }
        if let readySince { return now - readySince >= 3 }
        readySince = now
        return false
    }
}

/// The caller owns cleanup even on a failed check. Never activate two listeners.
struct StartupSession {
    static func verify(restart: Bool, stopDaily: () throws -> Void, runCandidate: () throws -> Void,
                       stopCandidate: () throws -> Void, resumeDaily: () throws -> Void) throws {
        if restart { try stopDaily() }
        var failures: [String] = []
        do { try runCandidate() } catch { failures.append(String(describing: error)) }
        do { try stopCandidate() } catch { failures.append(String(describing: error)) }
        if restart {
            do { try resumeDaily() } catch { failures.append("Restore daily app: \(error)") }
        }
        guard failures.isEmpty else { throw StartupFailure(failures.joined(separator: "\n")) }
    }
}

#if !STARTUP_TESTS
@main @MainActor
struct StartupAcceptance {
    private static let bundleID = "dev.ozberk.BetterGestures"
    private static let daily = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications/BetterGestures.app").resolvingSymlinksInPath()
    private static let config = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/better-gestures/config.json")
    private static let mask: CGEventMask = [CGEventType.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                            .rightMouseDown, .rightMouseUp, .rightMouseDragged]
        .reduce(0) { $0 | CGEventMask(1) << $1.rawValue }

    private static func listener() throws -> NSRunningApplication? {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
        guard running.count <= 1 else { throw StartupFailure("Multiple listeners are running") }
        return running.first
    }

    private static func activeTap(_ pid: pid_t) -> Bool {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return false }
        var taps = Array(repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &taps, &count) == .success else { return false }
        return taps.prefix(Int(count)).contains { tap in
            tap.tappingProcess == pid && tap.enabled && tap.tapPoint == .cgSessionEventTap &&
                tap.options == .defaultTap && tap.eventsOfInterest & mask == mask
        }
    }

    private static func belongs(_ app: NSRunningApplication, to url: URL) -> Bool {
        app.bundleURL?.resolvingSymlinksInPath().path == url.path &&
        app.executableURL?.resolvingSymlinksInPath().path == url.appendingPathComponent("Contents/MacOS/BetterGestures").path
    }

    private static func wait(seconds: TimeInterval, failure: String, until: () throws -> Bool) throws {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if try until() { return }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        } while ProcessInfo.processInfo.systemUptime < end
        throw StartupFailure(failure)
    }

    private static func stop(_ app: NSRunningApplication) throws {
        guard !app.isTerminated else { throw StartupFailure("Application exited before the requested quit") }
        guard app.terminate() else { throw StartupFailure("App refused normal termination") }
        try wait(seconds: 6, failure: "Listener did not exit") { app.isTerminated }
    }

    private static func launch(_ app: URL, output: URL? = nil) throws {
        guard try listener() == nil else { throw StartupFailure("Another listener appeared") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g"] + (output.map { ["--stdout", $0.path] } ?? []) + [app.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw StartupFailure("LaunchServices failed to open \(app.path)") }
    }

    private static func run() throws {
        guard CommandLine.arguments.count == 3 else { throw StartupFailure("Expected candidate and result paths") }
        let candidate = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let result = URL(fileURLWithPath: CommandLine.arguments[2])
        guard candidate.path != daily.path, Bundle(url: candidate)?.bundleIdentifier == bundleID else {
            throw StartupFailure("Expected a separate BetterGestures candidate")
        }
        let original = try listener()
        if let original {
            guard belongs(original, to: daily), ProcessInfo.processInfo.environment["VERIFY_RESTART_DAILY"] == "1" else {
                throw StartupFailure("Listener already running. Quit it first, allow VERIFY_RESTART_DAILY=1, or use make verify-build for offline checks.")
            }
        }
        // Avoid silently creating a personal configuration on a clean machine.
        guard FileManager.default.fileExists(atPath: config.path) else {
            throw StartupFailure("No existing configuration. Use make verify-build for offline checks.")
        }
        let configBefore = try Data(contentsOf: config)
        let originalTap = original.map { activeTap($0.processIdentifier) } ?? false
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let output = scratch.appendingPathComponent("startup.txt")
        try Data().write(to: output, options: .withoutOverwriting)
        let began = ProcessInfo.processInfo.systemUptime
        var state = StartupReadiness()
        var owned: NSRunningApplication?
        var restoredPID: pid_t?
        var stoppedAt: TimeInterval?
        // Finish normal termination and restoration even if the invoking shell is interrupted.
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        try StartupSession.verify(restart: original != nil, stopDaily: {
            if let original { try stop(original) }
        }, runCandidate: {
            try launch(candidate, output: output)
            try wait(seconds: 12, failure: "Startup timed out. Check enabled gestures, config, trackpad and Accessibility access.") {
                let app = try listener()
                if let app {
                    guard belongs(app, to: candidate) else { throw StartupFailure("Unexpected listener path") }
                    if owned == nil { owned = app }
                }
                let sample = app.map {
                    StartupReadiness.Sample(pid: $0.processIdentifier, launched: $0.isFinishedLaunching,
                                            activeTap: activeTap($0.processIdentifier))
                }
                let text = state.readySince == nil ? (try String(contentsOf: output, encoding: .utf8)) : ""
                return try state.observe(sample, at: ProcessInfo.processInfo.systemUptime, output: text)
            }
        }, stopCandidate: {
            if let owned {
                stoppedAt = ProcessInfo.processInfo.systemUptime
                try stop(owned)
            }
            guard try listener() == nil else { throw StartupFailure("A listener is still running") }
        }, resumeDaily: {
            try launch(daily)
            var readyAt: TimeInterval?
            try wait(seconds: 10, failure: "Daily listener did not return") {
                guard let app = try listener(), belongs(app, to: daily), app.isFinishedLaunching,
                      !originalTap || activeTap(app.processIdentifier) else {
                    readyAt = nil
                    return false
                }
                let now = ProcessInfo.processInfo.systemUptime
                if restoredPID != app.processIdentifier || readyAt == nil { readyAt = now }
                restoredPID = app.processIdentifier
                return now - (readyAt ?? now) >= 3
            }
        })
        guard try Data(contentsOf: config) == configBefore else { throw StartupFailure("Configuration changed") }
        guard let pid = state.pid, let bindings = state.bindings, let start = state.readySince,
              let stoppedAt else { throw StartupFailure("No startup observations") }
        var receipt: [String: Any] = ["pid": pid, "candidate": candidate.path, "bindingsLoaded": bindings,
            "touchDevice": state.hasDevice, "enabledSessionTap": true, "observationSeconds": stoppedAt - start,
            "candidateExited": true, "configurationUnchanged": true, "duration": ProcessInfo.processInfo.systemUptime - began]
        if let restoredPID { receipt["dailyPID"] = restoredPID }
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
            .write(to: result, options: .withoutOverwriting)
        print("Signed candidate launched, detected a trackpad, retained the event tap and exited normally.")
    }

    static func main() {
        do { try run() } catch {
            FileHandle.standardError.write(Data("Startup verification failed: \(error)\n".utf8))
            exit(1)
        }
    }
}
#endif
