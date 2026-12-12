import AppKit
import ApplicationServices
import Foundation
import GestureCore
import os
import Darwin

enum Probe {
    struct Target: Sendable {
        var trial: Int
        var pid: pid_t
        var window: CGWindowID
        var point: CGPoint
        var localClick: CGPoint?
    }
    struct State: Sendable {
        var target: Target?
        var posts = 0
        var deniedPosts = 0
        var rejectedTargets = 0
        var windowListReads = 0
        var targetResolved: UInt64?
        var firstPost: UInt64?
        var mainKeyPost: UInt64?
    }
    static let state = OSAllocatedUnfairLock(initialState: State())
    static let directory = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    static var point: CGPoint? { state.withLock { $0.target?.point } }
    static func accepts(_ pid: pid_t) -> Bool {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.bundleIdentifier == "local.bettergestures.focus29.receiver" &&
            app.bundleURL?.standardizedFileURL == directory.appendingPathComponent("Receiver.app")
    }
    static func permits(_ window: PendingWindowShortcut.Window) -> Bool {
        let resolved = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let expected = state.withLock { s in
            s.targetResolved = resolved
            return s.target
        }
        guard let target = expected, window.id == target.window,
              window.pid == target.pid, accepts(target.pid) else {
            state.withLock { $0.rejectedTargets += 1 }
            return false
        }
        return true
    }
    static func recordWindowListRead() { state.withLock { $0.windowListReads += 1 } }
    static func recordHit() {}
    static func recordFocus() {}
    static func rejectGlobal(_ event: CGEvent) {
        #if PIPELINE_ACCEPTANCE
        // Even the global click path can only post to the dedicated receiver PID.
        if let target = state.withLock({ $0.target }), let point = target.localClick,
           event.type == .leftMouseDown || event.type == .leftMouseUp,
           event.getIntegerValueField(.eventSourceUserData) == CommandClickSender.eventTag,
           event.location == target.point, event.flags == .maskCommand,
           event.getIntegerValueField(.mouseEventClickState) == 1,
           let routed = NSEvent.mouseEvent(with: event.type == .leftMouseDown ? .leftMouseDown : .leftMouseUp,
                location: point, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: Int(target.window), context: nil, eventNumber: target.trial, clickCount: 1, pressure: 1)?.cgEvent {
            // Use the verified window number for local AppKit delivery. The production
            // click pair is validated above, before adapting it for this PID-only sink.
            routed.location = event.location
            state.withLock { if $0.targetResolved == nil { $0.targetResolved = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) } }
            post(routed, recipient: target.pid)
            return
        }
        #endif
        state.withLock { $0.deniedPosts += 1 }
    }
    static func post(_ event: CGEvent, recipient: pid_t) {
        guard let target = state.withLock({ $0.target }), recipient == target.pid,
              accepts(recipient), (target.localClick != nil ? [.leftMouseDown, .leftMouseUp] : [.keyDown, .keyUp, .flagsChanged]).contains(event.type) else {
            state.withLock { $0.deniedPosts += 1 }
            return
        }
        // This is the only event sink. It never posts to a global event tap.
        event.setIntegerValueField(.eventSourceUserData, value: Int64(0x4247462900000000 | UInt64(target.trial)))
        let isMainKey = event.type == .keyDown || event.type == .leftMouseDown
        let beforePost = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        event.postToPid(recipient)
        state.withLock { s in
            if s.posts == 0 { s.firstPost = beforePost }
            if isMainKey { s.mainKeyPost = beforePost }
            s.posts += 1
        }
    }
}

@main enum AcceptanceSender {
    static func errorLine(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
    @MainActor
    static func main() {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--cleanup" {
            do { exit(try cleanup(URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL)) }
            catch { errorLine("\(error)"); exit(2) }
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--prepare" {
            guard let current = NSWorkspace.shared.frontmostApplication, current.processIdentifier > 0,
                  let bundle = current.bundleURL?.standardizedFileURL,
                  !(current.bundleIdentifier ?? "").hasPrefix("local.bettergestures.focus") else {
                errorLine("Cannot identify the original foreground application before opening fixtures.")
                exit(2)
            }
            do {
                let data = try JSONSerialization.data(withJSONObject: ["pid": current.processIdentifier, "bundleURL": bundle.path], options: [.sortedKeys])
                try data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("original-foreground.json"), options: .atomic)
                exit(0)
            } catch { errorLine("\(error)"); exit(2) }
        }
        if CommandLine.arguments.dropFirst().first == "--preflight" {
            let trusted = AXIsProcessTrusted(), post = CGPreflightPostEventAccess()
            print("AX=\(trusted) post=\(post)")
            exit(trusted && post ? 0 : 2)
        }
        guard CommandLine.arguments.count == 6 else {
            errorLine("usage: sender DIRECTORY baseline|candidate FIRST_TRIAL REPETITIONS matrix|benchmark")
            exit(2)
        }
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            errorLine("Accessibility/event-post permission missing; no permission prompt was requested.")
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        // NSWorkspace's activation notifications must be attached to the running main loop.
        // Initializing it on this sender's worker can leave its foreground snapshot stale.
        _ = NSWorkspace.shared.frontmostApplication
        DispatchQueue.global(qos: .userInitiated).async {
            do { try run(); exit(0) }
            catch { errorLine("\(error)"); exit(1) }
        }
        app.run()
    }

    /// Retire only this run's two UI fixtures. Recheck both identity and path before force-exit;
    /// no process-name matching, shell kill, permission request or UI launch is involved.
    @MainActor
    static func cleanup(_ directory: URL) throws -> Int32 {
        let expected = [
            "local.bettergestures.focus29.host": directory.appendingPathComponent("Host.app"),
            "local.bettergestures.focus29.receiver": directory.appendingPathComponent("Receiver.app")
        ]
        func matches(_ app: NSRunningApplication) -> Bool {
            guard let id = app.bundleIdentifier, let path = expected[id] else { return false }
            return app.bundleURL?.standardizedFileURL == path && !app.isTerminated
        }
        let initial = NSWorkspace.shared.runningApplications.filter(matches)
        let originalPIDs = Set(initial.map(\.processIdentifier))
        func remaining() -> [NSRunningApplication] {
            NSWorkspace.shared.runningApplications.filter { originalPIDs.contains($0.processIdentifier) && matches($0) }
        }
        func waitForExit(seconds: TimeInterval = 2) {
            let deadline = Date().addingTimeInterval(seconds)
            while !remaining().isEmpty && Date() < deadline {
                // Keep NSRunningApplication's main-loop-backed liveness state current.
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
        }
        struct OriginalForeground: Decodable {
            let pid: pid_t
            let bundleURL: String
        }
        let saved = try? Data(contentsOf: directory.appendingPathComponent("original-foreground.json"))
        let original = saved.flatMap { try? JSONDecoder().decode(OriginalForeground.self, from: $0) }
        let originalApp = original.flatMap { item in
            NSRunningApplication(processIdentifier: item.pid).flatMap { app in
                app.bundleURL?.standardizedFileURL.path == item.bundleURL ? app : nil
            }
        }
        let foregroundBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        try Data().write(to: directory.appendingPathComponent("done"), options: .atomic)
        // Let the receiver's 150 ms foreground-restoration callback finish before requesting exit.
        waitForExit(seconds: 0.25)
        let requested = remaining().map { ["pid": $0.processIdentifier, "accepted": $0.terminate()] as [String: Any] }
        waitForExit()
        let forced = remaining().map { ["pid": $0.processIdentifier, "accepted": $0.forceTerminate()] as [String: Any] }
        waitForExit()
        let left = NSWorkspace.shared.runningApplications.filter(matches).map(\.processIdentifier)
        let report: [String: Any] = ["directory": directory.path, "terminate": requested,
                                      "forceTerminate": forced, "remainingPIDs": left,
                                      "originalForegroundAvailable": originalApp?.isTerminated == false,
                                      "foregroundBefore": foregroundBefore,
                                      "foregroundAfter": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        FileHandle.standardOutput.write(data + Data([10]))
        return left.isEmpty ? 0 : 1
    }

    enum Failure: Error { case failed(String) }
    static func read(_ name: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: Probe.directory.appendingPathComponent(name)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    static func write(_ name: String, _ value: [String: Any]) throws {
        let bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        try bytes.write(to: Probe.directory.appendingPathComponent(name), options: .atomic)
    }
    static func wait(_ label: String, seconds: Double = 2, until predicate: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !predicate() {
            guard Date() < deadline else { throw Failure.failed("Timed out waiting for \(label)") }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
    static func foregroundPID() -> pid_t {
        PendingWindowShortcut.captureOnMain(until: .now() + .milliseconds(300)) {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }() ?? 0
    }
    static func receipts(trial: Int, host: Bool = false) -> [[String: Any]] {
        let name = host ? "host-receipts.jsonl" : "receipts.jsonl"
        guard let text = try? String(contentsOf: Probe.directory.appendingPathComponent(name), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            guard let object = try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any],
                  object["trial"] as? Int == trial else { return nil }
            return object
        }
    }

    struct AXRead {
        let error: AXError
        let value: CFTypeRef?
        var noValue: Bool { error == .noValue }
        var element: AXUIElement? {
            guard error == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        var boolean: Bool? {
            guard error == .success, let value, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
            let boolean = value as! CFBoolean
            return CFBooleanGetValue(boolean)
        }
        var string: String? {
            guard error == .success, let value, CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
            return value as? String
        }
        var metadata: [String: Any] { ["status": error.rawValue, "hasValue": value != nil, "noValue": noValue] }
    }
    static func axRead(_ element: AXUIElement, _ name: String) -> AXRead {
        _ = AXUIElementSetMessagingTimeout(element, 0.15)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return AXRead(error: error, value: error == .success ? value : nil)
    }
    static func owner(_ element: AXUIElement?) -> pid_t {
        guard let element else { return 0 }
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : 0
    }
    static func windowNumber(_ element: AXUIElement?) -> CGWindowID {
        guard let element, let handle = dlopen(nil, RTLD_LAZY) else { return 0 }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "_AXUIElementGetWindow") else { return 0 }
        typealias Getter = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
        let getter = unsafeBitCast(symbol, to: Getter.self)
        var number: CGWindowID = 0
        return getter(element, &number) == .success ? number : 0
    }

    // Independently interrogate the OS before production dispatch. No focus result is
    // injected into production code, and a nil fixture override does not prove noValue.
    static func axSnapshot(pid: pid_t, checkWindowList: Bool) -> [String: Any] {
        let system = AXUIElementCreateSystemWide(), app = AXUIElementCreateApplication(pid)
        let systemElement = axRead(system, kAXFocusedUIElementAttribute)
        let systemApp = axRead(system, kAXFocusedApplicationAttribute)
        let appElement = axRead(app, kAXFocusedUIElementAttribute)
        let appWindow = axRead(app, kAXFocusedWindowAttribute)
        let front = axRead(app, kAXFrontmostAttribute)
        var snapshot: [String: Any] = [
            "systemElement": systemElement.metadata, "systemApp": systemApp.metadata,
            "systemAppPID": owner(systemApp.element), "systemElementPID": owner(systemElement.element),
            "appElement": appElement.metadata, "appWindow": appWindow.metadata,
            "appWindowPID": owner(appWindow.element), "appWindowNumber": windowNumber(appWindow.element),
            "frontmost": front.metadata,
            "reproducedNoValue": systemElement.noValue && appElement.noValue
        ]
        if let value = front.boolean { snapshot["frontmostValue"] = value }
        if checkWindowList { snapshot["appWindows"] = axRead(app, kAXWindowsAttribute).metadata }
        if let window = appWindow.element {
            for (label, name) in [("role", kAXRoleAttribute), ("subrole", kAXSubroleAttribute),
                                  ("modal", kAXModalAttribute), ("minimized", kAXMinimizedAttribute)] {
                let read = axRead(window, name)
                snapshot[label] = read.metadata
                if label == "modal" || label == "minimized" {
                    if let value = read.boolean { snapshot[label + "Value"] = value }
                } else if let value = read.string { snapshot[label + "Value"] = value }
            }
        }
        let validWindowIdentity = appWindow.element != nil && owner(appWindow.element) == pid &&
            windowNumber(appWindow.element) != 0 && front.boolean != nil && snapshot["roleValue"] != nil
        snapshot["validWindowIdentity"] = validWindowIdentity
        snapshot["validFocusMetadata"] = validWindowIdentity &&
            snapshot["subroleValue"] != nil && snapshot["modalValue"] != nil && snapshot["minimizedValue"] != nil
        return snapshot
    }

    static func hostCommand(trial: Int, panel: Bool) throws {
        let serial = trial * 10 + (panel ? 2 : 1)
        try write("host-request.json", ["serial": serial, "scenario": panel ? "noValue-host-panel" : "reset"])
        try wait("host panel state") { read("host-ready.json")?["serial"] as? Int == serial }
    }

    static func observedState(trial: Int, phase: Int) throws -> (receiver: [String: Any], host: [String: Any]) {
        let serial = trial * 10 + phase
        try write("audit-request.json", ["serial": serial])
        try wait("fixture key-window observation") {
            read("receiver-state.json")?["serial"] as? Int == serial && read("host-state.json")?["serial"] as? Int == serial
        }
        return (read("receiver-state.json")!, read("host-state.json")!)
    }

    static func run() throws {
        let version = CommandLine.arguments[2]
        let phase = CommandLine.arguments[5]
        // Both senders use today's expectations when comparing a frozen source
        // archive with a new candidate. The old build 31 matrix keeps its refusals.
        #if CLOSE_FOCUS_CANDIDATE
        let supportsExtendedTargets = true
        #else
        let supportsExtendedTargets = false
        #endif
        guard ["baseline", "candidate"].contains(version),
              var trial = Int(CommandLine.arguments[3]), let repeats = Int(CommandLine.arguments[4]),
              trial > 0, trial < 100_000, (1...20).contains(repeats),
              let receiver = read("receiver.json"),
              let pid = receiver["pid"] as? Int32, Probe.accepts(pid),
              let host = read("host.json"), let hostPID = host["pid"] as? Int32,
              NSRunningApplication(processIdentifier: hostPID)?.bundleURL?.standardizedFileURL
                == Probe.directory.appendingPathComponent("Host.app"),
              NSRunningApplication(processIdentifier: hostPID)?.bundleIdentifier == "local.bettergestures.focus29.host" else {
            throw Failure.failed("Invalid fixture identity or arguments")
        }
        let firstTrial = trial
        #if PIPELINE_ACCEPTANCE
        if phase == "interactions" {
            try interactions(version: version, first: firstTrial, repeats: repeats, pid: pid)
            return
        }
        #endif
        guard ["matrix", "benchmark"].contains(phase) else { throw Failure.failed("Unsupported phase") }
        let scenarios = phase == "matrix"
            ? ["ordinary", "sibling", "empty", "custom", "sheet", "panel", "noValue", "noValue-sibling",
               "noValue-blocked", "noValue-sheet-parent", "noValue-panel-sibling", "noValue-panel", "noValue-host-panel", "noValue-unlisted",
               "noValue-panel-t", "noValue-modal", "noValue-sheet"]
            : ["ordinary", "panel", "noValue"]
        var results: [[String: Any]] = []
        for iteration in 0..<repeats {
            for scenario in scenarios {
                defer { trial += 1 }
                let held = CGEventSource.flagsState(.hidSystemState)
                guard held.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn, .maskAlphaShift]).isEmpty else {
                    throw Failure.failed("A physical modifier or Caps Lock is active; stopped before generating input")
                }
                let noValuePanel = scenario == "noValue-panel" || scenario == "noValue-panel-t"
                let isPanel = scenario == "panel" || noValuePanel
                let newTargetCase = noValuePanel || scenario == "noValue-modal" || scenario == "noValue-sheet"
                let shortcut = try KeyShortcut(parsing: scenario == "noValue-panel-t" ? "cmd+t" : "cmd+w")
                let startsInSibling = ["sibling", "noValue-sibling", "noValue-blocked", "noValue-sheet-parent", "noValue-panel-sibling"].contains(scenario)
                try hostCommand(trial: trial, panel: false)
                let desiredForeground = isPanel ? hostPID : pid
                let activationStarted = ProcessInfo.processInfo.systemUptime
                try write("activation.json", ["trial": trial, "pid": desiredForeground])
                do {
                    try wait("cooperative fixture activation", seconds: 5) {
                        foregroundPID() == desiredForeground
                    }
                } catch {
                    try write("activation-failure.json", ["trial": trial, "scenario": scenario,
                        "expectedForegroundPID": desiredForeground, "observedForegroundPID": foregroundPID(),
                        "elapsedMS": (ProcessInfo.processInfo.systemUptime - activationStarted) * 1_000])
                    throw error
                }
                let activationMS = (ProcessInfo.processInfo.systemUptime - activationStarted) * 1_000
                try write("request.json", ["trial": trial, "scenario": scenario,
                                           "senderPID": ProcessInfo.processInfo.processIdentifier])
                try wait("receiver setup") { read("ready.json")?["trial"] as? Int == trial }
                guard let ready = read("ready.json"), let window = ready["window"] as? UInt32,
                      ready["setupReady"] as? Bool == true,
                      let initialKeyWindow = ready["keyWindow"] as? UInt32,
                      let expectedKeyWindow = ready["expectedKeyWindow"] as? UInt32,
                      let x = ready["x"] as? Double, let y = ready["y"] as? Double,
                      ready["pid"] as? Int32 == pid else { throw Failure.failed("Invalid ready metadata") }
                guard initialKeyWindow == expectedKeyWindow,
                      startsInSibling ? expectedKeyWindow != window : expectedKeyWindow == window else {
                    throw Failure.failed("Fixture did not establish the requested initial key window for \(scenario)")
                }
                if scenario == "noValue-host-panel" { try hostCommand(trial: trial, panel: true) }
                let observed = try observedState(trial: trial, phase: 3)
                let unlisted = scenario == "noValue-unlisted"
                let ax = axSnapshot(pid: pid, checkWindowList: unlisted)
                let frontBefore = foregroundPID()
                if scenario == "sibling" || scenario == "noValue-sibling" {
                    // The ready packet can predate a delayed AppKit key-window change.
                    guard frontBefore == pid, observed.receiver["keyWindow"] as? UInt32 == initialKeyWindow,
                          ax["validWindowIdentity"] as? Bool == true, ax["appWindowPID"] as? Int32 == pid,
                          ax["appWindowNumber"] as? UInt32 == initialKeyWindow, ax["frontmostValue"] as? Bool == true else {
                        throw Failure.failed("Sibling lost keyboard focus before trial \(trial)")
                    }
                }
                if isPanel, frontBefore != hostPID {
                    throw Failure.failed("Fixture failed to create a cross-process nonactivating panel")
                }
                if scenario.hasPrefix("noValue"), ax["reproducedNoValue"] as? Bool != true {
                    try write("ax-precondition-failure.json", ["trial": trial, "scenario": scenario, "ax": ax,
                        "receiverState": observed.receiver, "hostState": observed.host])
                    throw Failure.failed("The OS did not expose both system and application noValue in \(scenario); not a reproduced test")
                }
                // A sheet may omit ordinary-window subrole/modal/minimized metadata.
                let validCaseMetadata = ["noValue-sheet-parent", "noValue-sheet"].contains(scenario)
                    ? ax["validWindowIdentity"] as? Bool == true && ax["roleValue"] as? String == kAXSheetRole
                    : ax["validFocusMetadata"] as? Bool == true
                if scenario.hasPrefix("noValue"), !validCaseMetadata {
                    try write("ax-precondition-failure.json", ["trial": trial, "scenario": scenario, "ax": ax,
                        "receiverState": observed.receiver, "hostState": observed.host])
                    throw Failure.failed("Focused-window metadata was missing or invalid in \(scenario); the declared case was not established")
                }
                if scenario.hasPrefix("noValue"), scenario != "noValue-host-panel",
                   ax["appWindowPID"] as? Int32 != pid || ax["appWindowNumber"] as? UInt32 != observed.receiver["keyWindow"] as? UInt32 {
                    throw Failure.failed("AX focused window differs from the fixture's actual key window in \(scenario)")
                }
                if ["noValue-blocked", "noValue-sheet-parent", "noValue-panel-sibling"].contains(scenario),
                   observed.receiver["blocksTargetFocus"] as? Bool != true {
                    throw Failure.failed("Negative sibling fixture did not prevent target activation")
                }
                if scenario == "noValue-panel-sibling" {
                    guard observed.receiver["panelIsKey"] as? Bool == true,
                          observed.receiver["panelWindow"] as? UInt32 == observed.receiver["keyWindow"] as? UInt32,
                          ax["roleValue"] as? String == kAXWindowRole,
                          ax["subroleValue"] as? String == kAXSystemDialogSubrole else {
                        throw Failure.failed("The competing key window was not the Receiver panel")
                    }
                }
                if scenario == "noValue-host-panel" {
                    guard observed.host["panelIsKey"] as? Bool == true, frontBefore == pid,
                          observed.host["keyWindow"] as? UInt32 == observed.host["panelWindow"] as? UInt32 else {
                        throw Failure.failed("Host did not establish a nonactivating panel over the active Receiver")
                    }
                }
                let exactKeyWindow = ax["appWindowPID"] as? Int32 == pid && ax["appWindowNumber"] as? UInt32 == window &&
                    observed.receiver["keyWindow"] as? UInt32 == window && ax["frontmostValue"] as? Bool == true
                if newTargetCase {
                    let validPanel = !noValuePanel || (ax["roleValue"] as? String == kAXWindowRole &&
                        ax["subroleValue"] as? String == kAXSystemDialogSubrole && observed.receiver["panelWindow"] as? UInt32 == window &&
                        observed.receiver["panelIsKey"] as? Bool == true)
                    let validModal = scenario != "noValue-modal" || (observed.receiver["modalWindow"] as? UInt32 == window &&
                        ax["roleValue"] as? String == kAXWindowRole && ax["modalValue"] as? Bool == true)
                    guard exactKeyWindow, validPanel, validModal else {
                        try write("ax-precondition-failure.json", ["trial": trial, "scenario": scenario, "targetWindow": window,
                            "ax": ax, "receiverState": observed.receiver, "hostState": observed.host])
                        throw Failure.failed("AX and AppKit did not establish the intended focused target in \(scenario)")
                    }
                }
                // Classify the competing-panel case using independently observed OS/receiver facts.
                let exactOrdinaryWindow = exactKeyWindow &&
                    ax["roleValue"] as? String == kAXWindowRole && ax["subroleValue"] as? String == kAXStandardWindowSubrole &&
                    ax["modalValue"] as? Bool == false && ax["minimizedValue"] as? Bool == false &&
                    ax["validFocusMetadata"] as? Bool == true
                if unlisted {
                    let list = ax["appWindows"] as? [String: Any]
                    let missing = [AXError.noValue, .attributeUnsupported, .notImplemented].map(\.rawValue)
                    guard exactOrdinaryWindow, let status = list?["status"] as? Int32,
                          missing.contains(status), list?["hasValue"] as? Bool == false else {
                        try write("ax-precondition-failure.json", ["trial": trial, "scenario": scenario, "ax": ax,
                            "receiverState": observed.receiver])
                        throw Failure.failed("The exact key window and unavailable AXWindows were not established")
                    }
                }
                let shouldDeliver = !["noValue-blocked", "noValue-sheet-parent", "noValue-panel-sibling"].contains(scenario) &&
                    (scenario != "noValue-host-panel" || exactOrdinaryWindow) && (!newTargetCase || supportsExtendedTargets)
                let point = CGPoint(x: x, y: y)
                let hit = PendingWindowShortcut.captureOnMain(until: .now() + .milliseconds(500)) {
                    PendingWindowShortcut.interactiveWindow(at: point)
                }()
                guard hit == window else { throw Failure.failed("Controlled point does not hit requested window in \(scenario)") }
                let target = Probe.Target(trial: trial, pid: pid, window: window, point: point)
                Probe.state.withLock { $0 = .init(target: target) }
                #if PIPELINE_ACCEPTANCE
                guard phase == "benchmark" else { throw Failure.failed("Expected benchmark") }
                let pipeline = PipelineTrial(foreground: frontBefore, shortcut: shortcut)
                #else
                // Production checks a local generation under a lock. Keep the same cost here;
                // permits/post independently verify the fixture receiver before focus and input.
                let context = ActionContext(excludedBundleIDs: [], frontmostPID: frontBefore,
                    requiresOriginalForeground: false, isCurrent: {
                        Probe.state.withLock { $0.target?.trial == target.trial }
                    })
                #endif
                // The two modifier edges preserve non-key session flags. The main
                // key must carry only Command, regardless of those ambient bits.
                let modifierMask = UInt64(NSEvent.ModifierFlags.deviceIndependentFlagsMask.rawValue)
                let keysMask: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl,
                                              .maskAlphaShift, .maskSecondaryFn, .maskNumericPad, .maskHelp]
                func ambientFlags() throws -> UInt64 {
                    let flags = CGEventSource.flagsState(.combinedSessionState)
                    guard flags.union(CGEventSource.flagsState(.hidSystemState)).intersection(keysMask).isEmpty else {
                        throw Failure.failed("An active modifier invalidated the trial")
                    }
                    return flags.rawValue & modifierMask
                }
                let ambient = try ambientFlags()
                let startedUptime = ProcessInfo.processInfo.systemUptime
                let started = DispatchTime.now().uptimeNanoseconds
                #if PIPELINE_ACCEPTANCE
                let frameStarted = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let (terminal, routeStarted, captureReturned) = try pipeline.dispatch()
                let outcome = terminal.outcome
                #else
                let deadline = DispatchTime.now() + .milliseconds(500)
                let routeStarted = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let prepared = ShortcutSender.capture(.focusedShortcut(shortcut), context: context, until: deadline)
                let captureReturned = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let outcome = prepared()
                #endif
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                #if CLOSE_FOCUS_CANDIDATE
                let sent = outcome.sentShortcut
                let outcomeName = outcome.receiptName
                let failure: GestureOutcome
                if case .closeNotSent(let reason, _) = outcome { failure = reason } else { failure = outcome }
                #else
                let sent = outcome == .sent
                let outcomeName = String(describing: outcome)
                let failure = outcome
                #endif
                if sent {
                    try wait("complete shortcut receipt", seconds: 1) {
                        receipts(trial: trial).count >= Probe.state.withLock { $0.posts }
                    }
                } else { Thread.sleep(forTimeInterval: 0.05) }
                let events = receipts(trial: trial)
                let hostEvents = receipts(trial: trial, host: true)
                let keys = events.filter { [Int(CGEventType.keyDown.rawValue), Int(CGEventType.keyUp.rawValue)].contains($0["type"] as? Int ?? -1) }
                let keyTypes = keys.compactMap { $0["type"] as? Int }
                let afterFlags = try ambientFlags()
                guard ambient == afterFlags else { throw Failure.failed("Session flags changed during the trial") }
                func modifierFlags(_ event: [String: Any]) -> UInt64? {
                    (event["flags"] as? UInt64).map { $0 & modifierMask }
                }
                let correctPair = keyTypes == [Int(CGEventType.keyDown.rawValue), Int(CGEventType.keyUp.rawValue)] &&
                    keys.allSatisfy { $0["window"] as? UInt32 == window && $0["keyWindow"] as? UInt32 == window &&
                        $0["receiverPID"] as? Int32 == pid && $0["sourcePID"] as? Int32 == ProcessInfo.processInfo.processIdentifier &&
                        $0["keyCode"] as? Int == Int(shortcut.keyCode) && modifierFlags($0) == CGEventFlags.maskCommand.rawValue }
                let edges = events.compactMap { $0["type"] as? Int }
                let modifierEvents = events.filter { $0["type"] as? Int == Int(CGEventType.flagsChanged.rawValue) }
                let balanced = modifierEvents.isEmpty || (modifierEvents.count == 2 &&
                    modifierEvents.allSatisfy { $0["keyCode"] as? Int == 55 } &&
                    modifierFlags(modifierEvents[0]) == (ambient | CGEventFlags.maskCommand.rawValue) &&
                    modifierFlags(modifierEvents[1]) == ambient)
                let completeChord = edges == [CGEventType.flagsChanged, .keyDown, .keyUp, .flagsChanged].map { Int($0.rawValue) } && balanced
                let state = Probe.state.withLock { $0 }
                let frontAfter = foregroundPID()
                let mustPreserveHost = scenario == "panel" || (noValuePanel && supportsExtendedTargets)
                let preserved = frontAfter == frontBefore && events.allSatisfy { $0["foregroundPID"] as? Int32 == frontBefore }
                let focusRefused = failure == .focusFailed || (failure == .timedOut && state.windowListReads > 0)
                let correctDelivery = shouldDeliver ? sent && correctPair && completeChord : focusRefused && events.isEmpty
                let exactProcess = events.allSatisfy { $0["receiverPID"] as? Int32 == pid &&
                    $0["sourcePID"] as? Int32 == ProcessInfo.processInfo.processIdentifier }
                let expectedLookup = !unlisted || state.windowListReads == 0
                let passed = correctDelivery && expectedLookup && exactProcess && (!mustPreserveHost || preserved) &&
                    state.rejectedTargets == 0 && state.deniedPosts == 0 && hostEvents.isEmpty && state.posts == events.count
                let after = try observedState(trial: trial, phase: 4)
                var result: [String: Any] = ["version": version, "trial": trial, "scenario": scenario, "phase": phase,
                    "outcome": outcomeName, "elapsedMS": elapsed, "passed": passed,
                    "ambientFlags": ambient, "ambientAfter": afterFlags,
                    "iteration": iteration, "firstTrial": firstTrial, "expectedDelivery": shouldDeliver, "axBefore": ax,
                    "receiverStateBefore": observed.receiver, "hostStateBefore": observed.host,
                    "receiverStateAfter": after.receiver, "hostStateAfter": after.host,
                    "activationMS": activationMS,
                    "targetPID": pid, "targetWindow": window, "senderPID": ProcessInfo.processInfo.processIdentifier, "foregroundBefore": frontBefore,
                    "initialKeyWindow": initialKeyWindow, "expectedKeyWindow": expectedKeyWindow,
                    "foregroundAfter": frontAfter, "foregroundPreserved": preserved,
                    "correctKeyPair": correctPair, "completeChord": completeChord, "modifiersBalanced": balanced,
                    "posts": state.posts, "deniedPosts": state.deniedPosts, "rejectedTargets": state.rejectedTargets,
                    "windowListReads": state.windowListReads,
                    "receipts": events, "hostReceipts": hostEvents]
                if let received = keys.first?["uptime"] as? Double { result["firstKeyReceiptMS"] = (received - startedUptime) * 1_000 }
                if phase == "benchmark", passed {
                    guard let resolved = state.targetResolved, let first = state.firstPost, let main = state.mainKeyPost,
                          let received = keys.first?["monitorEntryNS"] as? UInt64,
                          routeStarted <= captureReturned, captureReturned <= resolved, resolved <= first,
                          first <= main, main <= received else { throw Failure.failed("Missing or unordered timing markers") }
                    func ms(_ start: UInt64, _ end: UInt64) -> Double { Double(end - start) / 1_000_000 }
                    #if PIPELINE_ACCEPTANCE
                    guard frameStarted <= routeStarted, let capture = terminal.timing.capture,
                          let queue = terminal.timing.queue, let dispatch = terminal.timing.dispatch else {
                        throw Failure.failed("Incomplete pipeline timing")
                    }
                    result["pipelineMS"] = ["recognition": terminal.timing.recognition * 1000,
                        "capture": capture * 1000, "queue": queue * 1000, "dispatch": dispatch * 1000,
                        "frameToReceiver": ms(frameStarted, received)]
                    #endif
                    result["stagesMS"] = [
                        "captureCall": ms(routeStarted, captureReturned),
                        "targetResolved": ms(routeStarted, resolved),
                        "targetToFirstPost": ms(resolved, first),
                        "firstPostToMainPost": ms(first, main),
                        "mainPostToReceiver": ms(main, received),
                        "startToReceiver": ms(routeStarted, received)
                    ]
                }
                results.append(result)
                try write("\(version)-\(phase)-\(firstTrial)-results.json", ["results": results])
                let line = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                FileHandle.standardOutput.write(line + Data([10]))
            }
        }
        if results.contains(where: { $0["passed"] as? Bool != true }) {
            throw Failure.failed("\(version) did not meet the independently declared case expectations; inspect its result file")
        }
    }
}
