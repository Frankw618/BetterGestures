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
    }
    static let state = OSAllocatedUnfairLock(initialState: Counters())
    static let directory = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    static var point: CGPoint? { state.withLock { $0.target?.point } }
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
        guard let pid = snapshot(role)["pid"] as? pid_t, Probe.known(pid) else { throw TrialFailure.failed("Unverified helper "+role) }
        return pid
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
    func tabDiagnostics(_ pid: pid_t) -> [Row] {
        guard Probe.known(pid), let expected = snapshot("receiver")["pid"] as? pid_t, pid == expected else { return [] }
        func get(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var object: CFTypeRef?
            return AXUIElementCopyAttributeValue(element,name as CFString,&object) == .success ? object : nil
        }
        var rows: [Row] = []
        func visit(_ element: AXUIElement, parent: Int, depth: Int) {
            guard rows.count < 48, depth < 5 else { return }
            var row: Row = ["parent":parent, "role":get(element,kAXRoleAttribute) as? String ?? ""]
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
        for w in (get(AXUIElementCreateApplication(pid),kAXWindowsAttribute) as? [AXUIElement] ?? []) { visit(w,parent:-1,depth:0) }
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
            if AXUIElementGetPid(unsafeBitCast(focused,to:AXUIElement.self),&pid) == .success { result["systemAX"] = pid }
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
    func tryFollowup(_ role: String, _ key: String, _ nextTag: Int64, keyCode: UInt16 = 17) throws -> (GestureOutcome, Int) {
        let w = try window(role,key)
        guard let id = w["id"] as? UInt32, let x = w["x"] as? Double, let y = w["y"] as? Double else { throw TrialFailure.failed("Followup window missing") }
        let pid = try pid(role)
        Probe.state.withLock { $0 = .init(target: .init(pid:pid,id:id,point:CGPoint(x:x,y:y),tag:nextTag)) }
        let ctx = ActionContext(excludedBundleIDs:[],frontmostPID:front(),requiresOriginalForeground:false,isCurrent:{true})
        let shortcut = KeyShortcut(modifiers:.command,keyCode:keyCode)
        let result = ShortcutSender.capture(.focusedShortcut(shortcut), context:ctx, until:.now() + .milliseconds(500))()
        return (result,Probe.state.withLock { $0.sent })
    }
    #endif
    static func preflight() -> Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() }
    func prepare() throws {
        let pid = front()
        guard let app = NSRunningApplication(processIdentifier:pid), !Probe.known(pid),
              let path = app.bundleURL?.path else { throw TrialFailure.failed("Missing original frontmost app") }
        try write("original.json", ["pid":app.processIdentifier, "path":path])
    }
    func run() throws {
        guard Self.preflight() else { throw TrialFailure.failed("No AX/event-post grants; no prompt shown") }
        let prototype = name == "unprotected"
        let same = prototype || name.hasPrefix("same-") || name == "already" || name == "fenced-late"
        let sourceRole = same ? "receiver" : "host", sourceKey = same ? "one" : "two"
        let behavior = name == "cross-profile" ? "profile" : name.contains("tab") ? "tab" : name.contains("sheet") ? "sheet" : name.contains("ignore") ? "ignore" : "close"
        let delay = name == "fenced-late" ? 1500 : name == "rapid-cross" ? 385 : name.contains("late") ? 1000 : (prototype || same || name == "user-switch" || name == "origin-gone" ? 230 : 55)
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
        let targetKey = name == "already" ? "one" : "two"
        let targetID = try id("receiver",targetKey), sourceID = try id(sourceRole,sourceKey)
        let rpid = try pid("receiver"), sourcePID = try pid(sourceRole)
        guard let x = try window("receiver",targetKey)["x"] as? Double, let y = try window("receiver",targetKey)["y"] as? Double else { throw TrialFailure.failed("Missing point") }
        let tag = Int64(0x4247523900000000) | Int64(UInt32(truncatingIfNeeded: serial))
        Probe.state.withLock { $0 = .init(target: .init(pid:rpid,id:targetID,point:CGPoint(x:x,y:y),tag:tag)) }
        summary = ["scenario":name, "source":sourceID, "target":targetID, "tag":tag, "before":snapshot(sourceRole),
                   "hidKeysBefore":CGEventSource.counterForEventType(.hidSystemState,eventType:.keyDown),
                   "hidLeftBefore":CGEventSource.counterForEventType(.hidSystemState,eventType:.leftMouseDown)]
        if behavior == "tab" { summary["tabAXBefore"] = tabDiagnostics(rpid) }
        if prototype {
            try activate("receiver","two")
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource:nil, virtualKey:13, keyDown:down) else { throw TrialFailure.failed("Key event creation failed") }
                event.flags = .maskCommand; Probe.post(event, recipient:rpid)
            }
            try wait("Unprotected target never saw the delayed key") { receipts("receiver", tag:tag).contains { $0["kind"] as? String == "queued" && $0["id"] as? UInt32 == targetID } }
            try activate("receiver","one")
        } else {
            #if PRODUCTION
            let shortcut = KeyShortcut(modifiers:.command, keyCode:13)
            let callbacks = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
            let completion: @Sendable (GestureOutcome) -> Void = { outcome in callbacks.withLock { $0.append(outcome) } }
            let context = ActionContext(excludedBundleIDs:[], frontmostPID:sourcePID, requiresOriginalForeground:false,
                                        closeCompletion:name == "rapid-cross" ? completion : nil, isCurrent:{true})
            let prepared = ShortcutSender.capture(.focusedShortcut(shortcut), context:context, until:.now() + .milliseconds(500))
            if name == "user-switch" || name == "origin-gone" {
                let directory = Probe.directory
                let switchScene = name == "user-switch"
                DispatchQueue.global().async {
                    let takeover = Trial("takeover")
                    do {
                        try takeover.wait("No W before takeover") { takeover.receipts("receiver",tag:tag).contains { $0["kind"] as? String == "queued" } }
                        if switchScene { try takeover.activate("third","one") }
                        else { try takeover.command("host","retire",["window":"two"]) }
                    } catch {
                        try? String(describing:error).write(to: directory.appendingPathComponent("takeover-error.txt"),atomically:true,encoding:.utf8)
                    }
                }
            }
            var outcome = prepared()
            if name == "rapid-cross" {
                try check(outcome == .pending,"First close unexpectedly blocked the sending queue")
                try wait("Temporary target never owned keyboard with W queued") {
                    front() == rpid && receipts("receiver",tag:tag).contains { $0["kind"] as? String == "queued" }
                }
                let first = Probe.state.withLock { $0 }
                let c2 = try id("third","two")
                let second = try tryFollowup("third","two",tag+1,keyCode:13)
                try check(second.0 == .close(.restored) && second.1 == 4,"Second close did not return to the inherited origin")
                try wait("Second close didn't close its own target") {
                    receipts("third",tag:tag+1).contains { $0["kind"] as? String == "closed" && $0["id"] as? UInt32 == c2 }
                }
                try wait("First completion missing") { callbacks.withLock { !$0.isEmpty } }
                let results = callbacks.withLock { $0 }
                try check(results == [.close(.unconfirmed)],"Wrong number/class of first completions")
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
                try check(rejected.0 == .closeDeferred && rejected.1 == 0,"Unresolved sibling accepted new focus/shortcut")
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
            #else
            throw TrialFailure.failed("Prototype binary supports only the unprotected experiment")
            #endif
        }
        try wait("No window handled the tagged close") { receipts("receiver",tag:tag).contains { $0["kind"] as? String == "handled" } }
        let expectedHandler = prototype ? sourceID : targetID
        let events = receipts("receiver",tag:tag)
        let handlers = events.filter { $0["kind"] as? String == "handled" }
        summary["handler"] = handlers
        try check(handlers.count == 1 && handlers.first?["id"] as? UInt32 == expectedHandler,"Wrong or repeated handler")
        if behavior == "close" || behavior == "profile" {
            let expectedClosed = prototype ? sourceKey : targetKey
            try wait("Expected window still visible") { (try? window("receiver",expectedClosed)["visible"] as? Bool) == false }
        } else if behavior == "tab" {
            try wait("Expected original tab to close") { snapshot("receiver")["tabs"] as? Int == 1 && snapshot("receiver")["activeTab"] as? Int == 1 }
        } else if behavior == "sheet" {
            try wait("Expected sheet not attached") { snapshot("receiver")["sheet"] as? Bool == true }
        } else { try check(try window("receiver",targetKey)["visible"] as? Bool == true,"Ignored window closed") }
        if prototype {
            try check(try window("receiver","two")["visible"] as? Bool == true,"Control did not preserve targeted window")
        }
        if !(prototype || name == "already" || name == "same-late" || name == "fenced-late" || name == "origin-gone" || name.contains("sheet")) {
            let finalRole = name == "user-switch" ? "third" : (name == "same-ignore" ? "receiver" : sourceRole)
            let finalID = name == "user-switch" ? try id("third","one") : (name == "same-ignore" ? targetID : sourceID)
            let finalPID = try pid(finalRole)
            try wait("Final focus is not original/explicit takeover") { front() == finalPID && snapshot(finalRole)["key"] as? UInt32 == finalID }
        }
        let sent = Probe.state.withLock { ($0.sent,$0.denied) }
        try check(sent.0 == (prototype ? 2 : 4) && sent.1 == 0,"Incomplete or unexpected chord")
        try check(receipts("host",tag:tag).isEmpty && receipts("third",tag:tag).isEmpty,"Chord reached a different process")
        if !prototype {
            let expected: String
            switch name {
            case "already": expected = "close.alreadyFocused"
            case "cross-sheet": expected = "close.prompt"
            case "same-ignore","same-late","fenced-late","rapid-cross": expected = "close.unconfirmed"
            case "user-switch": expected = "close.userChanged"
            case "origin-gone": expected = "close.originalUnavailable"
            default: expected = "close.restored"
            }
            try check(summary["outcome"] as? String == expected,"Expected "+expected)
        }
        Thread.sleep(forTimeInterval:name == "fenced-late" || name == "user-switch" ? 0.65 : 0.12)
        if name == "cross-sheet" {
            try check(front() == rpid && snapshot("receiver")["sheet"] as? Bool == true,"Save sheet lost foreground")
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
        try check(types == (prototype ? ["down","up"] : ["modifier","down","up","modifier"]),"Wrong received edge sequence")
        try check(edges.compactMap { $0["flags"] as? Int } == (prototype ? [command,command] : [command,command,command,0]),"Wrong chord modifier flags")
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
