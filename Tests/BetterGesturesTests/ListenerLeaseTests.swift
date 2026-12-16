import Foundation
import Testing
@testable import BetterGestures

struct ListenerLeaseTests {
    @Test func installedPathAndExplicitTestsAreDisjoint() throws {
        let home = URL(fileURLWithPath: "/Users/test")
        func launch(_ path: String, test: Bool, personal: Bool = true) -> ListenerLaunch? {
            ListenerLaunch(home: home, bundle: URL(fileURLWithPath: path), hasPersonalInstall: personal, testing: test)
        }
        let daily = "/Users/test/Applications/BetterGestures.app"
        let installed = try #require(launch(daily, test: false))
        #expect(installed.installed)
        #expect(launch(daily, test: true) == nil)
        #expect(launch("/Applications/BetterGestures.app", test: false, personal: false)?.installed == true)
        for path in ["/Applications/BetterGestures.app", "/tmp/BetterGestures.app",
                     "/Users/test/build.noindex/candidates/build-81/BetterGestures.app",
                     "/Users/test/Applications/.bettergestures-rollback.noindex/BetterGestures.app"] {
            #expect(launch(path, test: false) == nil)
            let candidate = try #require(launch(path, test: true))
            #expect(!candidate.installed)
            #expect(candidate.directory == installed.directory)
        }
        #expect(KeyboardConnection.service == nil)
    }

    @Test func exclusiveAcrossIndependentOpensAndReusableAfterExit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try #require(try ListenerLease.acquire(in: directory))
        #expect(fcntl(first.fileDescriptor, F_GETFD) & FD_CLOEXEC != 0)
        #expect(try ListenerLease.acquire(in: directory) == nil)
        try first.close()
        let next = try #require(try ListenerLease.acquire(in: directory))
        #expect(try ListenerLease.acquire(in: directory) == nil)
        try next.close()
    }

    @Test func lockFailureCannotStartAnUnprotectedListener() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let lock = directory.appendingPathComponent("listener.lock")
        let target = directory.appendingPathComponent("other")
        try Data("unchanged".utf8).write(to: target)
        try files.createSymbolicLink(at: lock, withDestinationURL: target)
        #expect(throws: (any Error).self) { try ListenerLease.acquire(in: directory) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "unchanged")
    }
}
