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

    static func sessions() throws {
        for restart in [false, true] {
            let steps = restart ? ["stopDaily", "runCandidate", "stopCandidate", "resumeDaily"]
                                : ["runCandidate", "stopCandidate"]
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
                        resumeDaily: { try step("resumeDaily") })
                    check(failures.isEmpty, "Unexpected success after \(failures)")
                } catch let error as StartupFailure {
                    check(!failures.isEmpty && failures.allSatisfy { error.description.contains($0) },
                          "Missing failure details for \(failures): \(error)")
                }
                check(calls == steps, "Incorrect lifecycle for \(failures): \(calls)")
            }
        }
    }

    static func main() {
        do {
            try readiness()
            try sessions()
            print("PASS: offline startup readiness, cleanup and daily listener restoration")
        } catch {
            check(false, "Unexpected startup error: \(error)")
        }
    }
}
