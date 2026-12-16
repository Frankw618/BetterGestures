import AppKit
import CoreServices
import Foundation

struct StartupFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

/// LaunchServices' preferred app is independent of the user's Background Task
/// Management record. Only retain fields of our own app in the current UID.
struct LoginItemSnapshot: Codable, Equatable {
    let uuid: String?
    let path: String?
    let enabled: Bool?

    static func parse(_ dump: String, uid: uid_t, home: String) throws -> Self {
        let identifier = "2.dev.ozberk.BetterGestures"
        var foundUser = false, inUser = false
        var rows: [[String: String]] = []
        for raw in dump.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Records for UID ") {
                inUser = line.split(separator: ":").first?.trimmingCharacters(in: .whitespaces) == "Records for UID \(uid)"
                foundUser = foundUser || inUser
                continue
            }
            guard inUser else { continue }
            if line.hasPrefix("#") && line.hasSuffix(":") { rows.append([:]); continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if rows.isEmpty {
                if value == identifier { throw StartupFailure("Unrecognized login item format") }
                continue
            }
            rows[rows.count - 1][key] = value
        }
        guard foundUser, !rows.isEmpty else { throw StartupFailure("Cannot read the current user's login items") }
        let matches = rows.filter { $0["Identifier"] == identifier || $0["Bundle Identifier"] == "dev.ozberk.BetterGestures" }
        guard let row = matches.first else { return .init(uuid: nil, path: nil, enabled: nil) }
        guard matches.count == 1, row["Identifier"] == identifier, let uuid = row["UUID"], UUID(uuidString: uuid) != nil,
              let url = row["URL"], let flags = row["Disposition"],
              flags.hasPrefix("[enabled,") || flags.hasPrefix("[disabled,") else {
            throw StartupFailure("Ambiguous or incomplete BetterGestures login item")
        }
        let prefix = "/Users/\(uid)/"
        let path = url.hasPrefix(prefix) ? home + "/" + url.dropFirst(prefix.count) : url
        return .init(uuid: uuid, path: path, enabled: flags.hasPrefix("[enabled,"))
    }

    func check(daily: String, prior: Self? = nil) throws {
        if let path, path != daily { throw StartupFailure("Unexpected login item path: \(path)") }
        if let prior, prior != self { throw StartupFailure("The user's BetterGestures login item changed") }
    }

    static func read() throws -> Self {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/sfltool")
        task.arguments = ["dumpbtm"]
        let pipe = Pipe()
        task.standardOutput = pipe
        try task.run()
        let deadline = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: deadline)
        defer { deadline.cancel() }
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw StartupFailure("Login item readback failed") }
        return try parse(String(decoding: bytes, as: UTF8.self), uid: getuid(),
                         home: FileManager.default.homeDirectoryForCurrentUser.path)
    }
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
    private(set) var pausedBindings: Int?
    private(set) var hasDevice = false

    /// Older candidates reported the number configured, without a separate
    /// paused count. Keep their receipt intact rather than guessing how many ran.
    var bindingCounts: [String: Int] {
        guard let bindings else { return [:] }
        var counts = ["bindingsLoaded": bindings]
        if let pausedBindings {
            counts["bindingsActive"] = bindings
            counts["bindingsPaused"] = pausedBindings
        }
        return counts
    }

    mutating func observe(_ sample: Sample?, at now: TimeInterval, output: String) throws -> Bool {
        guard let sample else {
            if pid != nil { throw StartupFailure("Candidate exited during startup") }
            return false
        }
        if let pid, pid != sample.pid { throw StartupFailure("Candidate process changed") }
        pid = sample.pid
        // Consume only new complete lines. An empty scan during the observation
        // invalidates this launch even if the next scan is in the same batch.
        for line in output.split(separator: "\n") {
            if line.hasPrefix("[config] "), line.hasSuffix(" gestures loaded") || line.hasSuffix(" gestures paused") {
                let fields = line.split(separator: " ")
                guard fields.count == 4, let count = Int(fields[1]), count >= 0 else {
                    throw StartupFailure("Invalid binding count")
                }
                let paused = fields[3] == "paused"
                if readySince != nil, let prior = paused ? pausedBindings : bindings, prior != count {
                    throw StartupFailure(paused ? "Paused binding count changed" : "Binding count changed")
                }
                if paused { pausedBindings = count } else { bindings = count }
            } else if line == "[device] no multitouch device found" || line == "[device] listener stopped" {
                hasDevice = false
                if readySince != nil { throw StartupFailure("Candidate lost its last touch device") }
            } else if line.hasPrefix("[device] "), line.contains(" family=") {
                hasDevice = true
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

/// A test launch can change the preferred copy even after its process exits.
/// Only a candidate newly registered by this run is eligible for cleanup.
struct StartupRegistration: Codable, Equatable {
    let preferred: String?
    let candidateListed: Bool

    func restore(candidate: String, read: () throws -> Self, unregister: () throws -> Void) throws {
        var current = try read()
        if !candidateListed && preferred != candidate && (current.candidateListed || current.preferred == candidate) {
            try unregister()
            current = try read()
        }
        guard current == self else { throw StartupFailure("LaunchServices did not restore the original application choice") }
    }
}

/// The caller owns cleanup even on a failed check. Never activate two listeners.
struct StartupSession {
    static func verify(restart: Bool, stopDaily: () throws -> Void, runCandidate: () throws -> Void,
                       stopCandidate: () throws -> Void, resumeDaily: () throws -> Void,
                       restoreRegistration: () throws -> Void) throws {
        var failures: [String] = []
        if restart {
            do { try stopDaily() } catch { failures.append("Stop daily app: \(error)") }
        }
        let attempted = failures.isEmpty
        if attempted {
            do { try runCandidate() } catch { failures.append(String(describing: error)) }
            do { try stopCandidate() } catch { failures.append(String(describing: error)) }
        }
        if restart {
            do { try resumeDaily() } catch { failures.append("Restore daily app: \(error)") }
        }
        if attempted {
            do { try restoreRegistration() } catch { failures.append("Restore launch choice: \(error)") }
        }
        guard failures.isEmpty else { throw StartupFailure(failures.joined(separator: "\n")) }
    }

    /// A normal quit can complete after its initial timeout. Only restart once
    /// the request has settled and the listener slot is still empty.
    static func restoreDaily(quitRequested: Bool, settle: () throws -> Void,
                             hasListener: () throws -> Bool, launch: () throws -> Void) throws {
        if quitRequested { try settle() }
        if try !hasListener() { try launch() }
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

    private static func registration(of candidate: URL) -> StartupRegistration {
        let workspace = NSWorkspace.shared
        let preferred = workspace.urlForApplication(withBundleIdentifier: bundleID)?.resolvingSymlinksInPath().path
        let listed = workspace.urlsForApplications(withBundleIdentifier: bundleID).contains {
            $0.resolvingSymlinksInPath().path == candidate.path
        }
        return .init(preferred: preferred, candidateListed: listed)
    }

    /// Use a fresh process so the post-launch read cannot reuse the preflight's NSWorkspace state.
    private static func readRegistration(of candidate: URL) throws -> StartupRegistration {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["--read-registration", candidate.path]
        let pipe = Pipe()
        child.standardOutput = pipe
        try child.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        guard child.terminationStatus == 0 else { throw StartupFailure("LaunchServices readback failed") }
        return try JSONDecoder().decode(StartupRegistration.self, from: bytes)
    }

    private static func retireRegistration(_ candidate: URL, executable: URL, originalID: FileID) throws {
        guard candidate.path != daily.path, candidate.resolvingSymlinksInPath().path == candidate.path,
              !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains(where: {
                  !$0.isTerminated && belongs($0, to: candidate)
              }), executable.resolvingSymlinksInPath().path == executable.path,
              try fileID(executable) == originalID else {
            throw StartupFailure("Candidate changed or is still running. Leaving its registration intact.")
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
        task.arguments = ["-u", candidate.path]
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw StartupFailure("Failed to unregister test candidate") }
    }

    private struct FileID: Equatable {
        let volume: dev_t
        let inode: ino_t
    }

    private static func fileID(_ file: URL) throws -> FileID {
        var value = stat()
        guard lstat(file.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG else {
            throw StartupFailure("Could not identify candidate executable")
        }
        return FileID(volume: value.st_dev, inode: value.st_ino)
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

    private static func stop(_ app: NSRunningApplication, onRequest: () -> Void = {}) throws {
        guard !app.isTerminated else { throw StartupFailure("Application exited before the requested quit") }
        guard app.terminate() else { throw StartupFailure("App refused normal termination") }
        onRequest()
        try wait(seconds: 6, failure: "Listener did not exit") { app.isTerminated }
    }

    private static func launch(_ app: URL, output: URL? = nil) throws {
        guard try listener() == nil else { throw StartupFailure("Another listener appeared") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g"] + (output.map { ["--stdout", $0.path] } ?? []) + [app.path]
            + (app.path == daily.path ? [] : ["--args", "--test-candidate"])
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw StartupFailure("LaunchServices failed to open \(app.path)") }
    }

    /// A normal open intentionally shows Settings when the menu icon is
    /// hidden. Restore a background listener using its existing login behavior.
    private static func resumeBackgroundListener() throws {
        guard try listener() == nil else { throw StartupFailure("Another listener appeared") }
        let options = NSWorkspace.OpenConfiguration()
        options.activates = false
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(enumCode: AEKeyword(keyAELaunchedAsLogInItem)),
                       forKeyword: AEKeyword(keyAEPropData))
        options.appleEvent = event
        NSWorkspace.shared.openApplication(at: daily, configuration: options) { _, _ in }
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
        let registration = try readRegistration(of: candidate)
        let login = try LoginItemSnapshot.read()
        try login.check(daily: daily.path)
        let executable = candidate.appendingPathComponent("Contents/MacOS/BetterGestures")
        let originalID = try fileID(executable)
        let originalTap = original.map { activeTap($0.processIdentifier) } ?? false
        let wasBackground = original?.activationPolicy == .accessory
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let output = scratch.appendingPathComponent("startup.txt")
        try Data().write(to: output, options: .withoutOverwriting)
        let began = ProcessInfo.processInfo.systemUptime
        var state = StartupReadiness()
        var consumed = 0
        var owned: NSRunningApplication?
        var restoredPID: pid_t?
        var stoppedAt: TimeInterval?
        var quitRequested = false
        // Finish normal termination and restoration even if the invoking shell is interrupted.
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        try StartupSession.verify(restart: original != nil, stopDaily: {
            if let original { try stop(original) { quitRequested = true } }
        }, runCandidate: {
            try launch(candidate, output: output)
            @MainActor func observe() throws -> Bool {
                let app = try listener()
                if let app {
                    guard belongs(app, to: candidate) else { throw StartupFailure("Unexpected listener path") }
                    if owned == nil { owned = app }
                }
                let sample = app.map {
                    StartupReadiness.Sample(pid: $0.processIdentifier, launched: $0.isFinishedLaunching,
                                            activeTap: activeTap($0.processIdentifier))
                }
                let bytes = try Data(contentsOf: output)
                guard bytes.count >= consumed else { throw StartupFailure("Startup output truncated") }
                let end = bytes[consumed...].lastIndex(of: 10).map { $0 + 1 } ?? consumed
                let text = String(decoding: bytes[consumed..<end], as: UTF8.self)
                if sample != nil { consumed = end }
                return try state.observe(sample, at: ProcessInfo.processInfo.systemUptime, output: text)
            }
            try wait(seconds: 12, failure: "Startup timed out. Check enabled gestures, config, trackpad and Accessibility access.",
                     until: observe)
            // A launch of the installed app could mask a bad candidate by
            // repairing its registration. Inspect before that can happen.
            try LoginItemSnapshot.read().check(daily: daily.path, prior: login)
            guard try observe() else {
                throw StartupFailure("Candidate disappeared during login item verification")
            }
        }, stopCandidate: {
            if let owned {
                stoppedAt = ProcessInfo.processInfo.systemUptime
                try stop(owned)
            }
            guard try listener() == nil else { throw StartupFailure("A listener is still running") }
        }, resumeDaily: {
            try StartupSession.restoreDaily(quitRequested: quitRequested, settle: {
                try wait(seconds: 10, failure: "Daily quit is still pending. Check the listener before retrying.") {
                    original?.isTerminated == true
                }
            }, hasListener: {
                guard let running = try listener() else { return false }
                guard belongs(running, to: daily) else { throw StartupFailure("Another listener appeared") }
                return true
            }, launch: {
                if wasBackground { try resumeBackgroundListener() }
                else { try launch(daily) }
            })
            var readyAt: TimeInterval?
            try wait(seconds: 10, failure: "Daily listener did not return") {
                guard let app = try listener(), belongs(app, to: daily), app.isFinishedLaunching,
                      !originalTap || activeTap(app.processIdentifier),
                      !wasBackground || app.activationPolicy == .accessory else {
                    readyAt = nil
                    return false
                }
                let now = ProcessInfo.processInfo.systemUptime
                if restoredPID != app.processIdentifier || readyAt == nil { readyAt = now }
                restoredPID = app.processIdentifier
                return now - (readyAt ?? now) >= 3
            }
        }, restoreRegistration: {
            var failures: [String] = []
            do {
                try registration.restore(candidate: candidate.path, read: { try readRegistration(of: candidate) },
                                         unregister: { try retireRegistration(candidate, executable: executable, originalID: originalID) })
            } catch { failures.append(String(describing: error)) }
            do { try LoginItemSnapshot.read().check(daily: daily.path, prior: login) }
            catch { failures.append(String(describing: error)) }
            if !failures.isEmpty { throw StartupFailure(failures.joined(separator: "\n")) }
        })
        guard try Data(contentsOf: config) == configBefore else { throw StartupFailure("Configuration changed") }
        guard let pid = state.pid, state.bindings != nil, let start = state.readySince,
              let stoppedAt else { throw StartupFailure("No startup observations") }
        var receipt: [String: Any] = ["pid": pid, "candidate": candidate.path,
            "touchDevice": state.hasDevice, "enabledSessionTap": true, "observationSeconds": stoppedAt - start,
            "candidateExited": true, "configurationUnchanged": true, "launchChoiceUnchanged": true,
            "loginItemUnchanged": true, "loginItemDuringTest": true, "loginItemPath": login.path ?? "absent",
            "loginItemEnabled": login.enabled ?? false,
            "duration": ProcessInfo.processInfo.systemUptime - began]
        for (field, count) in state.bindingCounts { receipt[field] = count }
        if let restoredPID {
            receipt["dailyPID"] = restoredPID
            receipt["resumedInBackground"] = wasBackground
        }
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
            .write(to: result, options: .withoutOverwriting)
        print("Signed candidate launched, detected a trackpad, retained the event tap and exited normally.")
    }

    static func main() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--read-login"]) {
            do { FileHandle.standardOutput.write(try JSONEncoder().encode(LoginItemSnapshot.read())) }
            catch { print(error); exit(1) }
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--read-registration" {
            let candidate = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
            guard let raw = try? JSONEncoder().encode(registration(of: candidate)) else { exit(1) }
            FileHandle.standardOutput.write(raw)
            return
        }
        do { try run() } catch {
            FileHandle.standardError.write(Data("Startup verification failed: \(error)\n".utf8))
            exit(1)
        }
    }
}
#endif
