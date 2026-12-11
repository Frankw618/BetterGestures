import AppKit
import ApplicationServices
import Darwin
import Foundation
import os
#if PRODUCTION
import GestureCore
#endif

enum TrialFailure: Error { case failed(String) }

enum Probe {
    struct Target: Sendable {
        var pid: pid_t
        var id: UInt32
        var point: CGPoint
        var tag: Int64
    }
    struct Counters: Sendable {
        var target: Target?
        var sent = 0
        var denied = 0
        var bindingForeground: pid_t?
        var globalPosts = 0
        var injectCommandChange = false
        var injectedReads: [TimeInterval] = []
        var firstReturnRetry: TimeInterval?
    }
    static let state = OSAllocatedUnfairLock(initialState: Counters())
    // A process-directed AppKit sample can be handled without incrementing the physical
    // HID counters. Supplement one counter only after its tagged Receiver receipt exists.
    static let inputOffsets = OSAllocatedUnfairLock(initialState: [UInt32:UInt32]())
    static func inputCount(_ type: CGEventType, physical: UInt32) -> UInt32 {
        inputOffsets.withLock { physical &+ ($0[type.rawValue] ?? 0) }
    }
    static let directory = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    static var point: CGPoint? { state.withLock { $0.target?.point } }
    static var closeModifierFlags: CGEventFlags {
        let simulated: CGEventFlags? = state.withLock {
            guard $0.injectCommandChange else { return nil }
            $0.injectedReads.append(ProcessInfo.processInfo.systemUptime)
            return $0.injectedReads.count == 1 ? [] : .maskCommand
        }
        return simulated ?? CGEventSource.flagsState(.combinedSessionState)
    }
    static func known(_ pid: pid_t) -> Bool {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid), let url = app.bundleURL?.standardizedFileURL else { return false }
        return ["Receiver", "Host", "Third"].contains {
            url == directory.appendingPathComponent($0+".app", isDirectory: true) &&
            app.bundleIdentifier == "local.bettergestures.focus29."+$0.lowercased()
        }
    }
    #if PRODUCTION
    static func permits(_ window: PendingWindowShortcut.Window) -> Bool {
        let target = state.withLock { $0.target }
        return target?.id == window.id && target?.pid == window.pid && known(window.pid)
    }
    #endif
    static func recordWindowListRead() {}
    static func recordReturnRetry() {
        state.withLock { $0.firstReturnRetry = ProcessInfo.processInfo.systemUptime }
    }
    static func recordFocus() {}
    static func recordHit() {}
    static func rejectGlobal(_ event: CGEvent) { state.withLock { $0.denied += 1 } }
    static func post(_ event: CGEvent, recipient: pid_t) {
        guard let target = state.withLock({ $0.target }), target.pid == recipient, known(recipient),
              [.keyDown, .keyUp, .flagsChanged].contains(event.type) else {
            state.withLock { $0.denied += 1 }
            return
        }
        event.setIntegerValueField(.eventSourceUserData, value: target.tag)
        event.postToPid(recipient)
        state.withLock { $0.sent += 1 }
    }
}

final class Trial {
    typealias Row = [String: Any]
    var serial = Int(Date().timeIntervalSince1970 * 1000)
    let name: String
    var summary: Row = [:]
    var wholeWindowPolicy: Bool {
        #if HISTORICAL_39
        false
        #else
        true
        #endif
    }
    init(_ name: String) { self.name = name }
    func url(_ name: String) -> URL { Probe.directory.appendingPathComponent(name) }
    func read(_ file: String) -> Row {
        guard let bytes = try? Data(contentsOf: url(file)), let value = try? JSONSerialization.jsonObject(with: bytes) as? Row else { return [:] }
        return value
    }
    func write(_ file: String, _ value: Row) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: url(file), options: .atomic)
    }
    func wait(_ label: String, seconds: Double = 2.5, _ ready: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !ready() {
            if ProcessInfo.processInfo.systemUptime >= deadline { throw TrialFailure.failed(label) }
            Thread.sleep(forTimeInterval: 0.009)
        }
    }
    func check(_ condition: Bool, _ label: String) throws { if !condition { throw TrialFailure.failed(label) } }
    func snapshot(_ role: String) -> Row { read(role+"-state.json") }
    func pid(_ role: String) throws -> pid_t {
        var verified: pid_t?
        try wait("Unverified helper "+role, seconds:1) {
            guard let pid = snapshot(role)["pid"] as? pid_t, Probe.known(pid),
                  NSRunningApplication(processIdentifier:pid)?.bundleIdentifier == "local.bettergestures.focus29."+role else { return false }
            verified = pid
            return true
        }
        guard let verified else { throw TrialFailure.failed("Missing helper "+role) }
        return verified
    }
    func window(_ role: String, _ key: String) throws -> Row {
        guard let rows = snapshot(role)["windows"] as? [String:Row], let row = rows[key] else { throw TrialFailure.failed("Missing "+role+"/"+key) }
        return row
    }
    func id(_ role: String, _ key: String) throws -> UInt32 {
        guard let id = try window(role,key)["id"] as? UInt32, id > 0 else { throw TrialFailure.failed("Invalid window ID") }
        return id
    }
    /// Only enumerate our own controlled Receiver. Capture attribute types and tree shape, never another application's content.
    func tabDiagnostics(_ pid: pid_t, windowTitle: String? = nil) -> [Row] {
        guard Probe.known(pid), let expected = snapshot("receiver")["pid"] as? pid_t, pid == expected else { return [] }
        func get(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var object: CFTypeRef?
            return AXUIElementCopyAttributeValue(element,name as CFString,&object) == .success ? object : nil
        }
        var rows: [Row] = []
        func visit(_ element: AXUIElement, parent: Int, depth: Int) {
            guard rows.count < 48, depth < 5 else { return }
            var row: Row = ["parent":parent, "role":get(element,kAXRoleAttribute) as? String ?? ""]
            if let subrole = get(element,kAXSubroleAttribute) as? String { row["subrole"] = subrole }
            for attr in [kAXTabsAttribute,kAXSelectedChildrenAttribute,kAXValueAttribute,kAXSelectedAttribute] {
                guard let value = get(element,attr) else { continue }
                if CFGetTypeID(value) == CFArrayGetTypeID() { row[attr] = (value as? [Any])?.count ?? -1 }
                else if let n = value as? NSNumber { row[attr] = n }
                else { row[attr] = CFGetTypeID(value) == AXUIElementGetTypeID() ? "AXElement" : "other" }
            }
            let i = rows.count
            rows.append(row)
            for child in (get(element,kAXChildrenAttribute) as? [AXUIElement] ?? []) { visit(child,parent:i,depth:depth+1) }
        }
        for w in (get(AXUIElementCreateApplication(pid),kAXWindowsAttribute) as? [AXUIElement] ?? []) {
            if let windowTitle, get(w,kAXTitleAttribute) as? String != windowTitle { continue }
            visit(w,parent:-1,depth:0)
        }
        return rows
    }
    func command(_ role: String, _ op: String, _ fields: Row = [:]) throws {
        _ = try pid(role)
        serial += 1
        var req = fields
        req["id"] = serial; req["op"] = op
        try write(role+"-command.json",req)
        try wait(role+" did not acknowledge "+op) { snapshot(role)["command"] as? Int == serial }
    }
    func front() -> pid_t {
        DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0 }
    }
    func foregroundEvidence() -> Row {
        var result: Row = ["senderMain":front(), "senderWorker":NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0]
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(),kAXFocusedApplicationAttribute as CFString,&focused) == .success,
           let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
            var pid: pid_t = 0
            if AXUIElementGetPid(focused as! AXUIElement,&pid) == .success { result["systemAX"] = pid }
        }
        for role in ["receiver","host","third"] {
            guard let process = try? pid(role) else { continue }
            var isFront: CFTypeRef?
            if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(process),kAXFrontmostAttribute as CFString,&isFront) == .success,
               let value = isFront as? Bool { result[role+"AXFrontmost"] = value }
        }
        return result
    }
    func activate(_ role: String, _ key: String) throws {
        let desired = try pid(role), donor = front()
        guard Probe.known(donor) else { throw TrialFailure.failed("Unexpected foreground; stopped setup") }
        if desired != donor {
            guard let from = ["receiver","host","third"].first(where: { snapshot($0)["pid"] as? pid_t == donor }) else { throw TrialFailure.failed("Unknown donor") }
            try command(from, "yield", ["to":desired])
        }
        try command(role, "activate", ["donor":donor, "window":key])
        let wanted = try id(role,key)
        try wait(role+" did not become exactly key") { front() == desired && snapshot(role)["key"] as? UInt32 == wanted }
    }
    func receipts(_ role: String, tag: Int64) -> [Row] {
        guard let text = try? String(contentsOf: url(role+"-events.jsonl"), encoding: .utf8) else { return [] }
        return text.split(separator:"\n").compactMap { line in
            guard let r = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? Row, r["tag"] as? Int64 == tag else { return nil }
            return r
        }
    }
    #if PRODUCTION
    func tryFollowup(_ role: String, _ key: String, _ nextTag: Int64, keyCode: UInt16 = 17,
                     completion: (@Sendable (GestureOutcome) -> Void)? = nil) throws -> (GestureOutcome, Int) {
        let w = try window(role,key)
        guard let id = w["id"] as? UInt32, let x = w["x"] as? Double, let y = w["y"] as? Double else { throw TrialFailure.failed("Followup window missing") }
        let pid = try pid(role)
        Probe.state.withLock { $0 = .init(target: .init(pid:pid,id:id,point:CGPoint(x:x,y:y),tag:nextTag)) }
        let ctx = ActionContext(excludedBundleIDs:[],frontmostPID:front(),requiresOriginalForeground:false,
                                closeCompletion:completion,isCurrent:{true})
        let shortcut = KeyShortcut(modifiers:.command,keyCode:keyCode)
        let result = ShortcutSender.capture(.focusedShortcut(shortcut), context:ctx, until:.now() + .milliseconds(500))()
        return (result,Probe.state.withLock { $0.sent })
    }
    func verifyRestoredWindow(_ role: String, id: UInt32, tag: Int64) throws {
        let owner = try pid(role)
        // Receiver publishes a snapshot every 15 ms. Sample the first report from
        // after dispatch, rather than using a file written before the return.
        let began = ProcessInfo.processInfo.systemUptime
        let initial = snapshot(role)
        var observed = initial
        try wait("No fresh key-window report", seconds: 0.2) {
            observed = snapshot(role)
            return (observed["time"] as? Double ?? 0) >= began
        }
        let live = front()
        summary["keyProof"] = ["requestedAt": began, "previous": initial, "observed": observed, "front": live] as Row
        try check(live == owner && observed["pid"] as? pid_t == owner &&
                  observed["front"] as? pid_t == owner && observed["key"] as? UInt32 == id,
                  "Expected window does not own the keyboard")
        let original = Probe.state.withLock { $0 }
        defer { Probe.state.withLock { $0 = original } }
        Probe.state.withLock { $0 = .init(target: .init(pid:owner,id:id,point:.zero,tag:tag)) }
        for down in [true,false] {
            guard let event = CGEvent(keyboardEventSource:nil,virtualKey:0,keyDown:down) else { throw TrialFailure.failed("Failed to create key proof") }
            event.flags = []
            Probe.post(event,recipient:owner)
        }
        try wait("Marked key did not reach the expected window's handler") {
            receipts(role,tag:tag).contains { $0["kind"] as? String == "restoredWindowKey" && $0["id"] as? UInt32 == id }
        }
        try check(front() == owner && snapshot(role)["key"] as? UInt32 == id,"Focus changed during the original-window key proof")
        summary["restoredKeyEvents"] = receipts(role,tag:tag)
    }
    #endif
    static func preflight() -> Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() }
    func prepare() throws {
        let pid = front()
        guard let app = NSRunningApplication(processIdentifier:pid), !Probe.known(pid),
              let path = app.bundleURL?.path else { throw TrialFailure.failed("Missing original frontmost app") }
        try write("original.json", ["pid":app.processIdentifier, "path":path])
    }
    func ambientModifierFlags() throws -> Int {
        let visibleMask = UInt64(NSEvent.ModifierFlags.deviceIndependentFlagsMask.rawValue)
        let combined = CGEventSource.flagsState(.combinedSessionState).rawValue & visibleMask
        let hid = CGEventSource.flagsState(.hidSystemState).rawValue & visibleMask
        let keys: CGEventFlags = [.maskCommand,.maskShift,.maskControl,.maskAlternate,.maskAlphaShift,.maskSecondaryFn,.maskNumericPad,.maskHelp]
        // The combined session may contain non-key bits absent from physical HID state.
        // Keep the complete session snapshot for exact modifier-edge receipt checks below.
        try check((combined | hid) & keys.rawValue == 0,
                  "Release physical modifiers before this test (session=\(combined), HID=\(hid))")
        return Int(combined)
    }

    func run() throws {
        guard Self.preflight() else { throw TrialFailure.failed("No AX/event-post grants; no prompt shown") }
        #if BINDING_ACCEPTANCE
        if name.hasPrefix("binding-") { try runBinding(); return }
        #endif
        #if INPUT_INTERRUPTION_ACCEPTANCE
        if name.hasPrefix("during-input-") { try runDuringInput(); return }
        #endif
        #if PRODUCTION
        if name.hasPrefix("session-") { try runPersistent(); return }
        if name.hasPrefix("native-tab-") || name == "overlapping-windows" {
            try runWindowContainer()
            return
        }
        #endif
        let prototype = name == "unprotected"
        let withdrawing = name.hasPrefix("cross-withdrawing")
        let delayedSheet = name == "cross-withdrawing-sheet"
        let delayedTakeover = name == "cross-withdrawing-takeover"
        let ambient = try ambientModifierFlags()
        let same = prototype || name.hasPrefix("same-") || name == "already" || name.hasPrefix("fenced-")
        let sourceRole = same ? "receiver" : "host", sourceKey = same ? "one" : "two"
        let behavior: String
        switch name {
        case "cross-profile": behavior = "profile"
        case "cross-withdrawing": behavior = "windowHandlerWithdrawing"
        case "cross-withdrawing-sheet": behavior = "windowHandlerWithdrawingSheet"
        case "cross-withdrawing-takeover": behavior = "windowHandlerWithdrawingTakeover"
        case "same-tab", "cross-tab": behavior = "tab"
        case "cross-sheet": behavior = "sheet"
        case "retained-close", "retained-last-window": behavior = "retainedClose"
        case "same-ignore", "cross-ignore", "fenced-user-selected", "retained-order-out": behavior = "ignore"
        default: behavior = "close"
        }
        let delay: Int
        if withdrawing { delay = 330 }
        else if name == "retained-order-out" { delay = 1800 }
        else if name.hasPrefix("fenced-") { delay = 1500 }
        else if name == "rapid-cross" { delay = 385 }
        else if name.contains("late") { delay = 1000 }
        else if prototype || same || name == "user-switch" || name == "origin-gone" { delay = 230 }
        else { delay = 55 }
        for role in ["host","receiver","third"] {
            try command(role, "reset", ["behavior":role == "receiver" ? behavior : "close","delay":role == "receiver" ? delay : 30])
        }
        try activate("receiver","one")
        if behavior == "profile" {
            let receiver = AXUIElementCreateApplication(try pid("receiver"))
            var value: CFTypeRef?
            try check(AXUIElementCopyAttributeValue(receiver,kAXFocusedUIElementAttribute as CFString,&value) == .noValue,"Receiver did not expose expected noValue")
            try check(AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(),kAXFocusedUIElementAttribute as CFString,&value) == .noValue,"System did not expose expected noValue")
            try check(AXUIElementCopyAttributeValue(receiver,kAXFocusedWindowAttribute as CFString,&value) == .success,"Missing actual AX window")
        }
        try activate(sourceRole, sourceKey)
        if name == "retained-last-window" {
            try command("receiver","withdraw",["window":"one"])
            try check(try window("receiver","one")["visible"] as? Bool == false,"B1 remained visible before the close")
        }
        let targetKey = name == "already" ? "one" : "two"
        let targetID = try id("receiver",targetKey), sourceID = try id(sourceRole,sourceKey)
        let rpid = try pid("receiver"), sourcePID = try pid(sourceRole)
        guard let x = try window("receiver",targetKey)["x"] as? Double, let y = try window("receiver",targetKey)["y"] as? Double else { throw TrialFailure.failed("Missing point") }
        let tag = Int64(0x4247523900000000) | Int64(UInt32(truncatingIfNeeded: serial))
        let injectCommandChange = name == "failed-after-activation"
        Probe.state.withLock {
            $0 = .init(target: .init(pid:rpid,id:targetID,point:CGPoint(x:x,y:y),tag:tag))
            $0.injectCommandChange = injectCommandChange
        }
        let started = ProcessInfo.processInfo.systemUptime
        summary = ["scenario":name, "ambientFlags": ambient,"source":sourceID, "target":targetID, "tag":tag, "before":snapshot(sourceRole),
                   "hidKeysBefore":CGEventSource.counterForEventType(.hidSystemState,eventType:.keyDown),
                   "hidLeftBefore":CGEventSource.counterForEventType(.hidSystemState,eventType:.leftMouseDown)]
        if behavior == "tab" { summary["tabAXBefore"] = tabDiagnostics(rpid) }
        if prototype {
            try activate("receiver","two")
            let chord: [(CGEventType,CGKeyCode,CGEventFlags)] = [
                (.flagsChanged,55,.maskCommand), (.keyDown,13,.maskCommand),
                (.keyUp,13,.maskCommand), (.flagsChanged,55,[])
            ]
            for (type, key, flags) in chord {
                guard let event = CGEvent(keyboardEventSource:nil, virtualKey:key, keyDown:type != .keyUp) else { throw TrialFailure.failed("Key event creation failed") }
                event.type = type
                event.flags = flags
                Probe.post(event, recipient:rpid)
            }
            try wait("Unprotected target never saw the delayed key") { receipts("receiver", tag:tag).contains { $0["kind"] as? String == "queued" && $0["id"] as? UInt32 == targetID } }
            try activate("receiver","one")
        } else {
            #if PRODUCTION
            let shortcut = KeyShortcut(modifiers:.command, keyCode:13)
            let callbacks = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
            let completion: @Sendable (GestureOutcome) -> Void = { outcome in callbacks.withLock { $0.append(outcome) } }
            let context = ActionContext(excludedBundleIDs:[], frontmostPID:sourcePID, requiresOriginalForeground:false,
                                        closeCompletion:name == "rapid-cross" || withdrawing ? completion : nil, isCurrent:{true})
            let prepared = ShortcutSender.capture(.focusedShortcut(shortcut), context:context, until:.now() + .milliseconds(500))
            if name == "user-switch" || name == "origin-gone" || name == "retained-order-out" {
                let directory = Probe.directory
                let intervention = name
                DispatchQueue.global().async {
                    let takeover = Trial("takeover")
                    do {
                        try takeover.wait("No W before takeover") { takeover.receipts("receiver",tag:tag).contains { $0["kind"] as? String == "queued" } }
                        if intervention == "user-switch" { try takeover.activate("third","one") }
                        else if intervention == "retained-order-out" { try takeover.command("receiver","withdraw",["window":"two"]) }
                        else { try takeover.command("host","retire",["window":"two"]) }
                    } catch {
                        try? String(describing:error).write(to: directory.appendingPathComponent("takeover-error.txt"),atomically:true,encoding:.utf8)
                    }
                }
            }
            var outcome = prepared()
            if withdrawing {
                let sibling = try id("receiver","one")
                try check(outcome == .pending,"Background close did not start a return")
                try wait("Did not observe the target gone from AX while WindowServer still showed it",seconds:0.8) {
                    guard receipts("receiver",tag:tag).contains(where: { $0["kind"] as? String == "withdrawing" }) else { return false }
                    let observation = receiverInventory(rpid)
                    summary["lastWithdrawalObservation"] = observation
                    guard observation["cgComplete"] as? Bool == true, let cg = observation["cgOwned"] as? [Row],
                          cg.contains(where: { $0["id"] as? UInt32 == targetID && $0["visible"] as? Bool == true }),
                          observation["appFocused"] as? UInt32 == sibling, observation["axWindowCount"] as? Int == 1,
                          observation["axWindows"] as? [UInt32] == [sibling] else { return false }
                    summary["duringWithdrawal"] = observation
                    return true
                }
                if delayedSheet || delayedTakeover {
                    try wait("Router did not witness the unsettled target", seconds: 0.8) {
                        Probe.state.withLock { $0.firstReturnRetry != nil } || !callbacks.withLock { $0.isEmpty }
                    }
                    guard let observed = Probe.state.withLock({ $0.firstReturnRetry }), callbacks.withLock({ $0.isEmpty }) else {
                        throw TrialFailure.failed("Return ended before intervention")
                    }
                    summary["withdrawalObservedAt"] = observed
                    try check(front() == rpid, "Receiver lost foreground before withdrawal intervention")
                    if delayedTakeover { try activate("third","one") }
                    summary["releaseTime"] = ProcessInfo.processInfo.systemUptime
                    try command("receiver","completeWithdrawal",["tag":tag])
                }
                try wait("Missing return after target withdrawal") { !callbacks.withLock { $0.isEmpty } }
                let results = callbacks.withLock { $0 }
                try check(results.count == 1,"Expected a single close completion")
                outcome = results[0]
                if delayedSheet {
                    summary["sheetAXAtCompletion"] = tabDiagnostics(rpid)
                    summary["sheetInventoryAtCompletion"] = receiverInventory(rpid)
                }
            }
            if name == "failed-after-activation" {
                summary["outcome"] = outcome.receiptName
                try check(outcome == .closeNotSent(.cancelled,.restored),"Expected cancelled chord and verified rollback")
                let counters = Probe.state.withLock { $0 }
                try check(counters.injectedReads.count == 2 && counters.sent == 0 && counters.denied == 0,"Injection did not prevent the full chord")
                let becameKey = receipts("receiver",tag:0).first {
                    $0["kind"] as? String == "becameKey" && $0["id"] as? UInt32 == targetID && ($0["time"] as? Double ?? 0) >= started
                }
                guard let becameKey, let whenTargetActivated = becameKey["time"] as? Double else { throw TrialFailure.failed("Target never temporarily became key") }
                try wait("Source never regained exact keyboard surface after failure") {
                    front() == sourcePID && snapshot(sourceRole)["key"] as? UInt32 == sourceID &&
                    receipts(sourceRole,tag:0).contains {
                        $0["kind"] as? String == "becameKey" && $0["id"] as? UInt32 == sourceID && ($0["time"] as? Double ?? 0) > whenTargetActivated
                    }
                }
                try check(try window("receiver",targetKey)["visible"] as? Bool == true,"Target closed after unsent command")
                try check(["receiver","host","third"].allSatisfy { receipts($0,tag:tag).isEmpty },"Unsent shortcut reached application")
                summary["modifierReadTimes"] = counters.injectedReads
                summary["temporarilyActivated"] = becameKey
                summary["sent"] = counters.sent
                summary["sourceAfter"] = snapshot(sourceRole)
                summary["passed"] = true
                return
            }
            if name == "rapid-cross" {
                try check(outcome == .pending,"First close unexpectedly blocked the sending queue")
                try wait("Temporary target never owned keyboard with W queued") {
                    front() == rpid && receipts("receiver",tag:tag).contains { $0["kind"] as? String == "queued" }
                }
                let first = Probe.state.withLock { $0 }
                let c2 = try id("third","two")
                let second = try tryFollowup("third","two",tag+1,keyCode:13)
                try check(second.0 == .close(.restored) && second.1 == 4,"Second close did not restore its origin")
                if wholeWindowPolicy {
                    try wait("Close in a different target group did not restore its own origin") {
                        front() == rpid && snapshot("receiver")["key"] as? UInt32 == targetID
                    }
                }
                try wait("Second close didn't close its own target") {
                    receipts("third",tag:tag+1).contains { $0["kind"] as? String == "closed" && $0["id"] as? UInt32 == c2 }
                }
                try wait("First completion missing") { callbacks.withLock { !$0.isEmpty } }
                let results = callbacks.withLock { $0 }
                let superseded: GestureOutcome = wholeWindowPolicy ? .close(.userChanged) : .close(.unconfirmed)
                try check(results == [superseded],"Wrong number/class of first completions")
                outcome = results[0]
                summary["secondOutcome"] = second.0.receiptName
                summary["firstCallbackCount"] = results.count
                summary["secondEvents"] = receipts("third",tag:tag+1)
                Probe.state.withLock { $0 = first }
            }
            summary["outcome"] = outcome.receiptName
            if behavior == "tab" { summary["tabAXAfter"] = tabDiagnostics(rpid) }
            summary["atCompletion"] = snapshot("receiver")
            summary["completionTime"] = ProcessInfo.processInfo.systemUptime
            if name == "fenced-late" {
                try check(outcome == .close(.unconfirmed),"Delayed result not classified as unconfirmed")
                let selected = try id("receiver","two")
                try check(snapshot("receiver")["key"] as? UInt32 == selected,"Timeout selected sibling")
                try check(!receipts("receiver",tag:tag).contains { $0["kind"] as? String == "handled" },"Overlap condition not established")
                let firstCounts = Probe.state.withLock { $0 }
                let rejected = try tryFollowup("receiver","one",tag+1)
                try check(rejected.0.receiptName == "closeDeferred" && rejected.1 == 0,"Unresolved sibling accepted new focus/shortcut")
                let windowBeforeIndependent = snapshot("receiver")["key"] as? UInt32
                try check(windowBeforeIndependent == targetID,"Unresolved sibling became key before old W handled")
                let independent = try tryFollowup("third","one",tag+2)
                try check(independent.0 == .sent && independent.1 == 4,"Independent PID was blocked")
                try wait("Independent PID did not receive T") { receipts("third",tag:tag+2).contains { $0["kind"] as? String == "down" } }
                summary["siblingOutcome"] = rejected.0.receiptName
                summary["independentOutcome"] = independent.0.receiptName
                summary["independentReceivedBeforeOldAction"] = !receipts("receiver",tag:tag).contains { $0["kind"] as? String == "handled" }
                try check(summary["independentReceivedBeforeOldAction"] as? Bool == true,"Actual handling did not overlap independent delivery")
                Probe.state.withLock { $0 = firstCounts }
            }
            if name == "fenced-user-selected" {
                try check(outcome == .close(.unconfirmed) && snapshot("receiver")["key"] as? UInt32 == targetID,"Sibling was preselected before the external change")
                let first = Probe.state.withLock { $0 }
                try activate("receiver","one")
                let selected = try tryFollowup("receiver","one",tag+1)
                try check(selected.0 == .sent && selected.1 == 4,"An already-key sibling was refused")
                try wait("Externally selected sibling did not receive T") {
                    receipts("receiver",tag:tag+1).contains { $0["kind"] as? String == "down" && $0["id"] as? UInt32 == sourceID }
                }
                try check(!receipts("receiver",tag:tag).contains { $0["kind"] as? String == "handled" },"Old command had already completed")
                summary["siblingOutcome"] = selected.0.receiptName
                summary["siblingEvents"] = receipts("receiver",tag:tag+1)
                Probe.state.withLock { $0 = first }
            }
            if name == "retained-order-out" {
                try check(outcome == .close(.restored),"Withdrawn target did not report focus restoration")
                try wait("Host did not observe the return to A2", seconds:0.45) {
                    front() == sourcePID && snapshot(sourceRole)["key"] as? UInt32 == sourceID
                }
                let target = try window("receiver","two")
                try check(target["visible"] as? Bool == false && target["retained"] as? Bool == true,"Independent withdrawal did not retain B2")
                let first = Probe.state.withLock { $0 }
                let refused = try tryFollowup("receiver","one",tag+1)
                try check(refused.0.receiptName == "closeDeferred" && refused.1 == 0,"Order-out released a pending close before the app handled it")
                try check(!receipts("receiver",tag:tag).contains { ["handled","unhandled"].contains($0["kind"] as? String ?? "") },"Overlap with old command was not established")
                try check(receipts("receiver",tag:tag+1).isEmpty && front() == sourcePID,"Sibling focus or input was redirected")
                summary["siblingOutcome"] = refused.0.receiptName
                summary["deferredBeforeOldHandler"] = true
                Probe.state.withLock { $0 = first }
            }
            #else
            throw TrialFailure.failed("Prototype binary supports only the unprotected experiment")
            #endif
        }
        try wait("No window handled the tagged close") { receipts("receiver",tag:tag).contains { $0["kind"] as? String == "handled" } }
        let expectedHandler = name == "retained-order-out" ? try id("receiver","one") :
            (prototype || name == "fenced-user-selected" ? sourceID : targetID)
        let events = receipts("receiver",tag:tag)
        let handlers = events.filter { $0["kind"] as? String == "handled" }
        summary["handler"] = handlers
        try check(handlers.count == 1 && handlers.first?["id"] as? UInt32 == expectedHandler,"Wrong or repeated handler")
        if behavior == "close" || behavior == "profile" || behavior == "retainedClose" || (withdrawing && !delayedSheet) {
            let expectedClosed = prototype ? sourceKey : targetKey
            try wait("Expected window still visible") { (try? window("receiver",expectedClosed)["visible"] as? Bool) == false }
        } else if behavior == "tab" {
            try wait("Expected original tab to close") { snapshot("receiver")["tabs"] as? Int == 1 && snapshot("receiver")["activeTab"] as? Int == 1 }
        } else if behavior == "sheet" || delayedSheet {
            try wait("Expected sheet not attached") { snapshot("receiver")["sheet"] as? Bool == true }
        } else if name == "retained-order-out" {
            try check(try window("receiver","one")["visible"] as? Bool == true,"Late ignored W unexpectedly closed B1")
        } else { try check(try window("receiver",targetKey)["visible"] as? Bool == true,"Ignored window closed") }
        if prototype {
            try check(try window("receiver","two")["visible"] as? Bool == true,"Control did not preserve targeted window")
        }
        let staysOnTarget = name == "same-ignore" || (wholeWindowPolicy && (behavior == "tab" || name == "cross-ignore"))
        let lateClose = wholeWindowPolicy && (name == "same-late" || name == "cross-late")
        let newGroup = wholeWindowPolicy && name == "rapid-cross"
        if !(prototype || name == "already" || name == "same-late" || lateClose || newGroup || name == "fenced-late" || name == "origin-gone" || name.contains("sheet")) {
            let takeover = name == "user-switch" || delayedTakeover
            let finalRole = takeover ? "third" : (staysOnTarget ? "receiver" : sourceRole)
            let finalID = takeover ? try id("third","one") : (staysOnTarget ? targetID : sourceID)
            let finalPID = try pid(finalRole)
            try wait("Final focus is not original/explicit takeover") { front() == finalPID && snapshot(finalRole)["key"] as? UInt32 == finalID }
        }
        #if PRODUCTION
        if withdrawing {
            try check(try window("receiver","one")["visible"] as? Bool == true,"Surviving B1 also closed")
        }
        if behavior == "retainedClose" {
            let target = try window("receiver",targetKey)
            try check(target["retained"] as? Bool == true && target["id"] as? UInt32 == targetID,"Closed NSWindow was released or reassigned")
            let sibling = try id("receiver","one")
            if name == "retained-close" {
                try check(receipts("receiver",tag:0).contains { $0["kind"] as? String == "becameKey" && $0["id"] as? UInt32 == sibling && ($0["time"] as? Double ?? 0) >= started },"Surviving B1 never became key")
            } else { try check(try window("receiver","one")["visible"] as? Bool == false,"Last-window test retained another visible window") }
        }
        if staysOnTarget && wholeWindowPolicy {
            try verifyRestoredWindow("receiver",id:targetID,tag:tag+1)
        } else if behavior == "retainedClose" || ["cross-withdrawing","cross-window","same-window","cross-tab","same-tab"].contains(name) {
            try verifyRestoredWindow(sourceRole,id:sourceID,tag:tag+1)
        }
        if lateClose {
            let atCompletion = summary["atCompletion"] as? Row
            let oldWindows = atCompletion?["windows"] as? [String:Row]
            try check(oldWindows?[targetKey]?["visible"] as? Bool == true &&
                      atCompletion?["front"] as? pid_t == rpid && atCompletion?["key"] as? UInt32 == targetID,
                      "Window should still have been visible and key when its observation ended")
            try check(!receipts(sourceRole,tag:0).contains {
                $0["kind"] as? String == "becameKey" && $0["id"] as? UInt32 == sourceID &&
                ($0["time"] as? Double ?? 0) > started &&
                ($0["time"] as? Double ?? 0) < (summary["completionTime"] as? Double ?? 0)
            }, "Old gesture raised the source before the delayed close")
        }
        #endif
        let sent = Probe.state.withLock { ($0.sent,$0.denied) }
        try check(sent.0 == 4 && sent.1 == 0,"Incomplete or unexpected chord")
        try check(receipts("host",tag:tag).isEmpty && receipts("third",tag:tag).isEmpty,"Chord reached a different process")
        if !prototype {
            let expected: String
            if wholeWindowPolicy && (staysOnTarget || lateClose) {
                expected = "close.targetStillVisible"
            } else if newGroup {
                expected = "close.userChanged"
            } else {
                switch name {
                case "already": expected = "close.alreadyFocused"
                case "cross-sheet", "cross-withdrawing-sheet": expected = "close.prompt"
                case "same-ignore","same-late","fenced-late","fenced-user-selected","rapid-cross": expected = "close.unconfirmed"
                case "user-switch", "cross-withdrawing-takeover": expected = "close.userChanged"
                case "origin-gone": expected = "close.originalUnavailable"
                default: expected = "close.restored"
                }
            }
            try check(summary["outcome"] as? String == expected,"Expected "+expected)
        }
        Thread.sleep(forTimeInterval:name == "fenced-late" || name == "user-switch" || delayedSheet || delayedTakeover ? 0.65 : 0.12)
        if delayedSheet || delayedTakeover {
            guard let retry = summary["withdrawalObservedAt"] as? Double else { throw TrialFailure.failed("Missing independently observed withdrawal") }
            try check(!receipts(sourceRole,tag:0).contains {
                $0["kind"] as? String == "becameKey" && $0["id"] as? UInt32 == sourceID && ($0["time"] as? Double ?? 0) >= retry
            },"Old gesture reselected Host A2 after the intervention")
            if delayedTakeover {
                #if PRODUCTION
                try verifyRestoredWindow("third",id:try id("third","one"),tag:tag+1)
                #endif
            }
        }
        if name == "cross-sheet" || delayedSheet {
            try check(front() == rpid && snapshot("receiver")["sheet"] as? Bool == true,"Save sheet lost foreground")
            try check(snapshot("receiver")["sheetParent"] as? UInt32 == targetID,"Save sheet belonged to the wrong window")
            if delayedSheet {
                let receiver = snapshot("receiver")
                guard let key = receiver["key"] as? UInt32, let sheet = receiver["sheetNumber"] as? UInt32,
                      sheet > 0, key == sheet || key == targetID else { throw TrialFailure.failed("Save sheet lost key focus") }
            }
            summary["promptBeforeDismiss"] = snapshot("receiver")
            #if PRODUCTION
            try command("receiver","dismissSheet")
            try wait("Sheet not dismissed") { snapshot("receiver")["sheet"] as? Bool == false }
            let other = try tryFollowup("receiver","one",tag+1)
            try check(other.0 == .sent && other.1 == 4,"Resolved sheet retained sibling fence")
            let siblingID = try id("receiver","one")
            try wait("Post-prompt sibling didn't receive T") { receipts("receiver",tag:tag+1).contains { $0["kind"] as? String == "down" && $0["id"] as? UInt32 == siblingID } }
            summary["postPromptSibling"] = other.0.receiptName
            #endif
        }
        if name == "origin-gone" { try check(front() == rpid && (try window("host","two")["visible"] as? Bool) == false,"Unavailable source raised") }
        if name == "fenced-late" { try check(try front() == pid("third"),"Late result stole focus from independent process") }
        let finalEvents = receipts("receiver",tag:tag)
        let edges = finalEvents.filter { $0["sourcePID"] != nil }
        let types = edges.compactMap { $0["kind"] as? String }
        let command = Int(NSEvent.ModifierFlags.command.rawValue)
        try check(types == ["modifier","down","up","modifier"],"Wrong received edge sequence")
        try check(try ambientModifierFlags() == ambient,"Ambient system flags changed during trial")
        // Modifier transitions preserve existing session flags; W itself carries exactly Command.
        let base = prototype ? 0 : ambient
        try check(edges.compactMap { $0["flags"] as? Int } == [base | command,command,command,base],"Wrong chord modifier flags")
        try check(edges.allSatisfy { $0["sourcePID"] as? pid_t == getpid() },"Unexpected chord sender")
        summary["receiver"] = snapshot("receiver"); summary["sourceAfter"] = snapshot(sourceRole)
        summary["frontAfter"] = front(); summary["sent"] = sent.0; summary["events"] = finalEvents
        summary["passed"] = true
    }
}

@main enum Driver {
    @MainActor static func main() {
        guard CommandLine.arguments.count == 3 else { exit(2) }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        _ = NSWorkspace.shared.frontmostApplication
        DispatchQueue.global(qos:.userInitiated).async {
            let name = CommandLine.arguments[2], trial = Trial(name)
            do {
                if name == "prepare" { guard Trial.preflight() else { throw TrialFailure.failed("Missing Accessibility / event-post grants") }; try trial.prepare() }
                else if name == "cleanup" {
                    let original = trial.read("original.json")
                    let pids = ["receiver","host","third"].compactMap { trial.snapshot($0)["pid"] as? pid_t }
                    let alive: (pid_t) -> Bool = { Darwin.kill($0,0) == 0 || errno != ESRCH }
                    try trial.wait("Controlled apps still alive",seconds:4) { pids.allSatisfy { !alive($0) } }
                    let remaining = pids.filter(alive)
                    try trial.wait("Original foreground was not restored",seconds:1) { original["pid"] as? pid_t == trial.front() }
                    try trial.write("cleanup.json", ["original":original,"frontAfter":trial.front(),"remainingPIDs":remaining])
                    try trial.check(remaining.isEmpty,"Helper still running")
                } else {
                    try trial.run()
                    try trial.write(name+"-result.json",trial.summary)
                }
                exit(0)
            } catch {
                trial.summary["error"] = String(describing:error); trial.summary["passed"] = false
                trial.summary["currentFront"] = trial.front()
                if name != "cleanup" && name != "prepare" { trial.summary["foregroundEvidence"] = trial.foregroundEvidence() }
                for role in ["receiver","host","third"] { trial.summary[role+"AtFailure"] = trial.snapshot(role) }
                try? trial.write(name+"-error.json",trial.summary)
                FileHandle.standardError.write(Data("\(name): \(error)\n".utf8)); exit(1)
            }
        }
        app.run()
    }
}
