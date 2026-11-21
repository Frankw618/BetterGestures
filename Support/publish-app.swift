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

private func requireDirectory(_ directory: URL) throws {
    let kind = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard kind.isDirectory == true, kind.isSymbolicLink != true else {
        throw PublishError("Unrecognized rollback directory at \(directory.path)")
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

    private func regularFileInfo(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw PublishError("Expected a regular transaction file at \(url.path)")
        }
        return info
    }

    private func markerPrefix() throws -> String {
        ".publisher-v1-\(try fileNumber(transaction))-"
    }

    // The empty, private marker is bound to this transaction and the exact directory ditto fills.
    // A rename records the new directory's inode atomically, before any copy starts.
    private func prepareStaging() throws {
        let prefix = try markerPrefix()
        let initial = transaction.appendingPathComponent(prefix + "0")
        let fd = open(initial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PublishError("Cannot mark the new transaction at \(transaction.path)") }
        let permissions = fchmod(fd, 0o600)
        close(fd)
        guard permissions == 0 else { throw PublishError("Cannot secure the marker at \(initial.path)") }
        try files.createDirectory(at: staged, withIntermediateDirectories: false)
        let bound = transaction.appendingPathComponent(prefix + (try fileNumber(staged)))
        try files.moveItem(at: initial, to: bound)
    }

    private func copyMarker(in names: Set<String>) throws -> (url: URL, inode: String)? {
        let extra = names.subtracting([staged.lastPathComponent, journal.lastPathComponent])
        guard !extra.isEmpty else { return nil } // Transactions from versions without markers.
        let prefix = try markerPrefix()
        guard extra.count == 1, let name = extra.first, name.hasPrefix(prefix),
              let id = UInt64(name.dropFirst(prefix.count)), name == prefix + String(id) else {
            throw PublishError("Unrecognized files in the transaction at \(transaction.path)")
        }
        let url = transaction.appendingPathComponent(name)
        let info = try regularFileInfo(url)
        guard info.st_size == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o777 == 0o600 else { throw PublishError("Invalid transaction marker at \(url.path)") }
        return (url, String(id))
    }

    private func previousInode() throws -> String {
        let info = try regularFileInfo(journal)
        guard (1...21).contains(info.st_size) else { throw PublishError("Invalid inode journal at \(journal.path)") }
        var text = try String(contentsOf: journal, encoding: .utf8)
        if text.last == "\n" { text.removeLast() }
        guard let id = UInt64(text), id != 0, text == String(id) else {
            throw PublishError("Invalid inode journal at \(journal.path)")
        }
        return text
    }

    private func requireAvailableRollbackSlot() throws {
        if files.fileExists(atPath: previous.path) { try requireIdentity(previous) }
        try requireStopped(previous)
    }

    // Before the swap, staged is the new app. Afterwards it holds the old target's inode.
    // This distinction also recovers a process interrupted between publishing and saving the backup.
    func finishTransaction() throws {
        var existing = stat()
        guard lstat(transaction.path, &existing) == 0 else {
            if errno == ENOENT { return }
            throw PublishError("Cannot inspect the transaction at \(transaction.path)")
        }
        try requireDirectory(transaction)
        let contents = Set(try files.contentsOfDirectory(atPath: transaction.path))
        let marker = try copyMarker(in: contents)
        let oldNumber = contents.contains(journal.lastPathComponent) ? try previousInode() : nil
        if contents.contains(staged.lastPathComponent) {
            try requireDirectory(staged)
            let id = try fileNumber(staged)
            if id == oldNumber {
                try verify(staged)
                try requireAvailableRollbackSlot()
                try moveOrExchange(staged, previous)
            } else if marker?.inode != id {
                // An interruption between mkdir and binding the marker can only leave an empty stage.
                if marker?.inode == "0" {
                    guard try files.contentsOfDirectory(atPath: staged.path).isEmpty else {
                        throw PublishError("Unrecognized contents in the unbound stage at \(staged.path)")
                    }
                } else {
                    // After a swap, our original staging inode is now at the target. Otherwise
                    // a different directory under the same staging name belongs to someone else.
                    if let marker, try fileNumber(target) != marker.inode {
                        throw PublishError("The marked staging directory was replaced at \(staged.path)")
                    }
                    try requireDirectory(staged.appendingPathComponent("Contents"))
                    _ = try regularFileInfo(staged.appendingPathComponent("Contents/Info.plist"))
                    try requireIdentity(staged)
                }
            }
            if files.fileExists(atPath: staged.path) { try files.removeItem(at: staged) }
        }
        if oldNumber != nil { try files.removeItem(at: journal) }
        if let marker { try files.removeItem(at: marker.url) }
        guard rmdir(transaction.path) == 0 else { throw PublishError("Cannot remove the transaction directory at \(transaction.path)") }
    }

    func update(from source: URL) throws {
        try files.createDirectory(at: transaction, withIntermediateDirectories: false)
        do {
            try prepareStaging()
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
        try requireDirectory(history)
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
