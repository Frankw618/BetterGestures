import Foundation
import Testing
@testable import BetterGestures

/// Child processes operate on a private directory. They never load trackpad settings.
@MainActor
@Suite(.serialized)
struct NativeDragControllerTests {
    private struct Fixture {
        let directory: URL
        let worker: URL
        let restoreFile: URL
        let trace: URL
        let controller: NativeDragController

        @MainActor init(currentFocus: @escaping @MainActor () -> DeviceFocus? = { .pointer }) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            worker = directory.appendingPathComponent("worker")
            trace = directory.appendingPathComponent("trace")
            restoreFile = directory.appendingPathComponent("restore")
            let script = """
            #!/bin/zsh
            set -eu
            cd "${0:A:h}"
            if [[ "$1" == --recover ]]; then
                print recovered >> trace
                [[ ! -e broken ]] || exit 4
                while [[ -e paused ]]; do sleep 0.01; done
                mv restore recovered
                exit 0
            fi
            print hold >> trace
            if [[ -e crash ]]; then
                mv crash restore
                kill -KILL $$
            fi
            if [[ -e fail ]]; then
                touch restore
                exit 3
            fi
            cat >/dev/null
            print restored >> trace
            """
            try script.write(to: worker, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:worker.path)
            controller = NativeDragController(executable: worker, restoreFile: restoreFile, currentFocus: currentFocus)
        }

        var events: [String] { ((try? String(contentsOf: trace, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        @MainActor func observe(_ expected: [String], managing: Bool) async throws {
            for _ in 0..<200 {
                if events == expected && controller.managing == managing { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(events == expected)
            #expect(controller.managing == managing)
        }
        @MainActor func cleanup() {
            controller.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test func onlyPointerChangesRequestTheSystemSwitch() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let c = f.controller
        c.update(enabled: true, focus: [])
        c.update(enabled: true, focus: .keyboard)
        c.update(enabled: false, focus: [.pointer,.keyboard])
        #expect(!c.managing)
        c.update(enabled: true, focus: .pointer)
        c.update(enabled: true, focus: [.pointer,.keyboard])
        try await f.observe(["hold"], managing: true)
        c.update(enabled: true, focus: .keyboard)
        try await f.observe(["hold","restored"], managing: false)
        c.update(enabled: true, focus: [])
        #expect(!c.managing)
    }

    @Test func returningDuringShutdownDoesNotReopenTheOverride() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let c = f.controller
        c.update(enabled: true, focus: .pointer)
        try await f.observe(["hold"], managing: true)
        c.update(enabled: true, focus: [])
        c.update(enabled: true, focus: .pointer)
        try await f.observe(["hold","restored","hold"], managing: true)
        c.shutdown()
        c.update(enabled: true, focus: .pointer)
        try await f.observe(["hold","restored","hold","restored"], managing: false)
    }

    @Test(arguments: [true, false])
    func deactivationOrLostPointerStateRestoresTheSwitch(disable: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.controller.update(enabled: true, focus: .pointer)
        try await f.observe(["hold"], managing: true)
        f.controller.update(enabled: !disable, focus: disable ? .pointer : nil)
        try await f.observe(["hold","restored"], managing: false)
    }

    @Test func recoversPriorOverrideOnLocalStartup() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try Data().write(to: f.restoreFile)
        f.controller.update(enabled: true, focus: [])
        try await f.observe(["recovered"], managing: false)
        #expect(!FileManager.default.fileExists(atPath: f.restoreFile.path))
    }

    @Test func staleOffValueAtStartupIsRefreshedBeforeHoldingAgain() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try Data().write(to: f.restoreFile)
        f.controller.didRestoreWhileInactive = { [weak controller = f.controller, file = f.restoreFile] in
            #expect(!FileManager.default.fileExists(atPath: file.path))
            // AppState can now read the restored setting and current ownership.
            controller?.update(enabled: true, focus: .pointer)
        }
        f.controller.update(enabled: false, focus: .pointer)
        try await f.observe(["recovered", "hold"], managing: true)
        f.controller.shutdown()
        try await f.observe(["recovered", "hold", "restored"], managing: false)
    }

    @Test func launchFailureGetsOnlyOneFreshCheck() throws {
        var reads = 0
        let f = try Fixture { reads += 1; return .pointer }
        defer { f.cleanup() }
        try FileManager.default.removeItem(at: f.worker)
        f.controller.update(enabled: true, focus: .pointer)
        f.controller.update(enabled: true, focus: [.keyboard, .pointer])
        #expect(reads == 1)
        #expect(!f.controller.managing)
    }

    @Test(arguments: [DeviceFocus.pointer, [.pointer, .keyboard], .keyboard, [], nil] as [DeviceFocus?])
    func rechecksLivePointerAfterRecovery(focus: DeviceFocus?) async throws {
        var reads = 0
        let f = try Fixture { reads += 1; return focus }
        defer { f.cleanup() }
        try Data().write(to: f.directory.appendingPathComponent("crash"))
        f.controller.update(enabled: true, focus: .pointer)
        let remote = focus?.contains(.pointer) == true
        let before = ["hold", "recovered"]
        try await f.observe(remote ? before + ["hold"] : before, managing: remote)
        #expect(reads == 1)
        #expect(!FileManager.default.fileExists(atPath: f.restoreFile.path))
        if !remote {
            f.controller.update(enabled: true, focus: .pointer)
            try await f.observe(before + ["hold"], managing: true)
        }
        f.controller.update(enabled: true, focus: [])
        try await f.observe(before + ["hold", "restored"], managing: false)
    }

    @Test func repeatedFailureRestoresWithoutRespawningIndefinitely() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let failure = f.directory.appendingPathComponent("fail")
        try Data().write(to: failure)
        f.controller.update(enabled: true, focus: .pointer)
        let attempts = ["hold", "recovered", "hold", "recovered"]
        try await f.observe(attempts, managing: false)
        #expect(!FileManager.default.fileExists(atPath: f.restoreFile.path))
        try FileManager.default.removeItem(at: failure)
        f.controller.update(enabled: true, focus: [.keyboard, .pointer])
        #expect(!f.controller.managing)
        f.controller.update(enabled: true, focus: [])
        f.controller.update(enabled: true, focus: .pointer)
        try await f.observe(attempts + ["hold"], managing: true)
        f.controller.shutdown()
        try await f.observe(attempts + ["hold", "restored"], managing: false)
    }

    @Test func failedRecoveryDoesNotOverrideOrDeleteTheSnapshot() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for marker in ["crash", "broken"] { try Data().write(to: f.directory.appendingPathComponent(marker)) }
        f.controller.update(enabled: true, focus: .pointer)
        try await f.observe(["hold", "recovered"], managing: false)
        #expect(FileManager.default.fileExists(atPath: f.restoreFile.path))
    }

    @Test(arguments: ["disable", "quit", "return"])
    func cancellationDuringRecoveryWinsEvenIfTheLastSampleWasRemote(action: String) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let pause = f.directory.appendingPathComponent("paused")
        defer { try? FileManager.default.removeItem(at: pause) }
        try Data().write(to: pause)
        try Data().write(to: f.directory.appendingPathComponent("crash"))
        f.controller.update(enabled: true, focus: .pointer)
        try await f.observe(["hold", "recovered"], managing: true)
        switch action {
        case "disable": f.controller.update(enabled: false, focus: .pointer)
        case "quit": f.controller.shutdown()
        default: f.controller.update(enabled: true, focus: [])
        }
        try FileManager.default.removeItem(at: pause)
        try await f.observe(["hold", "recovered"], managing: false)
        #expect(!FileManager.default.fileExists(atPath: f.restoreFile.path))
    }
}
