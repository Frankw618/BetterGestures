import Foundation
import os

/// The user's option is independent of the temporary macOS preference. Keep the
/// original value visible to the gesture recognizer while the worker owns it.
@MainActor
final class NativeDragController {
    private static let log = Logger(subsystem: DebugLogger.subsystem, category: "native-drag")
    private let executable: URL
    private let restoreFile: URL
    private var worker: Process?
    private var writer: FileHandle?
    private var requested = false
    private var firstUpdate = true
    private var restartAfterExit = false
    private var shuttingDown = false

    init(executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/BetterGesturesDrag"),
         restoreFile: URL = URL.applicationSupportDirectory.appendingPathComponent("BetterGestures/NativeDragRestore.plist")) {
        self.executable = executable
        self.restoreFile = restoreFile
    }

    var managing: Bool { worker != nil }

    func update(enabled: Bool, focus: DeviceFocus?) {
        guard !shuttingDown else { return }
        let next = enabled && focus?.contains(.pointer) == true
        guard firstUpdate || next != requested else { return }
        firstUpdate = false
        requested = next
        if !next {
            restartAfterExit = false
            release()
            if worker == nil && FileManager.default.fileExists(atPath: restoreFile.path) {
                launch(recovery: true)
            }
        } else if worker == nil {
            launch(recovery: false)
        } else {
            // A quick round trip can arrive before the previous worker has
            // restored the preference. Never let two workers own the switch.
            restartAfterExit = true
        }
    }

    func shutdown() {
        shuttingDown = true
        requested = false
        restartAfterExit = false
        release()
    }

    private func release() {
        try? writer?.close()
        writer = nil
    }

    private func launch(recovery: Bool) {
        let child = Process()
        child.executableURL = executable
        child.arguments = [recovery ? "--recover" : "--hold"]
        let pipe = Pipe()
        child.standardInput = pipe
        child.terminationHandler = { [weak self] finished in
            Task { @MainActor in self?.didExit(finished, recovery: recovery) }
        }
        do {
            try child.run()
            worker = child
            writer = pipe.fileHandleForWriting
            if recovery { release() }
        } catch {
            Self.log.error("Cannot start the native drag worker: \(error.localizedDescription)")
        }
    }

    private func didExit(_ child: Process, recovery: Bool) {
        guard child === worker else { return }
        worker = nil
        release()
        guard !shuttingDown else { return }
        if child.terminationStatus != 0 {
            Self.log.error("Native drag worker exited with status \(child.terminationStatus)")
            if !recovery && FileManager.default.fileExists(atPath: restoreFile.path) {
                launch(recovery: true)
                return
            }
        }
        if restartAfterExit && requested {
            restartAfterExit = false
            launch(recovery: false)
        }
    }
}
