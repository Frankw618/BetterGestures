import AppKit
import Darwin
import Security

struct ListenerLaunch: Sendable {
    let directory: URL
    let installed: Bool

    // Use the account's home even for test runs with isolated defaults or a
    // different temporary directory. All paths and versions share one lock.
    static let current: Self? = {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        let root = URL(fileURLWithPath: String(cString: home), isDirectory: true).resolvingSymlinksInPath()
        let personal = root.appendingPathComponent("Applications/BetterGestures.app")
        return Self(home: root, bundle: Bundle.main.bundleURL.resolvingSymlinksInPath(),
                    hasPersonalInstall: FileManager.default.fileExists(atPath: personal.path),
                    testing: CommandLine.arguments.dropFirst().contains("--test-candidate"))
    }()

    init?(home: URL, bundle: URL, hasPersonalInstall: Bool, testing: Bool) {
        let personal = home.appendingPathComponent("Applications/BetterGestures.app")
        installed = bundle.path == personal.path || (!hasPersonalInstall && bundle.path == "/Applications/BetterGestures.app")
        guard installed != testing else { return nil }
        directory = home.appendingPathComponent("Library/Application Support/BetterGestures", isDirectory: true)
    }
}

enum ListenerLease {
    /// The kernel releases the lock on process death. Never unlink the file:
    /// two opens on either side of an unlink would lock different inodes.
    static func acquire(in directory: URL) throws -> FileHandle? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent("listener.lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else { throw POSIXError(.EINVAL) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return handle
    }

    // Previous releases did not acquire the lock. A concurrent modern
    // contender may be visible here but cannot finish launching without it.
    static func hasExistingListener() -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: KeyboardBridge.application)
            .contains { $0.processIdentifier != getpid() && !$0.isTerminated && ($0.isFinishedLaunching || signedLegacyCopy($0)) }
    }

    /// A saved pre-lock build can still be opened *after* a modern listener.
    /// Only request a normal quit from our own signed legacy executable. Never
    /// send termination requests based on a name, path or bundle ID alone.
    static func signedLegacyCopy(_ app: NSRunningApplication) -> Bool {
        guard app.processIdentifier > 0, app.processIdentifier != getpid(), !app.isTerminated,
              app.bundleIdentifier == KeyboardBridge.application, let url = app.bundleURL,
              app.executableURL?.path == url.appendingPathComponent("Contents/MacOS/BetterGestures").path,
              let version = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let build = Int(version), build < 81,
              let rule = KeyboardBridge.requirement(for: KeyboardBridge.application) else { return false }
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: app.processIdentifier)]
        var guest: SecCode?
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess,
              let guest else { return false }
        return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess && !app.isTerminated
    }
}
