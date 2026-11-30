#if PRODUCTION
import AppKit
import ApplicationServices
import GestureCore

extension Trial {
    /// A single sender and receiver process survive the complete set of gestures in each case.
    /// Only the NSWindow that AppKit actually chose can record a windowHandler receipt.
    func runPersistent() throws {
        let delayed = name == "session-delayed-window"
        let ignoreFirst = name == "session-ignore"
        let released = name == "session-release"
        let replacing = name == "session-replace" || released
        let behavior = delayed ? "windowHandlerDelay" : (ignoreFirst ? "windowHandlerIgnore" :
                                                        (released ? "windowHandlerRelease" : "windowHandlerRetained"))
        for role in ["host","receiver","third"] {
            try command(role,"reset",["behavior":role == "receiver" ? behavior : "close",
                                      "delay":role == "receiver" && delayed ? 1800 : 30,
                                      "threeWindows":role == "receiver" && delayed])
        }
        let owner = try pid("receiver"), host = try pid("host")
        let source = try id("host","two"), sibling = try id("receiver","one")
        let target = try id("receiver","two")
        let base = Int64(0x4247523900000000) | Int64(UInt32(truncatingIfNeeded: serial))
        let ambient = try ambientModifierFlags()
        summary = ["scenario":name,"senderPID":getpid(),"receiverPID":owner,"hostPID":host,
                   "origin":delayed ? sibling : source,"sibling":sibling,"initialTarget":target,"ambientFlags":ambient]
        try activate("receiver","one")
        if !delayed { try activate("host","two") }
        var attempts: [Row] = []
        for round in 0..<(delayed || ignoreFirst ? 2 : 3) {
            let windowName = delayed && round == 1 ? "three" : "two"
            if round != 0 {
                if delayed {
                    try check(!receipts("receiver",tag:base+1).contains { $0["kind"] as? String == "handled" } &&
                              (try window("receiver","two")["visible"] as? Bool == true),
                              "First native window completed its delayed job before the second gesture")
                } else {
                    if ignoreFirst {
                        try command("receiver","handling",["behavior":"windowHandlerRetained"])
                    } else {
                        if released, let previous = attempts.last?["target"] as? UInt32 {
                            try wait("Previous target never retired from WindowServer") {
                                let inventory = self.receiverInventory(owner)
                                guard inventory["cgComplete"] as? Bool == true, let list = inventory["cgOwned"] as? [Row] else { return false }
                                return !list.contains { $0["id"] as? UInt32 == previous }
                            }
                        }
                        try command("receiver","reopenTarget",["replace":replacing])
                        try activate("receiver","two")
                        try activate("host","two")
                    }
                    try editHost(source, round:round, tag:base)
                }
            }
            let captured = try id("receiver",windowName)
            if round > 0 && replacing {
                try check(!attempts.contains { $0["target"] as? UInt32 == captured },"Replacement reused old window number")
            } else if !delayed { try check(captured == target,"Retained target changed window number") }
            if !delayed {
                try check(front() == host && snapshot("host")["key"] as? UInt32 == source,"Host A2 did not hold keyboard before gesture")
            }
            let tag = base + Int64(round+1)
            let before = receiverInventory(owner)
            let t = ProcessInfo.processInfo.systemUptime
            let sent = try tryFollowup("receiver",windowName,tag,keyCode:13)
            attempts.append(["round":round,"target":captured,"tag":tag,"outcome":sent.0.receiptName,
                             "edgesPosted":sent.1,"systemBefore":before,"start":t])
            summary["attempts"] = attempts
            try check(sent.0.sentShortcut && sent.1 == 4,"Gesture \(round+1) failed to deliver: \(sent.0.receiptName)")
            try wait("No NSWindow handled this key equivalent") {
                self.receipts("receiver",tag:tag).contains { $0["kind"] as? String == "windowHandler" }
            }
            let application = receipts("receiver",tag:tag)
            let native = application.filter { $0["kind"] as? String == "windowHandler" }
            try check(native.count == 1 && native[0]["id"] as? UInt32 == captured,"Wrong NSWindow handled W")
            let edges = application.filter { $0["sourcePID"] != nil }
            let cmd = Int(NSEvent.ModifierFlags.command.rawValue)
            try check(try ambientModifierFlags() == ambient &&
                      edges.compactMap { $0["kind"] as? String } == ["modifier","down","up","modifier"] &&
                      edges.compactMap { $0["flags"] as? Int } == [ambient|cmd,cmd,cmd,ambient] &&
                      edges.allSatisfy { $0["sourcePID"] as? pid_t == getpid() }, "Incomplete or unbalanced chord")
            if !delayed && !(ignoreFirst && round == 0) {
                try wait("Receiver did not close its own target") { (try? self.window("receiver",windowName)["visible"] as? Bool) == false }
            }
            if !delayed {
                try wait("Host A2 did not regain keyboard") { self.front() == host && self.snapshot("host")["key"] as? UInt32 == source }
            }
            try check(try id("receiver","one") == sibling && window("receiver","one")["visible"] as? Bool == true,
                      "Protected sibling was closed or replaced")
            attempts[round]["stateAfter"] = snapshot("receiver")
            summary["attempts"] = attempts
        }
        for i in attempts.indices {
            let tag = attempts[i]["tag"] as! Int64, expected = attempts[i]["target"] as! UInt32
            if !(ignoreFirst && i == 0) {
                try wait("No actual close by captured recipient",seconds:3) {
                    self.receipts("receiver",tag:tag).contains { $0["kind"] as? String == "closed" }
                }
            }
            let rows = receipts("receiver",tag:tag)
            let closed = rows.filter { $0["kind"] as? String == "closed" }
            try check(closed.compactMap { $0["id"] as? UInt32 } == (ignoreFirst && i == 0 ? [] : [expected]),
                      "Application outcome did not match the actual handler")
            attempts[i]["events"] = rows
        }
        if delayed {
            try wait("Both delayed window actions did not finish") {
                (try? self.window("receiver","two")["visible"] as? Bool) == false &&
                (try? self.window("receiver","three")["visible"] as? Bool) == false
            }
        }
        summary["attempts"] = attempts
        summary["stateAfter"] = snapshot("receiver")
        summary["passed"] = true
    }

    private func receiverInventory(_ pid: pid_t) -> Row {
        let app = AXUIElementCreateApplication(pid)
        func attribute(_ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(app,key as CFString,&value) == .success ? value : nil
        }
        let records = CGWindowListCopyWindowInfo(.optionAll,kCGNullWindowID) as? [NSDictionary]
        let complete = records.map { !$0.isEmpty && $0.allSatisfy { $0[kCGWindowNumber as String] is NSNumber && $0[kCGWindowOwnerPID as String] is NSNumber } } ?? false
        let listed: [Row] = (records ?? []).filter {
            $0[kCGWindowOwnerPID as String] as? pid_t == pid
        }.map { ["id":$0[kCGWindowNumber as String] ?? -1, "visible":$0[kCGWindowIsOnscreen as String] ?? false,
                 "layer":$0[kCGWindowLayer as String] ?? NSNull(), "bounds":$0[kCGWindowBounds as String] ?? NSNull()] }
        let lookup = WindowLookup(until:.now() + .milliseconds(100),canContinue:{true})
        let windows = (attribute(kAXWindowsAttribute) as? [AXUIElement])?.compactMap { lookup.identity(of:$0)?.id } ?? []
        var key: CGWindowID?
        if let object = attribute(kAXFocusedWindowAttribute), CFGetTypeID(object) == AXUIElementGetTypeID() {
            key = lookup.identity(of:object as! AXUIElement)?.id
        }
        return ["cgComplete":complete, "cgOwned":listed, "axWindows":windows, "appFocused":key as Any? ?? NSNull()]
    }

    private func editHost(_ origin: UInt32, round: Int, tag: Int64) throws {
        let host = try pid("host")
        let field = try window("host","two")
        guard front() == host, snapshot("host")["key"] as? UInt32 == origin,
              field["id"] as? UInt32 == origin, let before = field["text"] as? String else {
            throw TrialFailure.failed("Host editor missing")
        }
        let marker = Int64(0x4247454000000000) | ((tag + Int64(round)) & 0xffffffff)
        // Host posts a paired AppKit click to its own key window. The real NSTextField mouse
        // hit and first-responder transition must occur before sending a character to Host.
        try command("host","clickEditor",["tag":marker])
        try wait("Ordinary click did not reach Host A2's edit field") {
            let events = self.receipts("host",tag:marker)
            let valid = events.contains { $0["kind"] as? String == "editorClick" && $0["id"] as? UInt32 == origin }
            let cleared = events.contains { $0["kind"] as? String == "fieldUnfocused" && $0["id"] as? UInt32 == origin }
            return valid && cleared && (try? self.window("host","two")["fieldFocused"] as? Bool) == true
        }
        for down in [true,false] {
            guard let key = CGEvent(keyboardEventSource:nil,virtualKey:7,keyDown:down), front() == host && Probe.known(host) else {
                throw TrialFailure.failed("Host no longer owns keyboard")
            }
            key.flags = []
            var character: UniChar = 120
            key.keyboardSetUnicodeString(stringLength:1,unicodeString:&character)
            key.setIntegerValueField(.eventSourceUserData,value:marker)
            key.postToPid(host)
        }
        try wait("Ordinary X did not edit the original Host field") {
            guard let after = try? self.window("host","two")["text"] as? String else { return false }
            return after != before && after.contains("x") && self.front() == host
        }
        var edits = summary["edits"] as? [Row] ?? []
        edits.append(["tag":marker,"origin":origin,"before":before,"after":try window("host","two")["text"] ?? "",
                      "events":receipts("host",tag:marker)])
        summary["edits"] = edits
    }
}
#endif
