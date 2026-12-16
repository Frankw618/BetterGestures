import Foundation
import notify

// Keep this isolated executable independent of the app's touch logger.
enum DebugLogger { static let subsystem = "dev.ozberk.BetterGestures.Fixture" }

// Run the real pipe, notification, lock and recovery code with a private
// notification name and three file-backed flags in a fresh working directory.
let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let name = "user.uid.\(getuid()).dev.ozberk.BetterGestures.Fixture.\(getpid())"
let journal = "isolated/NativeDragRestore.plist"
let values = directory.appendingPathComponent("values")

func check(_ condition: Bool, _ message: String) {
    if !condition { print("FAIL: \(message)"); exit(EXIT_FAILURE) }
}

func waitFor(_ message: String, until predicate: () -> Bool) {
    let deadline = DispatchTime.now() + .seconds(5)
    while !predicate() {
        check(DispatchTime.now() < deadline, message)
        Thread.sleep(forTimeInterval: 0.01)
    }
}

func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

func verify(_ flags: String, _ scenario: String) throws {
    let actual = try String(contentsOf: values, encoding: .utf8)
    check(actual == flags && !exists(journal), "\(scenario), expected \(flags), got \(actual)")
    print("OK: \(scenario)")
}

final class Worker {
    let child = Process()
    private let pipe = Pipe()
    private let done = DispatchSemaphore(value: 0)

    init(recover: Bool = false) throws {
        child.executableURL = directory.appendingPathComponent("fixture")
        child.arguments = [recover ? "--recover" : "--hold"]
        child.standardInput = pipe
        child.terminationHandler = { [done] _ in done.signal() }
        try child.run()
    }

    func expectExit(_ status: Int32 = 0, reason: Process.TerminationReason = .exit) {
        check(done.wait(timeout: .now() + .seconds(5)) == .success, "worker did not exit")
        check(child.terminationStatus == status && child.terminationReason == reason,
              "unexpected worker exit \(child.terminationStatus)")
    }

    func waitForHold() {
        waitFor("worker did not suspend") {
            child.isRunning && exists(journal) && (try? String(contentsOf: values, encoding: .utf8)) == "000"
        }
    }

    func close(expecting status: Int32 = 0) throws {
        try pipe.fileHandleForWriting.close()
        expectExit(status)
    }
}

func run() throws {
    var token: Int32 = -1
    check(notify_register_check(name, &token) == NOTIFY_STATUS_OK, "register fixture notification")
    defer { notify_cancel(token) }

    func focus(_ bits: UInt64) {
        check(notify_set_state(token, bits) == NOTIFY_STATUS_OK, "set fixture state")
        check(notify_post(name) == NOTIFY_STATUS_OK, "post fixture state")
    }
    func hold(_ initial: String = "111") throws -> Worker {
        try initial.write(to: values, atomically: true, encoding: .utf8)
        focus(2)
        let worker = try Worker()
        worker.waitForHold()
        return worker
    }

    // Keep stdin open here. Closing it could hide a faulty eligibility check.
    for (bits, flags, scenario) in [(0, "111", "local pointer"), (1, "111", "keyboard only"),
                                   (2, "000", "already disabled"), (2, "1?1", "unsupported preference")] {
        focus(UInt64(bits))
        try flags.write(to: values, atomically: true, encoding: .utf8)
        try Worker().expectExit()
        try verify(flags, scenario)
    }

    let pointer = try hold()
    focus(3)
    Thread.sleep(forTimeInterval: 0.06)
    check(pointer.child.isRunning && exists(journal), "keyboard transition ended hold")
    focus(1)
    pointer.expectExit()
    try verify("111", "pointer returned before keyboard")

    try hold("10-").close()
    try verify("10-", "pipe EOF restores mixed and unset flags")

    for domain in ["bluetooth", "host"] {
        let failure = directory.appendingPathComponent("\(domain)-sync-failure")
        let worker = try hold("1-0")
        let original = try Data(contentsOf: directory.appendingPathComponent(journal))
        try Data().write(to: failure)
        try worker.close(expecting: 8)
        check(try String(contentsOf: values, encoding: .utf8) == "1-0", "fixture did not mimic a matching cache")
        try Worker(recover: true).expectExit(4)
        check(try Data(contentsOf: directory.appendingPathComponent(journal)) == original,
              "failed \(domain) sync lost the recovery journal")
        try FileManager.default.removeItem(at: failure)
        try Worker(recover: true).expectExit()
        try verify("1-0", "fresh recovery after \(domain) sync failure")
    }

    let stopped = try hold()
    stopped.child.terminate()
    stopped.expectExit()
    try verify("111", "SIGTERM restores settings")

    let interrupted = try hold()
    check(kill(interrupted.child.processIdentifier, SIGKILL) == 0, "interrupt fixture")
    interrupted.expectExit(SIGKILL, reason: .uncaughtSignal)
    check(exists(journal), "no recovery record after forced exit")
    try Worker(recover: true).expectExit()
    try verify("111", "stale journal recovery")

    let manual = try hold()
    try Data().write(to: directory.appendingPathComponent("manual"))
    try manual.close()
    try verify("000", "respect user's new dragging style")
    try FileManager.default.removeItem(atPath: "manual")

    try "111".write(to: values, atomically: true, encoding: .utf8)
    try Data().write(to: directory.appendingPathComponent("failure"))
    try Worker().expectExit(7)
    try verify("111", "failed suspension rolls back")
    try FileManager.default.removeItem(atPath: "failure")

    let first = try hold("1-0")
    let second = try Worker()
    try first.close()
    second.waitForHold()
    try second.close()
    try verify("1-0", "overlapping processes preserve original flags")
}

@MainActor
func controllerRecovery() async throws {
    var token: Int32 = -1
    check(notify_register_check(name, &token) == NOTIFY_STATUS_OK, "register controller fixture")
    defer { notify_cancel(token) }
    let controller = NativeDragController(
        executable: directory.appendingPathComponent("fixture"),
        restoreFile: directory.appendingPathComponent(journal),
        currentFocus: { DeviceFocus.read(token: token) })
    defer { controller.shutdown() }
    let trace = directory.appendingPathComponent("trace")
    func waitForTrace(_ expected: String, managing: Bool) async throws {
        for _ in 0..<500 {
            if try String(contentsOf: trace, encoding: .utf8) == expected,
               controller.managing == managing { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        check(false, "missing switch sequence \(expected)")
    }

    try "111".write(to: values, atomically: true, encoding: .utf8)
    try Data().write(to: trace)
    check(notify_set_state(token, 2) == NOTIFY_STATUS_OK, "remote pointer")
    controller.update(enabled: true, focus: DeviceFocus.read(token: token))
    // There is no second notification to prompt the controller to retry.
    try await waitForTrace("010", managing: true)
    check(exists(journal), "resumed hold has no recovery file")
    check(notify_set_state(token, 0) == NOTIFY_STATUS_OK, "local pointer")
    controller.update(enabled: true, focus: DeviceFocus.read(token: token))
    try await waitForTrace("0101", managing: false)
    try verify("111", "controller restores, rechecks, resumes once and releases on return")
}

@main
struct NativeDragTests {
    static func main() async throws {
        try run()
        try await controllerRecovery()
    }
}
