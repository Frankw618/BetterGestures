// Run with xcrun swift. Both the candidate and the rollback copy live on the destination volume.
import AppKit
import Darwin
import Foundation

struct PublishError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private let files = FileManager.default

private func run(_ command: String, _ arguments: [String], quiet: Bool = false) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: command)
    process.arguments = arguments
    if quiet { process.standardOutput = FileHandle.nullDevice }
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}

private func requireIdentity(_ bundle: URL) throws {
    let kind = try bundle.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard kind.isDirectory == true, kind.isSymbolicLink != true else {
        throw PublishError("Unrecognized item at \(bundle.path)")
    }
    let infoData = try Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
    let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any]
    guard info?["CFBundleIdentifier"] as? String == "dev.ozberk.BetterGestures",
          info?["CFBundlePackageType"] as? String == "APPL",
          info?["CFBundleExecutable"] as? String == "BetterGestures"
    else { throw PublishError("Expected a BetterGestures application bundle at \(bundle.path)") }
}

private func verify(_ bundle: URL) throws {
    try requireIdentity(bundle)
    guard files.isExecutableFile(atPath: bundle.appendingPathComponent("Contents/MacOS/BetterGestures").path) else {
        throw PublishError("Missing executable at \(bundle.path)")
    }
    guard try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path]) == 0 else {
        throw PublishError("Signature verification failed for \(bundle.path)")
    }
}

// macOS can atomically exchange two nonempty directories. Both names always refer to whole bundles.
private func moveOrExchange(_ candidate: URL, _ target: URL) throws {
    let exists = files.fileExists(atPath: target.path)
    let flag = exists ? RENAME_SWAP : RENAME_EXCL
    guard renamex_np(candidate.path, target.path, UInt32(flag)) == 0 else {
        throw PublishError("Cannot replace \(target.path): \(String(cString: strerror(errno)))")
    }
}

private func fileNumber(_ url: URL) throws -> String {
    let attributes = try files.attributesOfItem(atPath: url.path)
    guard let number = attributes[.systemFileNumber] as? NSNumber else {
        throw PublishError("Cannot identify the directory \(url.path)")
    }
    return number.stringValue
}

private func runningCopies(at target: URL) -> [NSRunningApplication] {
    let targetPath = target.resolvingSymlinksInPath().path
    return NSRunningApplication.runningApplications(withBundleIdentifier: "dev.ozberk.BetterGestures").filter {
        $0.bundleURL?.resolvingSymlinksInPath().path == targetPath
    }
}

private func requireStopped(_ target: URL) throws {
    if !runningCopies(at: target).isEmpty {
        throw PublishError("Quit the running copy at \(target.path) from its menu, then retry.")
    }
}

private struct Publisher {
    let target: URL
    let history: URL
    var previous: URL { history.appendingPathComponent("BetterGestures.app") }
    var transaction: URL { history.appendingPathComponent("transaction") }
    var staged: URL { transaction.appendingPathComponent("BetterGestures.app") }
    var journal: URL { transaction.appendingPathComponent("previous-inode") }

    private func requireAvailableRollbackSlot() throws {
        if files.fileExists(atPath: previous.path) { try requireIdentity(previous) }
        try requireStopped(previous)
    }

    // Before the swap, staged is the new app. Afterwards it holds the old target's inode.
    // This distinction also recovers a process interrupted between publishing and saving the backup.
    func finishTransaction() throws {
        guard files.fileExists(atPath: transaction.path) else { return }
        if files.fileExists(atPath: journal.path), files.fileExists(atPath: staged.path) {
            let oldNumber = try String(contentsOf: journal, encoding: .utf8)
            if try fileNumber(staged) == oldNumber {
                try requireAvailableRollbackSlot()
                try moveOrExchange(staged, previous)
            }
        }
        try files.removeItem(at: transaction)
    }

    func update(from source: URL) throws {
        try files.createDirectory(at: transaction, withIntermediateDirectories: false)
        do {
            guard try run("/usr/bin/ditto", [source.path, staged.path]) == 0 else {
                throw PublishError("Copy failed: \(source.path)")
            }
            try verify(staged)
            if files.fileExists(atPath: target.path) {
                try requireIdentity(target)
                let healthy = (try? verify(target)) != nil
                // A retry of an identical build must preserve the last distinct rollback copy.
                if healthy, try run("/usr/bin/diff", ["-qr", staged.path, target.path], quiet: true) == 0 {
                    try finishTransaction()
                    return
                }
                try requireStopped(target)
                // A damaged installation can be repaired from a known-good archive. Keep
                // its existing rollback instead of rotating the damaged bundle into that slot.
                if healthy {
                    try requireAvailableRollbackSlot()
                    try fileNumber(target).write(to: journal, atomically: true, encoding: .utf8)
                }
            }
            try moveOrExchange(staged, target)
        } catch {
            try finishTransaction()
            throw error
        }
        try finishTransaction()
    }

    func rollback() throws {
        guard files.fileExists(atPath: previous.path) else {
            throw PublishError("No previous bundle to restore at \(target.path)")
        }
        try verify(previous)
        try requireStopped(target)
        if (try? verify(target)) == nil {
            // Keep the known-good rollback intact when repairing a missing or broken installation.
            try update(from: previous)
            return
        }
        try requireStopped(previous)
        try moveOrExchange(previous, target)
    }

    func perform(source: URL?) throws {
        try files.createDirectory(at: history, withIntermediateDirectories: true)
        // Keep the lock file so all concurrent publishers wait on the same inode.
        let descriptor = open(history.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw PublishError("Cannot open the update lock at \(history.path)") }
        defer { close(descriptor) }
        try finishTransaction()
        if let source { try update(from: source) }
        else { try rollback() }
    }
}

do {
    let args = CommandLine.arguments
    guard args.count == 3 else { throw PublishError("Usage: publish-app.swift SOURCE|--rollback|--quit|--check-debug DESTINATION.app") }
    let target = URL(fileURLWithPath: args[2]).standardizedFileURL
    guard target.lastPathComponent == "BetterGestures.app" else {
        throw PublishError("Destination must be named BetterGestures.app")
    }
    if args[1] == "--check-debug" {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "dev.ozberk.BetterGestures").isEmpty else {
            throw PublishError("BetterGestures is already running. Use make logs, or quit it before starting make debug.")
        }
        try verify(target)
        exit(0)
    }
    if args[1] == "--quit" {
        for app in runningCopies(at: target) where !app.terminate() {
            throw PublishError("The running application declined to quit at \(target.path)")
        }
        exit(0)
    }
    let history = target.deletingLastPathComponent().appendingPathComponent(".bettergestures-rollback.noindex")
    let source = args[1] == "--rollback" ? nil : URL(fileURLWithPath: args[1]).standardizedFileURL
    try Publisher(target: target, history: history).perform(source: source)
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
