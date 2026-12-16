import Foundation

#if !STARTUP_TESTS
#error("Compile with -DSTARTUP_TESTS to exclude the desktop launcher.")
#endif

@main
struct StartupAcceptanceTests {
    typealias Sample = StartupReadiness.Sample
    static let ready = Sample(pid: 42, launched: true, activeTap: true)
    static let config = "[config] 5 gestures loaded"
    static let device = "[device] fixture built-in family=1 155x96mm"

    static func check(_ condition: Bool, _ message: String) {
        guard !condition else { return }
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }

    static func readiness() throws {
        for (first, last) in [(config, device), (device, config)] {
            var state = StartupReadiness()
            check(try !state.observe(nil, at: 0, output: ""), "No process yet")
            check(try !state.observe(ready, at: 1, output: first), "Missing startup evidence")
            check(try !state.observe(ready, at: 5, output: first), "Time alone cannot supply missing evidence")
            check(try !state.observe(ready, at: 6, output: last), "Start the observation interval when fully ready")
            check(state.bindings == 5 && state.hasDevice && state.pid == 42, "Retain both observations")
            check(try !state.observe(ready, at: 8.999, output: ""), "Passed before three seconds")
            check(try state.observe(ready, at: 9, output: ""), "Stable process should pass")
        }

        let evidence = config + "\n" + device
        var missingDevice = StartupReadiness()
        let emptyScan = config + "\n[device] no multitouch device found"
        for output in [emptyScan, emptyScan + "\n" + device, "[device] listener stopped\n" + device,
                       "[config] 0 gestures loaded"] {
            var state = StartupReadiness()
            check(try !state.observe(ready, at: 0, output: evidence), "Initial sample")
            do {
                _ = try state.observe(ready, at: 3, output: output)
                check(false, "Lost device during observation, including a short drop between polls")
            } catch is StartupFailure {}
        }
        var lateTap = StartupReadiness()
        let offline = Sample(pid: 42, launched: true, activeTap: false)
        check(try !lateTap.observe(offline, at: 0, output: evidence), "No tap")
        check(try !lateTap.observe(ready, at: 1, output: emptyScan), "Stale device")
        check(lateTap.readySince == nil && !lateTap.hasDevice, "Last scan must win before readiness")
        for t in [0.0, 12.0] {
            check(try !missingDevice.observe(ready, at: t, output: emptyScan), "Empty scan counted as a device")
        }
        let noTap = Sample(pid: 42, launched: true, activeTap: false)
        let launching = Sample(pid: 42, launched: false, activeTap: true)
        for incomplete in [noTap, launching] {
            var state = StartupReadiness()
            check(try !state.observe(incomplete, at: 0, output: evidence), "Incomplete launch passed")
            check(try !state.observe(ready, at: 4, output: evidence), "Counted startup delay as stable time")
            check(try state.observe(ready, at: 7, output: evidence), "Late readiness never passed")
        }
        let changedPID = Sample(pid: 43, launched: true, activeTap: true)
        for lost: Sample? in [nil, changedPID, noTap, launching] {
            var state = StartupReadiness()
            check(try !state.observe(ready, at: 0, output: evidence), "Immediate readiness")
            do {
                _ = try state.observe(lost, at: 3, output: evidence)
                check(false, "An interrupted observation must fail, even on the last sample")
            } catch is StartupFailure {}
        }
    }

    static func bindingCounts() throws {
        let active = "[config] 1 gestures loaded"
        let paused = "[config] 2 gestures paused"
        for (count, line) in [(2, paused), (0, "[config] 0 gestures paused")] {
            var split = StartupReadiness()
            check(try !split.observe(ready, at: 0, output: active + "\n" + device), "Initial active count")
            check(split.bindingCounts == ["bindingsLoaded": 1], "Legacy logs cannot prove the active count")
            check(try !split.observe(ready, at: 1, output: line), "Retain a separately buffered paused count")
            check(try split.observe(ready, at: 3, output: active + "\n" + line), "Stable counts")
            check(split.bindingCounts == ["bindingsLoaded": 1, "bindingsActive": 1, "bindingsPaused": count],
                  "Record active and paused mappings separately")
        }
        for malformed in ["[config] -1 gestures paused", "[config] invalid gestures loaded"] {
            var bad = StartupReadiness()
            do {
                _ = try bad.observe(ready, at: 0, output: malformed)
                check(false, "Invalid binding count accepted")
            } catch is StartupFailure {}
        }
        var state = StartupReadiness()
        check(try !state.observe(ready, at: 0, output: active + "\n" + paused + "\n" + device), "Initial counts")
        do {
            _ = try state.observe(ready, at: 3, output: active + "\n[config] 1 gestures paused\n" + paused)
            check(false, "A paused mapping disappeared during the observation")
        } catch is StartupFailure {}
    }

    static func sessions() throws {
        for restart in [false, true] {
            let steps = restart ? ["stopDaily", "runCandidate", "stopCandidate", "resumeDaily", "restoreRegistration"]
                                : ["runCandidate", "stopCandidate", "restoreRegistration"]
            let fallible = steps.filter { $0 != "stopDaily" }
            // Exercise every combination, including simultaneous startup, cleanup and restore failures.
            for mask in 0..<(1 << fallible.count) {
                let failures = fallible.indices.filter { mask & (1 << $0) != 0 }.map { fallible[$0] }
                var calls: [String] = []
                func step(_ name: String) throws {
                    calls.append(name)
                    if failures.contains(name) { throw StartupFailure(name) }
                }
                do {
                    try StartupSession.verify(restart: restart, stopDaily: { try step("stopDaily") },
                        runCandidate: { try step("runCandidate") }, stopCandidate: { try step("stopCandidate") },
                        resumeDaily: { try step("resumeDaily") },
                        restoreRegistration: { try step("restoreRegistration") })
                    check(failures.isEmpty, "Unexpected success after \(failures)")
                } catch let error as StartupFailure {
                    check(!failures.isEmpty && failures.allSatisfy { error.description.contains($0) },
                          "Missing failure details for \(failures): \(error)")
                }
                check(calls == steps, "Incorrect lifecycle for \(failures): \(calls)")
            }
        }
    }

    static func interruptedDailyQuit() throws {
        for scenario in ["late", "already exited", "declined", "replacement", "stuck", "other listener"] {
            var calls: [String] = []
            let requested = !["declined", "already exited"].contains(scenario)
            var running = scenario != "already exited"
            do {
                try StartupSession.verify(restart: true, stopDaily: {
                    throw StartupFailure("quit failed")
                }, runCandidate: {
                    check(false, "Never launch a candidate after a failed quit")
                }, stopCandidate: {
                    check(false, "No candidate to stop")
                }, resumeDaily: {
                    try StartupSession.restoreDaily(quitRequested: requested, settle: {
                        calls.append("settle")
                        if scenario == "stuck" { throw StartupFailure("still active") }
                        if scenario == "late" { running = false }
                    }, hasListener: {
                        calls.append("inspect")
                        if scenario == "other listener" { throw StartupFailure("unexpected listener") }
                        return running
                    }, launch: {
                        calls.append("launch")
                        check(!running, "Duplicate listener")
                    })
                }, restoreRegistration: {
                    check(false, "No candidate registration to undo")
                })
                check(false, "A failed daily quit must invalidate the trial")
            } catch let error as StartupFailure {
                check(error.description.contains("quit failed"), "Lost original failure")
                if scenario == "stuck" || scenario == "other listener" {
                    check(error.description.contains("Restore daily app"), "Lost cleanup failure")
                }
            }
            var expected = requested ? ["settle"] : []
            if scenario != "stuck" { expected.append("inspect") }
            if scenario == "late" || scenario == "already exited" { expected.append("launch") }
            check(calls == expected, "Bad daily recovery in \(scenario): \(calls)")
        }
    }

    static func registrations() throws {
        let prior = StartupRegistration(preferred: "/daily.app", candidateListed: false)
        let candidate = "/isolated.app"
        for current in [StartupRegistration(preferred: candidate, candidateListed: true),
                        StartupRegistration(preferred: candidate, candidateListed: false),
                        StartupRegistration(preferred: "/daily.app", candidateListed: true)] {
            var state = current
            var removed = 0
            try prior.restore(candidate: candidate, read: { state }, unregister: {
                removed += 1
                state = prior
            })
            check(removed == 1 && state == prior, "A new test entry must be retired, even when missing from one lookup")
        }
        for original in [prior, StartupRegistration(preferred: candidate, candidateListed: true),
                         StartupRegistration(preferred: "/daily.app", candidateListed: true)] {
            try original.restore(candidate: candidate, read: { original }) {
                check(false, "An unchanged or pre-existing entry must not be removed")
            }
        }
        for listed in [true, false] {
            let initial = StartupRegistration(preferred: "/daily.app", candidateListed: listed)
            let stale = StartupRegistration(preferred: candidate, candidateListed: true)
            var removed = 0
            do {
                try initial.restore(candidate: candidate, read: { stale }) { removed += 1 }
                check(false, "A correct running PID cannot excuse a different next-launch path")
            } catch is StartupFailure {}
            check(removed == (listed ? 0 : 1), "Registration ownership must be preserved")
        }
        do {
            try prior.restore(candidate: candidate, read: { .init(preferred: "/other.app", candidateListed: false) }) {
                check(false, "Must not touch unrelated registrations")
            }
            check(false, "Do not hide an unexpected default change")
        } catch is StartupFailure {}
    }

    static func loginItems() throws {
        let daily = "/Users/test/Applications/BetterGestures.app"
        let uuid = UUID().uuidString
        func row(_ path: String, _ flags: String = "enabled") -> String {
            """
             #6:
                     UUID: \(uuid)
              Disposition: [\(flags), allowed, notified] (0xb)
               Identifier: 2.dev.ozberk.BetterGestures
                      URL: \(path)
            Bundle Identifier: dev.ozberk.BetterGestures
            """
        }
        let header = """
         Records for UID -2 : system
        \(row(daily))
         Records for UID 501 : user
         #1:
            Identifier: unrelated

        """
        func read(_ contents: String) throws -> LoginItemSnapshot {
            try LoginItemSnapshot.parse(contents, uid: 501, home: "/Users/test")
        }
        let before = try read(header + row("/Users/501/Applications/BetterGestures.app"))
        check(before.path == daily && before.enabled == true, "Normalize only the current UID")
        try read(header + row(daily)).check(daily: daily, prior: before)
        let absent = try read(header)
        check(absent.path == nil, "Do not reuse system login items")
        try absent.check(daily: daily, prior: absent)
        for bad in [header + row("/Users/501/build.noindex/BetterGestures.app"),
                    header + row(daily, "disabled"), header, "", header + row(daily) + "\n" + row(daily),
                    header + row(daily, "unknown"), header + row(daily).replacingOccurrences(of: uuid, with: UUID().uuidString)] {
            do {
                try read(bad).check(daily: daily, prior: before)
                check(false, "Login registration change or unreadable snapshot accepted")
            } catch is StartupFailure {}
        }
    }

    static func main() {
        do {
            try readiness()
            try bindingCounts()
            try sessions()
            try interruptedDailyQuit()
            try registrations()
            try loginItems()
            print("PASS: offline startup readiness, cleanup and daily listener restoration")
        } catch {
            check(false, "Unexpected startup error: \(error)")
        }
    }
}
