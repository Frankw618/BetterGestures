import Foundation
import os

/// The user's option is independent of the temporary macOS preference. Keep the
/// original value visible to the gesture recognizer while the worker owns it.
@MainActor
final class NativeDragController {
    // The request can change while a worker is still restoring the switch.
    // A retry is spent until the pointer leaves or the option changes.
    private enum Request {
        case initial, off, queued, firstAttempt, retry, stopped

        var wantsHold: Bool {
            self == .queued || self == .firstAttempt || self == .retry
        }
    }

    private static let log = Logger(subsystem: DebugLogger.subsystem, category: "native-drag")
    private let executable: URL
    private let restoreFile: URL
    private let currentFocus: @MainActor () -> DeviceFocus?
    private var worker: Process?
    private var writer: FileHandle?
    private var request = Request.initial
    var didRestoreWhileInactive: (() -> Void)?

    init(executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/BetterGesturesDrag"),
         restoreFile: URL = URL.applicationSupportDirectory.appendingPathComponent("BetterGestures/NativeDragRestore.plist"),
         currentFocus: @escaping @MainActor () -> DeviceFocus?) {
        self.executable = executable
        self.restoreFile = restoreFile
        self.currentFocus = currentFocus
    }

    var managing: Bool { worker != nil }

    func update(enabled: Bool, focus: DeviceFocus?) {
        guard request != .stopped else { return }
        let next = enabled && focus?.contains(.pointer) == true
        guard request == .initial || next != request.wantsHold else { return }
        if !next {
            request = .off
            release()
            if worker == nil && FileManager.default.fileExists(atPath: restoreFile.path) {
                launch(recovery: true)
            }
        } else if worker == nil {
            request = .firstAttempt
            launch(recovery: false)
        } else {
            // A quick round trip can arrive before the previous worker has
            // restored the preference. Never let two workers own the switch.
            request = .queued
        }
    }

    func shutdown() {
        request = .stopped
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
            if !recovery { resumeIfNeeded() }
        }
    }

    private func didExit(_ child: Process, recovery: Bool) {
        guard child === worker else { return }
        worker = nil
        release()
        guard request != .stopped else { return }
        if child.terminationStatus != 0 {
            Self.log.error("Native drag worker exited with status \(child.terminationStatus)")
            // A failed restore leaves the original snapshot for a later recovery.
            guard !recovery else { return }
            if FileManager.default.fileExists(atPath: restoreFile.path) {
                launch(recovery: true)
                return
            }
        }
        if recovery && request == .off {
            // Startup can see our previously suspended switch as a user preference.
            // Let the app re-read it now that the restore has finished.
            didRestoreWhileInactive?()
            return
        }
        resumeIfNeeded()
    }

    private func resumeIfNeeded() {
        // A new trip queued during cleanup is a fresh request. Otherwise allow
        // one retry per trip, even if both attempts need a separate recovery.
        switch request {
        case .queued: request = .firstAttempt
        case .firstAttempt: request = .retry
        case .initial, .off, .retry, .stopped: return
        }
        // The worker can observe a return before the notification reaches us.
        guard currentFocus()?.contains(.pointer) == true else {
            request = .off
            return
        }
        launch(recovery: false)
    }
}
