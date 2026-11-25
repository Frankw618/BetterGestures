import AppKit
import ApplicationServices
import CryptoKit
import Foundation
import GestureCore
import os

enum TrialError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self {
        case .failed(let message): return message
        }
    }
}

enum FinderAX {
    static func attribute(_ e: AXUIElement, _ name: String) -> (CFTypeRef?, AXError) {
        var value: CFTypeRef?
        let s = AXUIElementCopyAttributeValue(e, name as CFString, &value)
        return (value, s)
    }
    static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        let (v, s) = attribute(e, name)
        guard s == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func string(_ e: AXUIElement, _ name: String) -> String? {
        attribute(e, name).0 as? String
    }
    static func children(_ e: AXUIElement) -> [AXUIElement] {
        attribute(e, kAXChildrenAttribute).0 as? [AXUIElement] ?? []
    }
    static func windowSnapshot(_ e: AXUIElement) -> [AXUIElement]? {
        let (value, status) = attribute(e, kAXWindowsAttribute)
        guard status == .success, let entries = value as? [AXUIElement] else { return nil }
        // Finder also lists its desktop here. It is an AXScrollArea / AXDesktop without a window ID.
        let windows = entries.filter {
            !(string($0, kAXRoleAttribute) == kAXScrollAreaRole && string($0, kAXSubroleAttribute) == "AXDesktop")
        }
        return windows.allSatisfy { id($0) != nil } ? windows : nil
    }
    static func windows(_ e: AXUIElement) -> [AXUIElement] { windowSnapshot(e) ?? [] }
    static func id(_ e: AXUIElement?) -> CGWindowID? {
        guard let e, let fn = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow")
        else { return nil }
        typealias F = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
        var id: CGWindowID = 0
        return unsafeBitCast(fn, to: F.self)(e, &id) == .success && id > 0 ? id : nil
    }
    static func owner(_ e: AXUIElement) -> pid_t? {
        var p: pid_t = 0
        return AXUIElementGetPid(e, &p) == .success ? p : nil
    }
    static func quickLook(_ e: AXUIElement) -> Bool {
        string(e, kAXRoleAttribute) == kAXWindowRole && string(e, kAXSubroleAttribute) == "Quick Look"
    }
    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let position = attribute(e, kAXPositionAttribute).0,
            let size = attribute(e, kAXSizeAttribute).0,
            CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
            AXValueGetValue(size as! AXValue, .cgSize, &extent)
        else { return nil }
        return CGRect(origin: origin, size: extent)
    }
    static func verifiedToolbar(_ panel: AXUIElement, name: String, app: String) -> Bool {
        var queue = [(panel, 0)]
        var named = false
        var typed = false
        while !queue.isEmpty {
            let (e, d) = queue.removeFirst()
            for k in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                guard let label = string(e, k)?.lowercased() else { continue }
                if label.contains(name.lowercased()) { named = true }
                if label.contains("open with " + app.lowercased()) { typed = true }
            }
            if named && typed { return true }
            if d < 3 { queue.append(contentsOf: children(e).prefix(18).map { ($0, d + 1) }) }
        }
        return false
    }
    static func finder(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.bundleIdentifier == "com.apple.finder"
            && app.bundleURL?.standardizedFileURL.path == "/System/Library/CoreServices/Finder.app"
    }
}

enum Probe {
    struct Target: Sendable {
        let pid: pid_t
        let panel, browser: CGWindowID
        let point: CGPoint
        let filename, viewer: String
    }
    struct State: Sendable {
        var target: Target?
        var posted: [String] = []
        var denied: [String] = []
        var generatedCommand = false
        var generatedW = false
        var hitCount = 0
        var focusCount = 0
    }
    static let state = OSAllocatedUnfairLock(initialState: State())
    static var point: CGPoint? { state.withLock { $0.target?.point } }
    static func recordHit() { state.withLock { $0.hitCount += 1 } }
    static func recordFocus() { state.withLock { $0.focusCount += 1 } }
    static func permits(_ w: PendingWindowShortcut.Window) -> Bool {
        guard let t = state.withLock({ $0.target }), w.id == t.panel, w.pid == t.pid else {
            return false
        }
        return FinderAX.finder(t.pid)
    }
    static func rejectGlobal(_ event: CGEvent) { state.withLock { $0.denied.append("global") } }
    static func exactKeyPanel(_ t: Target, verifySample: Bool = false) -> Bool {
        let app = AXUIElementCreateApplication(t.pid)
        guard let panel = FinderAX.element(app, kAXFocusedWindowAttribute), FinderAX.quickLook(panel),
            FinderAX.id(panel) == t.panel, FinderAX.owner(panel) == t.pid,
            let fg = FinderAX.attribute(app, kAXFrontmostAttribute).0 as? Bool, fg
        else { return false }
        return FinderAX.windows(app).contains { FinderAX.id($0) == t.browser }
            && (!verifySample || FinderAX.verifiedToolbar(panel, name: t.filename, app: t.viewer))
    }
    static func post(_ e: CGEvent, recipient: pid_t) {
        let s = state.withLock { $0 }
        guard let t = s.target, recipient == t.pid, FinderAX.finder(recipient) else {
            state.withLock { $0.denied.append("unverified PID") }
            return
        }
        let key = e.getIntegerValueField(.keyboardEventKeycode)
        let command = e.flags.contains(.maskCommand)
        let label: String
        switch (e.type, key, command) {
        case (.flagsChanged, 55, true) where !s.generatedCommand && exactKeyPanel(t): label = "cmdDown"
        case (.keyDown, 13, true)
        where s.generatedCommand && !s.generatedW && exactKeyPanel(t, verifySample: true):
            label = "wDown"
        case (.keyUp, 13, true) where s.generatedW: label = "wUp"
        case (.flagsChanged, 55, false) where s.generatedCommand: label = "cmdUp"
        default:
            state.withLock { $0.denied.append("unexpected event or panel drift") }
            return
        }
        e.postToPid(recipient)
        state.withLock {
            $0.posted.append(label)
            if label == "cmdDown" { $0.generatedCommand = true }
            if label == "cmdUp" { $0.generatedCommand = false }
            if label == "wDown" { $0.generatedW = true }
            if label == "wUp" { $0.generatedW = false }
        }
    }
}

enum Zone: String {
    case center, upper, title, edge
    func point(in frame: CGRect) -> CGPoint {
        switch self {
        case .center: return CGPoint(x: frame.midX, y: frame.midY)
        case .upper: return CGPoint(x: frame.midX, y: frame.minY + frame.height * 0.24)
        case .title: return CGPoint(x: frame.midX, y: frame.minY + 13)
        case .edge: return CGPoint(x: frame.minX + 1, y: frame.midY)
        }
    }
}

@main enum FinderTrial {
    @MainActor static func pause(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }
    @MainActor static func wait(_ test: () -> Bool, seconds: Double = 3) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if test() { return true }
            pause(0.015)
        }
        return test()
    }
    static let out = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        .deletingLastPathComponent().deletingLastPathComponent()
    static var runDirectory: URL { URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL }
    static func write(_ object: Any, _ file: String) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            .write(to: runDirectory.appendingPathComponent(file), options: .withoutOverwriting)
    }
    @MainActor static func main() {
        var results: [[String: Any]] = []
        let version = CommandLine.arguments.dropFirst().first ?? ""
        guard CommandLine.arguments.count == 3, ["baseline", "candidate"].contains(version) else {
            print("Usage: FinderTrial baseline|candidate RUN_DIRECTORY")
            exit(2)
        }
        let manifestName = "\(version)-inputs.json"
        func sha(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        guard let manifest = try? Data(contentsOf: out.appendingPathComponent(manifestName)),
            let metadata = try? JSONSerialization.jsonObject(with: manifest) as? [String: Any],
            let url = Bundle.main.executableURL, let executable = try? Data(contentsOf: url),
            metadata["variant"] as? String == version,
            metadata["executableSHA256"] as? String == sha(executable),
            let sampleFolder = metadata["sampleFolder"] as? String, !sampleFolder.contains("/"),
            FileManager.default.fileExists(
                atPath: runDirectory.appendingPathComponent("verified-candidate.json").path),
            mkdir(runDirectory.appendingPathComponent(version).path, 0o700) == 0
        else {
            print("Refused: production helper / variant / manifest mismatch")
            exit(2)
        }
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.prohibited)
        app.finishLaunching()
        var failure: String?
        do { try run(version, sampleFolder: sampleFolder, &results) } catch {
            failure = String(describing: error)
        }
        var record: [String: Any] = [
            "version": version, "inputManifest": manifestName, "inputManifestSHA256": sha(manifest),
            "observations": results, "passed": failure == nil,
        ]
        if let failure {
            record["error"] = failure
            print(failure)
        }
        do { try write(record, "\(version)-results.json") } catch {
            print(error)
            exit(1)
        }
        exit(failure == nil ? 0 : 1)
    }
    @MainActor static func run(
        _ version: String, sampleFolder: String, _ results: inout [[String: Any]]
    ) throws {
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            throw TrialError.failed("Missing AX/PostEvent preflight; no prompt requested")
        }
        guard
            let finder = NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.apple.finder"
            ).first,
            FinderAX.finder(finder.processIdentifier)
        else { throw TrialError.failed("Finder identity") }
        let pid = finder.processIdentifier
        let ax = AXUIElementCreateApplication(pid)
        let previous = NSWorkspace.shared.frontmostApplication
        let folder = out.appendingPathComponent(sampleFolder)
        guard let initial = FinderAX.windowSnapshot(ax) else {
            throw TrialError.failed("Could not establish the original Finder window identities")
        }
        guard !initial.contains(where: FinderAX.quickLook),
            !initial.contains(where: {
                FinderAX.string($0, kAXTitleAttribute) == folder.lastPathComponent
            })
        else {
            throw TrialError.failed("A preexisting Quick Look or sample-folder window is open")
        }
        let original = Set(initial.compactMap(FinderAX.id))
        var browserID: CGWindowID?
        var ourPanel: (id: CGWindowID, name: String, viewer: String)?
        func dismiss(_ w: AXUIElement) throws {
            guard let button = FinderAX.element(w, kAXCloseButtonAttribute),
                AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            else {
                throw TrialError.failed("Could not close this run's exact AX window")
            }
        }
        var pending: Error?
        do {
            let shortcut = try KeyShortcut(parsing: "cmd+w")
            let cases: [(String, Zone)] = [
                ("article.pdf", .center), ("article.pdf", .upper), ("article.pdf", .title),
                ("article.pdf", .edge), ("README.txt", .center),
            ]
            for (filename, zone) in cases {
                let url = folder.appendingPathComponent(filename)
                let viewer = filename.hasSuffix(".pdf") ? "Preview" : "TextEdit"
                guard let windows = FinderAX.windowSnapshot(ax), !windows.contains(where: FinderAX.quickLook),
                    FileManager.default.fileExists(atPath: url.path)
                else {
                    throw TrialError.failed("Another panel appeared or the controlled sample is absent")
                }
                NSWorkspace.shared.activateFileViewerSelecting([url])
                guard
                    wait({
                        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                            && FinderAX.windows(ax).contains(where: {
                                FinderAX.string($0, kAXTitleAttribute) == folder.lastPathComponent
                            })
                    }),
                    let browser = FinderAX.windows(ax).first(where: {
                        FinderAX.string($0, kAXTitleAttribute) == folder.lastPathComponent
                    }),
                    let b = FinderAX.id(browser), !original.contains(b), browserID == nil || browserID == b
                else { throw TrialError.failed("No distinct controlled Finder window") }
                browserID = b
                guard let menubar = FinderAX.element(ax, kAXMenuBarAttribute),
                    let file = FinderAX.children(menubar).first(where: {
                        FinderAX.string($0, kAXTitleAttribute) == "File"
                    }),
                    AXUIElementPerformAction(file, kAXPressAction as CFString) == .success
                else { throw TrialError.failed("Finder File menu unavailable") }
                pause(0.15)
                let items = FinderAX.children(file).flatMap(FinderAX.children)
                guard
                    let quick = items.first(where: {
                        (FinderAX.string($0, kAXTitleAttribute)?.lowercased().contains("quick look") ?? false)
                            && FinderAX.attribute($0, kAXEnabledAttribute).0 as? Bool == true
                    })
                else {
                    _ = AXUIElementPerformAction(file, kAXCancelAction as CFString)
                    throw TrialError.failed("Finder Quick Look command unavailable")
                }
                guard AXUIElementPerformAction(quick, kAXPressAction as CFString) == .success,
                    wait({ FinderAX.windows(ax).contains(where: FinderAX.quickLook) }),
                    let panel = FinderAX.windows(ax).first(where: FinderAX.quickLook),
                    let id = FinderAX.id(panel), id != b, !original.contains(id), FinderAX.owner(panel) == pid
                else {
                    throw TrialError.failed("Finder sample panel was not established")
                }
                guard wait({ FinderAX.verifiedToolbar(panel, name: filename, app: viewer) }) else {
                    throw TrialError.failed(
                        "Could not verify the sample filename and file type; preserved the unverified panel")
                }
                ourPanel = (id, filename, viewer)
                pause(0.9)
                guard let f = FinderAX.frame(panel) else { throw TrialError.failed("No panel bounds") }
                let p = zone.point(in: f)
                let hit = PendingWindowShortcut.interactiveWindow(at: p)
                let target = Probe.Target(
                    pid: pid, panel: id, browser: b, point: p, filename: filename, viewer: viewer)
                guard hit == id, Probe.exactKeyPanel(target),
                    (PendingWindowShortcut.windows(at: p) ?? []).contains(where: {
                        $0.id == id && $0.pid == pid
                    })
                else {
                    throw TrialError.failed(
                        "Exact Finder target / AppKit / original browser precondition failed")
                }
                var leaf: AXUIElement?
                let status = AXUIElementCopyElementAtPosition(
                    AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &leaf)
                var hitEvidence: [String: Any] = [:]
                if let leaf {
                    hitEvidence["role"] = FinderAX.string(leaf, kAXRoleAttribute)
                    hitEvidence["pid"] = FinderAX.owner(leaf)
                    for attr in [kAXTopLevelUIElementAttribute, kAXWindowAttribute] {
                        let (value, status) = FinderAX.attribute(leaf, attr)
                        hitEvidence[attr + "Status"] = status.rawValue
                        if let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
                            hitEvidence[attr + "WindowID"] = FinderAX.id((value as! AXUIElement))
                        }
                    }
                }
                let flags = CGEventSource.flagsState(.combinedSessionState)
                guard
                    flags.intersection([
                        .maskCommand, .maskShift, .maskControl, .maskAlternate, .maskAlphaShift,
                        .maskSecondaryFn,
                    ]).isEmpty
                else {
                    throw TrialError.failed("Physical modifier currently active; aborted before posting")
                }
                Probe.state.withLock { $0 = .init(target: target) }
                let done = OSAllocatedUnfairLock<(String, Double)?>(initialState: nil)
                DispatchQueue.global(qos: .userInteractive).async {
                    let ctx = ActionContext(
                        excludedBundleIDs: [], frontmostPID: pid, requiresOriginalForeground: false,
                        isCurrent: { true })
                    let start = DispatchTime.now()
                    let work = ShortcutSender.capture(
                        .focusedShortcut(shortcut), context: ctx,
                        until: start + .milliseconds(500))
                    let outcome = work()
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
                    done.withLock { $0 = (String(describing: outcome), ms) }
                }
                guard wait({ done.withLock { $0 != nil } }, seconds: 2),
                    let (outcome, ms) = done.withLock({ $0 })
                else { throw TrialError.failed("Production dispatch did not finish") }
                let closed = wait({
                    guard let windows = FinderAX.windowSnapshot(ax) else { return false }
                    return !windows.contains { FinderAX.id($0) == id && FinderAX.quickLook($0) }
                })
                let snapshot = Probe.state.withLock { $0 }
                let preserved =
                    FinderAX.windowSnapshot(ax).map {
                        Set($0.compactMap(FinderAX.id)).isSuperset(of: original.union([b]))
                    } ?? false
                let correct =
                    outcome == "sent" && closed && snapshot.posted == ["cmdDown", "wDown", "wUp", "cmdUp"]
                var observation: [String: Any] = [
                    "sample": filename, "zone": zone.rawValue, "outcome": outcome, "dispatchMS": ms,
                    "finderPID": pid, "originalBrowser": b, "quickLookWindow": id, "appKitHit": hit ?? 0,
                    "finderFocusedPanelVerified": true,
                    "toolbarFilename": filename, "toolbarOpenWith": viewer, "x": p.x, "y": p.y,
                    "axPointStatus": status.rawValue,
                    "productionAppKitHits": snapshot.hitCount,
                    "productionSystemFocusReads": snapshot.focusCount,
                    "posts": snapshot.posted, "denied": snapshot.denied, "panelClosed": closed,
                    "backgroundPreserved": preserved,
                ]
                observation["axHitBeforeDispatch"] = hitEvidence
                let countsOK = snapshot.hitCount == 1 && snapshot.focusCount == 1
                let passed =
                    correct && countsOK && snapshot.denied.isEmpty && preserved && !snapshot.generatedW
                    && !snapshot.generatedCommand
                observation["passed"] = passed
                results.append(observation)
                print(
                    "\(version) \(filename) \(zone) outcome=\(outcome) closed=\(closed) preserved=\(preserved) passed=\(passed)"
                )
                guard passed else {
                    throw TrialError.failed("Failed production observation in \(filename) \(zone)")
                }
                ourPanel = nil
            }
        } catch { pending = error }
        if let own = ourPanel,
            let panel = FinderAX.windows(ax).first(where: {
                FinderAX.id($0) == own.id && FinderAX.quickLook($0)
            }),
            FinderAX.verifiedToolbar(panel, name: own.name, app: own.viewer)
        {
            try dismiss(panel)
            guard wait({ !FinderAX.windows(ax).contains(where: FinderAX.quickLook) }) else {
                throw TrialError.failed("Sample panel cleanup failed")
            }
        }
        if let id = browserID, !original.contains(id),
            !FinderAX.windows(ax).contains(where: FinderAX.quickLook),
            let browser = FinderAX.windows(ax).first(where: {
                FinderAX.id($0) == id && FinderAX.string($0, kAXTitleAttribute) == folder.lastPathComponent
            })
        {
            try dismiss(browser)
            guard wait({ !FinderAX.windows(ax).contains(where: { FinderAX.id($0) == id }) }) else {
                throw TrialError.failed("Sample browser cleanup failed")
            }
        }
        if let previous, previous.processIdentifier != pid,
            NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        {
            _ = previous.activate(options: [])
        }
        guard let finalWindows = FinderAX.windowSnapshot(ax) else {
            throw TrialError.failed("Final Finder window inventory unavailable")
        }
        let finalIDs = Set(finalWindows.compactMap(FinderAX.id))
        let preserved = finalIDs.isSuperset(of: original)
        let originalForeground = previous?.processIdentifier ?? 0
        let restored =
            originalForeground > 0
            && wait(
                { NSWorkspace.shared.frontmostApplication?.processIdentifier == originalForeground },
                seconds: 1)
        let browserGone = browserID.map { !finalIDs.contains($0) } ?? true
        let panelGone = !finalWindows.contains(where: FinderAX.quickLook)
        try write(
            [
                "originalFinderWindowCount": original.count, "finalFinderWindowCount": finalIDs.count,
                "allOriginalFinderWindowsPreserved": preserved, "sampleBrowserGone": browserGone,
                "noQuickLookPanel": panelGone,
                "originalForegroundRestored": restored,
            ], "\(version)-cleanup.json")
        guard preserved else { throw TrialError.failed("An original Finder window disappeared") }
        if let pending { throw pending }
        guard browserGone && panelGone && restored else {
            throw TrialError.failed("The trial did not restore its original desktop state")
        }
    }
}
