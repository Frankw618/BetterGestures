// Run with xcrun swift. Both the candidate and the rollback copy live on the destination volume.
import AppKit
import CryptoKit
import Darwin
import Foundation

struct PublishError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private let files = FileManager.default
private let rollbackDirectoryName = ".bettergestures-rollback.noindex"

/// APFS can expose the same directory through different case spellings or a firmlink.
private func sameLocation(_ first: URL, _ second: URL) -> Bool {
    if first.path == second.path { return true }
    var a = stat(), b = stat()
    return stat(first.path, &a) == 0 && stat(second.path, &b) == 0 &&
        a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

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

private func bundlePermissions(_ bundle: URL) throws -> mode_t {
    var info = stat()
    guard lstat(bundle.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
        throw PublishError("Expected an app directory at \(bundle.path)")
    }
    return info.st_mode & 0o777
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

/// The signed build at the branch point is the personal installation's stable fallback.
/// Keep generic archive, staging and clean-machine installations on the usual rotating policy.
private struct StableRollback {
    let build: String
    let executableSHA256: String
    let seed: URL

    static func forDestination(_ target: URL) throws -> StableRollback? {
        #if PINNED_INSTALL_FIXTURE
        let env = ProcessInfo.processInfo.environment
        guard let destination = env["FIXTURE_PINNED_DESTINATION"], let digest = env["FIXTURE_PINNED_SHA256"],
              let seedPath = env["FIXTURE_PINNED_SEED"] else { return nil }
        let daily = URL(fileURLWithPath: destination)
        let policy = Self(build: "36", executableSHA256: digest, seed: URL(fileURLWithPath: seedPath))
        #else
        let daily = files.homeDirectoryForCurrentUser.appendingPathComponent("Applications/BetterGestures.app")
        let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let policy = Self(build: "36", executableSHA256: "d4e83c64bbf00538f5dd45ec9b169d2a5713a01bcd1d5b50aa028ee32348254a",
                          seed: checkout.appendingPathComponent("build.noindex/candidates/build-36/BetterGestures.app"))
        #endif
        let applications = daily.deletingLastPathComponent()
        let reserved = applications.appendingPathComponent(rollbackDirectoryName)
        // Check ancestors as well: the output, or a suffix below a directory alias,
        // may not exist yet. Only the daily publisher may write under its rollback root.
        let outputDirectory = target.deletingLastPathComponent()
        var ancestor = outputDirectory
        while ancestor.path != "/" {
            if files.fileExists(atPath: ancestor.path) { ancestor = ancestor.resolvingSymlinksInPath() }
            let parent = ancestor.deletingLastPathComponent()
            if sameLocation(ancestor, daily) {
                throw PublishError("Cannot stage output inside the installed BetterGestures app")
            }
            if sameLocation(ancestor, reserved) ||
                (ancestor.lastPathComponent.caseInsensitiveCompare(rollbackDirectoryName) == .orderedSame &&
                 sameLocation(parent, applications) &&
                 (ancestor.lastPathComponent == rollbackDirectoryName ||
                  (try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) == false)) {
                throw PublishError("Reserved rollback directory cannot be used as an output: \(reserved.path)")
            }
            ancestor = parent
        }
        // The publisher replaces directory entries in the output directory. Its bundle
        // identity check also requires a real directory whenever the destination exists.
        if (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw PublishError("The output app cannot be a symbolic link: \(target.path)")
        }
        return sameLocation(outputDirectory, applications) ? policy : nil
    }

    func matches(_ app: URL) throws -> Bool {
        guard let info = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let dictionary = try? PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any],
              dictionary["CFBundleVersion"] as? String == build,
              let bytes = try? Data(contentsOf: app.appendingPathComponent("Contents/MacOS/BetterGestures"), options: .mappedIfSafe),
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == executableSHA256 else { return false }
        // Its executable already identifies the personal baseline. If the signed
        // resources are damaged, refuse instead of falling back to a rotating install.
        try verify(app)
        return true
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
    private func prepareStaging() throws -> String {
        let prefix = try markerPrefix()
        let initial = transaction.appendingPathComponent(prefix + "0")
        let fd = open(initial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PublishError("Cannot mark the new transaction at \(transaction.path)") }
        let permissions = fchmod(fd, 0o600)
        close(fd)
        guard permissions == 0 else { throw PublishError("Cannot secure the marker at \(initial.path)") }
        // Keep an incomplete copy private, including when the source is owner-only.
        guard mkdir(staged.path, 0o700) == 0 else {
            throw PublishError("Cannot create the staging directory at \(staged.path)")
        }
        let id = try fileNumber(staged)
        let bound = transaction.appendingPathComponent(prefix + id)
        try files.moveItem(at: initial, to: bound)
        return id
    }

    // Change only the owned directory bound to the transaction marker. An
    // unrelated replacement or the old installation after a swap is off limits.
    private func setStagingPermissions(_ permissions: mode_t, inode: String) throws {
        let fd = open(staged.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PublishError("Cannot open the staging directory at \(staged.path)") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), String(info.st_ino) == inode,
              fchmod(fd, permissions) == 0, try bundlePermissions(staged) == permissions,
              try fileNumber(staged) == inode else {
            throw PublishError("Cannot set app directory permissions at \(staged.path)")
        }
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

    /// Called with the publisher lock. A durable pin also protects a temporarily missing
    /// slot. An unrelated checkout without any copy of the known baseline can install normally.
    private func prepareStableRollback(_ policy: StableRollback, incoming: URL?) throws -> Bool {
        let pin = history.appendingPathComponent("pinned-executable.sha256")
        var info = stat()
        let recorded = lstat(pin.path, &info) == 0
        if recorded {
            let markerInfo = try regularFileInfo(pin)
            guard markerInfo.st_size == policy.executableSHA256.utf8.count + 1,
                  try String(contentsOf: pin, encoding: .utf8) == policy.executableSHA256 + "\n" else {
                throw PublishError("Unrecognized stable rollback pin at \(pin.path)")
            }
        } else if errno != ENOENT {
            throw PublishError("Cannot inspect the stable rollback pin at \(pin.path)")
        }

        if try !policy.matches(previous) {
            var candidates = [target, policy.seed]
            if let incoming { candidates.append(incoming) }
            // An interrupted legacy swap may still hold the sole good copy in its stage.
            if files.fileExists(atPath: transaction.path) {
                try requireDirectory(transaction)
                candidates.append(staged)
            }
            guard let source = try candidates.first(where: policy.matches) else {
                if recorded { throw PublishError("The pinned build \(policy.build) is unavailable; restore its verified bundle first.") }
                return false
            }
            try requireAvailableRollbackSlot()
            if lstat(previous.path, &info) == 0 { try verify(previous) }
            else if errno != ENOENT { throw PublishError("Cannot inspect the rollback slot at \(previous.path)") }
            let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: history, create: true)
            defer { try? files.removeItem(at: work) }
            let copy = work.appendingPathComponent("BetterGestures.app")
            guard try run("/usr/bin/ditto", [source.path, copy.path]) == 0, try policy.matches(copy) else {
                throw PublishError("Could not stage the verified stable rollback")
            }
            try moveOrExchange(copy, previous)
        }
        if !recorded { try (policy.executableSHA256 + "\n").write(to: pin, atomically: true, encoding: .utf8) }
        return true
    }

    // Before the swap, staged is the new app. Afterwards it holds the old target's inode.
    // This distinction also recovers a process interrupted between publishing and saving the backup.
    func finishTransaction(preserveRollback: Bool) throws {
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
                if !preserveRollback {
                    try requireAvailableRollbackSlot()
                    try moveOrExchange(staged, previous)
                }
            } else if marker?.inode == id {
                // A read-only source mode may prevent a cross-directory swap.
                // Restore private access before removing this unpublished copy.
                if try bundlePermissions(staged) & 0o200 == 0 {
                    try setStagingPermissions(0o700, inode: id)
                }
            } else {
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

    // ditto preserves the permissions of a pre-existing destination directory.
    // Correct only the directory we created, without changing the process umask.
    private func stageCopy(from source: URL) throws -> mode_t {
        let permissions = try bundlePermissions(source)
        let id = try prepareStaging()
        guard try run("/usr/bin/ditto", [source.path, staged.path]) == 0 else {
            throw PublishError("Copy failed: \(source.path)")
        }
        try verify(staged)
        try setStagingPermissions(permissions, inode: id)
        return permissions
    }

    func update(from source: URL, preserveRollback: Bool) throws {
        try files.createDirectory(at: transaction, withIntermediateDirectories: false)
        do {
            let permissions = try stageCopy(from: source)
            if files.fileExists(atPath: target.path) {
                try requireIdentity(target)
                let healthy = (try? verify(target)) != nil
                let sameContents = try healthy && run("/usr/bin/diff", ["-qr", staged.path, target.path], quiet: true) == 0
                if sameContents, try bundlePermissions(target) == permissions {
                    try finishTransaction(preserveRollback: preserveRollback)
                    return
                }
                try requireStopped(target)
                // Repairing a damaged bundle or just the directory mode must
                // leave the last distinct rollback copy in place.
                if healthy && !sameContents && !preserveRollback {
                    try requireAvailableRollbackSlot()
                    try fileNumber(target).write(to: journal, atomically: true, encoding: .utf8)
                }
            }
            try moveOrExchange(staged, target)
        } catch {
            try finishTransaction(preserveRollback: preserveRollback)
            throw error
        }
        try finishTransaction(preserveRollback: preserveRollback)
    }

    func rollback(preserveRollback: Bool) throws {
        guard files.fileExists(atPath: previous.path) else {
            throw PublishError("No previous bundle to restore at \(target.path)")
        }
        try verify(previous)
        try requireStopped(target)
        if preserveRollback || (try? verify(target)) == nil {
            // Copy a pinned fallback, or repair an installation that cannot itself be saved.
            try update(from: previous, preserveRollback: preserveRollback)
            return
        }
        try requireStopped(previous)
        try moveOrExchange(previous, target)
    }

    func perform(source: URL?, policy: StableRollback?) throws {
        try files.createDirectory(at: history, withIntermediateDirectories: true)
        try requireDirectory(history)
        // Keep the lock file so all concurrent publishers wait on the same inode.
        let descriptor = open(history.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw PublishError("Cannot open the update lock at \(history.path)") }
        defer { close(descriptor) }
        let pinned = try policy.map { try prepareStableRollback($0, incoming: source) } ?? false
        try finishTransaction(preserveRollback: pinned)
        if let source { try update(from: source, preserveRollback: pinned) }
        else { try rollback(preserveRollback: pinned) }
    }
}

do {
    let args = CommandLine.arguments
    guard args.count == 3 else { throw PublishError("Usage: publish-app.swift SOURCE|--rollback|--quit|--check-debug|--check-destination DESTINATION.app") }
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
    let policy = try StableRollback.forDestination(target)
    if args[1] == "--check-destination" {
        guard policy == nil else { throw PublishError("Choose a build directory separate from the daily installation") }
        exit(0)
    }
    let history = target.deletingLastPathComponent().appendingPathComponent(rollbackDirectoryName)
    let source = args[1] == "--rollback" ? nil : URL(fileURLWithPath: args[1]).standardizedFileURL
    try Publisher(target: target, history: history).perform(source: source, policy: policy)
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
