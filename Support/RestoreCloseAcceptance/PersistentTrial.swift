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
                    if ignoreFirst && wholeWindowPolicy {
                        try editWindow("receiver", target, round:round, tag:base)
                    } else {
                        try editWindow("host", source, round:round, tag:base)
                    }
                }
            }
            let captured = try id("receiver",windowName)
            if round > 0 && replacing {
                try check(!attempts.contains { $0["target"] as? UInt32 == captured },"Replacement reused old window number")
            } else if !delayed { try check(captured == target,"Retained target changed window number") }
            if wholeWindowPolicy && ignoreFirst && round == 1 {
                try check(front() == owner && snapshot("receiver")["key"] as? UInt32 == captured,
                          "Ignored W did not leave its own window key for the next gesture")
            } else if !delayed {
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
            if wholeWindowPolicy && ignoreFirst && round == 0 {
                try check(sent.0.receiptName == "close.targetStillVisible" &&
                          front() == owner && snapshot("receiver")["key"] as? UInt32 == captured,
                          "Ignoring W returned focus or discarded the visible-target result")
                try check(try window("receiver",windowName)["visible"] as? Bool == true,
                          "Ignored W closed its target")
            } else if !delayed {
                try wait("Host A2 did not regain keyboard") { self.front() == host && self.snapshot("host")["key"] as? UInt32 == source }
                if wholeWindowPolicy && ignoreFirst {
                    try check(sent.0.receiptName == "close.restored","Second W lost the original return window")
                    try verifyRestoredWindow("host",id:source,tag:base+10)
                }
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

    /// AppKit NSWindow tabs have distinct window numbers. The application itself reports
    /// group membership independently of the AX and Quartz evidence read by the router.
    func runWindowContainer() throws {
        let grouped = name != "overlapping-windows"
        let ambiguous = name == "native-tab-ambiguous"
        let triple = name == "native-tab-three"
        for role in ["receiver","host","third"] {
            let behavior = grouped ? "windowHandlerNativeTabs" : "windowHandlerOverlap"
            try command(role,"reset",["behavior":role == "receiver" ? behavior : "close",
                                      "delay":45,"threeWindows":role == "receiver" && grouped,
                                      "ambiguousNativeTab":role == "receiver" && ambiguous,
                                      "thirdNativeTab":role == "receiver" && triple])
        }
        try activate("receiver","two")
        let first = try id("receiver","two"), sibling = try id("receiver","one")
        let host = try pid("host"), owner = try pid("receiver"), origin = try id("host","two")
        let tag = Int64(0x4247523900000000) | Int64(UInt32(truncatingIfNeeded: serial))
        let firstWindow = try window("receiver","two"), independentWindow = try window("receiver","one")
        let members = firstWindow["nativeTabMembers"] as? [UInt32] ?? []
        var survivorName = grouped ? "three" : "one"
        var remaining = try id("receiver",survivorName)
        if grouped {
            var expected = [first,remaining]
            if triple { expected.append(try id("receiver","four")) }
            try check(Set(members) == Set(expected) && members.count == expected.count && !members.contains(sibling),
                      "Setup did not create the distinct NSWindow members of one native group")
            if ambiguous {
                let other = try id("receiver","four")
                let rows = receiverInventory(owner)["cgOwned"] as? [Row] ?? []
                let duplicates = rows.filter { $0["id"] as? UInt32 == other || $0["id"] as? UInt32 == remaining }
                try check(!members.contains(other) && duplicates.count == 2 &&
                          duplicates.allSatisfy { $0["visible"] as? Bool == false } &&
                          (duplicates.first?["bounds"] as? NSDictionary) == (duplicates.last?["bounds"] as? NSDictionary),
                          "Missing independent hidden window overlapping the inactive native tab")
            }
        } else {
            try check(!members.contains(sibling) && first != sibling &&
                      firstWindow["frame"] as? String == independentWindow["frame"] as? String,
                      "Independent-window control did not overlap two distinct windows")
        }
        summary = ["scenario":name,"originalWindow":origin,"initialTarget":first,"survivor":remaining,
                   "receiverBefore":snapshot("receiver")]
        let tabWitness = NativeTabWitness(appPID:owner)
        if grouped {
            summary["tabAXBefore"] = tabDiagnostics(owner,windowTitle:"Restore test receiver two")
            summary["tabReferencesBefore"] = tabWitness.read(capturing:true)
            summary["inventoryBefore"] = receiverInventory(owner)
        }
        try activate("host","two")
        func send(_ windowName: String, _ number: UInt32, _ marker: Int64) throws -> String {
            let (result,edges) = try tryFollowup("receiver",windowName,marker,keyCode:13)
            try check(edges == 4 && result.sentShortcut,"Native sample did not receive one complete W")
            try wait("Captured window never handled its own W") {
                self.receipts("receiver",tag:marker).contains {
                    $0["kind"] as? String == "closed" && $0["id"] as? UInt32 == number
                }
            }
            let handlers = receipts("receiver",tag:marker).filter { $0["kind"] as? String == "windowHandler" }
            try check(handlers.count == 1 && handlers.first?["id"] as? UInt32 == number,"Incorrect native keyboard recipient")
            return result.receiptName
        }
        let firstResult = try send("two",first,tag)
        summary["firstResult"] = firstResult
        summary["afterFirst"] = snapshot("receiver")
        if grouped {
            let selection = snapshot("receiver")["key"] as? UInt32
            let fourth = triple ? try id("receiver","four") : nil
            let afterName = triple && selection == fourth ? "four" : "three"
            summary["tabAXAfter"] = tabDiagnostics(owner,windowTitle:"Restore test receiver "+afterName)
            summary["tabReferencesAfter"] = tabWitness.read(capturing:false)
            summary["inventoryAfter"] = receiverInventory(owner)
        }
        try check(try window("receiver","two")["visible"] as? Bool == false &&
                  window("receiver","one")["visible"] as? Bool == true,"First close changed the wrong independent window")
        if !grouped {
            try check(firstResult == "close.restored","The overlapping independent window was misidentified as a tab")
            try verifyRestoredWindow("host",id:origin,tag:tag+2)
        } else {
            let expected = ambiguous ? "close.unconfirmed" : "close.targetStillVisible"
            try check(firstResult == expected,"Native tab close produced \(firstResult), expected \(expected)")
            if triple {
                let later = Set(members).subtracting([first])
                try wait("Closing the first tab did not select a surviving group member") {
                    guard let actual = snapshot("receiver")["key"] as? UInt32 else { return false }
                    return front() == owner && later.contains(actual)
                }
                guard let middle = snapshot("receiver")["key"] as? UInt32,
                      let last = later.subtracting([middle]).first else { throw TrialFailure.failed("Missing surviving tab") }
                let middleName = middle == remaining ? "three" : "four"
                let group = try window("receiver",middleName)["nativeTabMembers"] as? [UInt32] ?? []
                try check(Set(group) == later,"Remaining pair is no longer the original group")
                summary["middleGroup"] = group
                let middleResult = try send(middleName,middle,tag+3)
                summary["middleResult"] = middleResult
                try check(middleResult == "close.targetStillVisible","Closing the second tab lost the return chain")
                survivorName = middleName == "three" ? "four" : "three"
                remaining = last
            }
            try wait("The surviving native tab did not keep the keyboard") {
                self.front() == owner && self.snapshot("receiver")["key"] as? UInt32 == remaining
            }
            try check(try window("receiver",survivorName)["visible"] as? Bool == true &&
                      !(window("receiver",survivorName)["nativeTabMembers"] as? [UInt32] ?? []).contains(first),
                      "Closed native tab remained a member of the active group")
            if name == "native-tab-presentation-change" {
                let oldFrame = try window("receiver",survivorName)["frame"] as? String
                try command("receiver","changePresentation",["window":survivorName,"tag":tag+10])
                let newFrame = try window("receiver",survivorName)["frame"] as? String
                try check(oldFrame != nil && newFrame != nil && oldFrame != newFrame &&
                          front() == owner && snapshot("receiver")["key"] as? UInt32 == remaining &&
                          receipts("receiver",tag:tag+10).contains { $0["kind"] as? String == "presentationChanged" && $0["id"] as? UInt32 == remaining },
                          "The proven surviving tab did not change frame and title while keeping focus")
                summary["survivorFrameBefore"] = oldFrame
                summary["survivorFrameAfter"] = newFrame
            }
            if name == "native-tab-manual-close" {
                let before = ProcessInfo.processInfo.systemUptime
                try command("receiver","manualClose",["window":survivorName,"tag":tag+10])
                try wait("Manual close did not leave the independent sibling key") {
                    front() == owner && snapshot("receiver")["key"] as? UInt32 == sibling &&
                    (try? window("receiver",survivorName)["visible"] as? Bool) == false
                }
                try check(receipts("receiver",tag:tag+10).contains {
                    $0["kind"] as? String == "manualClose" && $0["id"] as? UInt32 == remaining
                }, "Receiver did not perform its own manual close")
                Thread.sleep(forTimeInterval:0.75)
                try check(front() == owner && snapshot("receiver")["key"] as? UInt32 == sibling &&
                          !receipts("host",tag:0).contains {
                              $0["kind"] as? String == "becameKey" && ($0["time"] as? Double ?? 0) >= before
                          }, "Manual close caused a delayed return to Host")
                let next = try send("one",sibling,tag+1)
                summary["nextAfterManualClose"] = next
                try check(next == "close.alreadyFocused","New gesture on the sibling inherited the manually closed window's origin")
                summary["receiverAfter"] = snapshot("receiver")
                summary["passed"] = true
                return
            }
            let switched = name == "native-tab-round-trip" || name == "native-tab-sibling-round-trip"
            if switched {
                let anotherRole = name == "native-tab-sibling-round-trip" ? "receiver" : "third"
                try activate(anotherRole,"one")
                try activate("receiver",survivorName)
            }
            let second = try send(survivorName,remaining,tag+1)
            summary["secondResult"] = second
            if switched || ambiguous {
                try check(second == "close.alreadyFocused","Second gesture reused an unproven window association")
                Thread.sleep(forTimeInterval:0.75)
                try check(front() != host && !receipts("host",tag:0).contains {
                    $0["kind"] as? String == "becameKey" && $0["id"] as? UInt32 == origin &&
                    ($0["time"] as? Double ?? 0) >= (receipts("receiver",tag:tag).first?["time"] as? Double ?? .infinity)
                }, "Old gesture returned to Host after a round-trip selection")
            } else {
                try check(second == "close.restored","Closing the last native tab lost the original window")
                try verifyRestoredWindow("host",id:origin,tag:tag+2)
            }
        }
        summary["receiverAfter"] = snapshot("receiver")
        summary["passed"] = true
    }

    func receiverInventory(_ pid: pid_t) -> Row {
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
        let axWindows = attribute(kAXWindowsAttribute) as? [AXUIElement]
        let windows = axWindows?.compactMap { lookup.identity(of:$0)?.id } ?? []
        var key: CGWindowID?
        if let object = attribute(kAXFocusedWindowAttribute), CFGetTypeID(object) == AXUIElementGetTypeID() {
            key = lookup.identity(of:object as! AXUIElement)?.id
        }
        return ["cgComplete":complete, "cgOwned":listed, "axWindows":windows,
                "axWindowCount":axWindows?.count as Any? ?? NSNull(), "appFocused":key as Any? ?? NSNull()]
    }

    private func editWindow(_ role: String, _ origin: UInt32, round: Int, tag: Int64) throws {
        let owner = try pid(role)
        let field = try window(role,"two")
        guard front() == owner, snapshot(role)["key"] as? UInt32 == origin,
              field["id"] as? UInt32 == origin, let before = field["text"] as? String else {
            throw TrialFailure.failed("Expected key-window editor missing")
        }
        let marker = Int64(0x4247454000000000) | ((tag + Int64(round)) & 0xffffffff)
        // The sample posts an AppKit click to its own key window. Verify the NSTextField hit
        // and first-responder transition before sending a character to the same process.
        try command(role,"clickEditor",["tag":marker])
        try wait("Ordinary click did not reach the key window's edit field") {
            let events = self.receipts(role,tag:marker)
            let valid = events.contains { $0["kind"] as? String == "editorClick" && $0["id"] as? UInt32 == origin }
            let cleared = events.contains { $0["kind"] as? String == "fieldUnfocused" && $0["id"] as? UInt32 == origin }
            return valid && cleared && (try? self.window(role,"two")["fieldFocused"] as? Bool) == true
        }
        for down in [true,false] {
            guard let key = CGEvent(keyboardEventSource:nil,virtualKey:7,keyDown:down), front() == owner && Probe.known(owner) else {
                throw TrialFailure.failed("Expected process no longer owns keyboard")
            }
            key.flags = []
            var character: UniChar = 120
            key.keyboardSetUnicodeString(stringLength:1,unicodeString:&character)
            key.setIntegerValueField(.eventSourceUserData,value:marker)
            key.postToPid(owner)
        }
        try wait("Ordinary X did not edit the expected field") {
            guard let after = try? self.window(role,"two")["text"] as? String else { return false }
            return after != before && after.contains("x") && self.front() == owner
        }
        var edits = summary["edits"] as? [Row] ?? []
        edits.append(["tag":marker,"owner":role,"origin":origin,"before":before,"after":try window(role,"two")["text"] ?? "",
                      "events":receipts(role,tag:marker)])
        summary["edits"] = edits
    }
}

/// Records only this fixture's AX objects. Capturing the original references distinguishes a
/// surviving window object from a different window with the same size, position, or title.
private final class NativeTabWitness {
    typealias GetNumber = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    let app: AXUIElement
    var references: [String:AXUIElement] = [:]
    let number: GetNumber?

    init(appPID: pid_t) {
        precondition(Probe.known(appPID))
        app = AXUIElementCreateApplication(appPID)
        guard let image = dlopen(nil, RTLD_LAZY) else { number = nil; return }
        defer { dlclose(image) }
        number = dlsym(image,"_AXUIElementGetWindow").map { unsafeBitCast($0,to:GetNumber.self) }
    }

    func read(capturing: Bool) -> Trial.Row {
        func value(_ e: AXUIElement, _ k: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e,k as CFString,&v) == .success ? v : nil
        }
        func element(_ v: CFTypeRef?) -> AXUIElement? {
            guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
            return (v as! AXUIElement)
        }
        guard let key = element(value(app,kAXFocusedWindowAttribute)) else { return ["noAXKey":true] }
        if capturing {
            references["oldKey"] = key
            for (i,w) in (value(app,kAXWindowsAttribute) as? [AXUIElement] ?? []).enumerated() {
                references["window"+String(i)] = w
            }
            for group in value(key,kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                guard let tabs = value(group,kAXTabsAttribute) as? [AXUIElement] else { continue }
                for (i,tab) in tabs.enumerated() { references["tab"+String(i)] = tab }
            }
        }
        func identity(_ e: AXUIElement) -> Trial.Row {
            var id = CGWindowID(0)
            let status = number?(e,&id)
            var result: Trial.Row = ["number":id,"numberStatus":status?.rawValue ?? -1,
                                     "equalsKey":CFEqual(key,e),"references":references.filter { CFEqual($0.value,e) }.keys.sorted()]
            for a in [kAXRoleAttribute,kAXSubroleAttribute,kAXTitleAttribute,kAXIdentifierAttribute,kAXDocumentAttribute,kAXURLAttribute] {
                if let s = value(e,a) as? String { result[a] = s }
                else if let u = value(e,a) as? URL { result[a] = u.absoluteString }
            }
            return result
        }
        var all = references
        all["currentKey"] = key
        return all.mapValues { e in
            var result = identity(e)
            var supported: CFArray?
            if AXUIElementCopyAttributeNames(e,&supported) == .success { result["attributes"] = supported as? [String] ?? [] }
            for attr in [kAXWindowAttribute,kAXTopLevelUIElementAttribute,kAXTitleUIElementAttribute,kAXLinkedUIElementsAttribute,"AXTabs","AXContents"] {
                let item = value(e,attr)
                if let child = element(item) { result[attr] = identity(child) }
                else if let children = item as? [AXUIElement] { result[attr] = children.map(identity) }
            }
            return result
        }
    }
}
#endif
