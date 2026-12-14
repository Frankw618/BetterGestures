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

        @MainActor init() throws {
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
                mv restore recovered
                exit 0
            fi
            print hold >> trace
            if [[ -e fail ]]; then
                touch restore
                exit 3
            fi
            cat >/dev/null
            print restored >> trace
            """
            try script.write(to: worker, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:worker.path)
            controller = NativeDragController(executable: worker, restoreFile: restoreFile)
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

    @Test(arguments: [true, false])
    func recoversPriorOrInterruptedOverridesWithoutLooping(stale: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let file = stale ? f.restoreFile : f.directory.appendingPathComponent("fail")
        try Data().write(to: file)
        f.controller.update(enabled: !stale, focus: stale ? [] : .pointer)
        try await f.observe(stale ? ["recovered"] : ["hold","recovered"], managing: false)
        #expect(!FileManager.default.fileExists(atPath: f.restoreFile.path))
    }
}
