#if INPUT_INTERRUPTION_ACCEPTANCE
import AppKit
import ApplicationServices
import os

extension Trial {
    /// Trigger an ordinary input while the first W is still being observed. The Receiver
    /// owns both the window and the control; a counter tick alone cannot pass this test.
    func runDuringInput() throws {
        let click = name == "during-input-click"
        let late = name == "during-input-late-close"
        let switched = name == "during-input-round-trip"
        let behavior = late ? "windowHandlerDelay" : "windowHandlerIgnore"
        for role in ["host","receiver","third"] {
            try command(role,"reset",["behavior":role == "receiver" ? behavior : "close",
                                      "delay":role == "receiver" && late ? 900 : 35])
        }
        let host = try pid("host"), receiver = try pid("receiver")
        let origin = try id("host","two"), target = try id("receiver","two"), sibling = try id("receiver","one")
        let wTag = Int64(0x4247523900000000) | Int64(UInt32(truncatingIfNeeded:serial))
        let ordinaryTag = Int64(0x4247454000000000) | (wTag & 0xffffffff)
        try activate("receiver","two")
        try command("receiver","clickEditor",["tag":ordinaryTag-1])
        try wait("Receiver did not prepare its editable field") { (try? window("receiver","two")["fieldFocused"] as? Bool) == true }
        guard let oldText = try window("receiver","two")["text"] as? String else { throw TrialFailure.failed("Missing sample text") }
        try activate("host","two")
        try check(front() == host && snapshot("host")["key"] as? UInt32 == origin,"Initial keyboard origin missing")
        try command("host","clickEditor",["tag":ordinaryTag-2])
        try wait("Original Host editor is not ready") { (try? window("host","two")["fieldFocused"] as? Bool) == true }
        guard let originalText = try window("host","two")["text"] as? String else { throw TrialFailure.failed("Missing Host editor text") }

        let first = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
        let request = try tryFollowup("receiver","two",wTag,keyCode:13,completion: { result in first.withLock { $0.append(result) } })
        try check(request.0 == .pending && request.1 == 4,"First W did not enter observation")
        try wait("First W did not reach Receiver's window handler") {
            receipts("receiver",tag:wTag).contains { $0["kind"] as? String == "windowHandler" && $0["id"] as? UInt32 == target }
        }
        let firstEvents = receipts("receiver",tag:wTag)
        guard let posted = firstEvents.first(where: { $0["kind"] as? String == "down" })?["time"] as? Double,
              front() == receiver, snapshot("receiver")["key"] as? UInt32 == target,
              first.withLock({ $0.isEmpty }) else { throw TrialFailure.failed("Lost the input interval or the target") }
        let type: CGEventType = click ? .leftMouseDown : .keyDown
        let physicalBefore = CGEventSource.counterForEventType(.hidSystemState,eventType:type)
        let stampBefore = CloseWindowEnvironment.inputStamp()
        if click {
            try command("receiver","clickEditor",["tag":ordinaryTag])
        } else {
            for down in [true,false] {
                guard front() == receiver && snapshot("receiver")["key"] as? UInt32 == target,
                      let event = CGEvent(keyboardEventSource:nil,virtualKey:7,keyDown:down) else { throw TrialFailure.failed("Target changed before ordinary input") }
                event.flags = []
                var ch: UniChar = 120
                event.keyboardSetUnicodeString(stringLength:1,unicodeString:&ch)
                event.setIntegerValueField(.eventSourceUserData,value:ordinaryTag)
                event.postToPid(receiver)
            }
        }
        let receiptKind = click ? "editorClick" : "editorKey"
        try wait("Tagged ordinary input did not reach the actual target field") {
            guard receipts("receiver",tag:ordinaryTag).contains(where: {
                $0["kind"] as? String == receiptKind && $0["id"] as? UInt32 == target
            }), let row = try? window("receiver","two"), row["fieldFocused"] as? Bool == true else { return false }
            if click { return true }
            guard let edited = row["text"] as? String else { return false }
            return edited != oldText && edited.contains("x")
        }
        let physicalAfter = CGEventSource.counterForEventType(.hidSystemState,eventType:type)
        if physicalAfter == physicalBefore {
            Probe.inputOffsets.withLock { $0[type.rawValue, default:0] &+= 1 }
        }
        let stampAfter = CloseWindowEnvironment.inputStamp()
        let evidenceTime = ProcessInfo.processInfo.systemUptime
        let deltaMS = (evidenceTime-posted)*1000
        summary = ["scenario":name,"origin":origin,"target":target,"sibling":sibling,
                   "receipt":receipts("receiver",tag:ordinaryTag),"firstChord":firstEvents,"inputClassificationMS":deltaMS,
                   "counterMode":physicalAfter == physicalBefore ? "fixture increment after real target receipt" : "HID counter advanced",
                   "physicalBefore":physicalBefore,"physicalAfter":physicalAfter,"effectiveBefore":click ? stampBefore.leftDown : stampBefore.keyDown,
                   "effectiveAfter":click ? stampAfter.leftDown : stampAfter.keyDown]
        try check(deltaMS >= 0 && deltaMS < 200 && (click ? stampAfter.hasMouseChange(since:stampBefore) : stampAfter.hasKeyChange(since:stampBefore)),
                  "Ordinary input was not witnessed by the effective route counter in the first 200 ms")
        try wait("First gesture did not finish after input") { !first.withLock { $0.isEmpty } }
        let results = first.withLock { $0.map(\.receiptName) }
        summary["firstReceipts"] = results
        try check(results.count == 1 && ["close.userChanged","close.targetStillVisible"].contains(results[0]),"Unexpected interrupted gesture receipt")
        func hostWasRaised() -> Bool {
            receipts("host",tag:0).contains { $0["kind"] as? String == "becameKey" && ($0["time"] as? Double ?? 0) >= posted }
        }
        try check(!hostWasRaised() && front() == receiver,"Original window was raised despite ordinary input")
        if late {
            try wait("Delayed receiver action did not close its actual target") {
                receipts("receiver",tag:wTag).contains { $0["kind"] as? String == "closed" && $0["id"] as? UInt32 == target } &&
                snapshot("receiver")["key"] as? UInt32 == sibling
            }
            Thread.sleep(forTimeInterval:0.3)
            try check(front() == receiver && !hostWasRaised(),"Delayed close stole focus after input")
        } else {
            try check(try window("receiver","two")["visible"] as? Bool == true && snapshot("receiver")["key"] as? UInt32 == target,
                      "Input interrupted the wrong window")
            if switched {
                try activate("third","one")
                try activate("receiver","two")
            }
            try command("receiver","handling",["behavior":"windowHandlerRetained"])
        }
        let nextName = late ? "one" : "two", nextID = late ? sibling : target
        let next = try tryFollowup("receiver",nextName,wTag+1,keyCode:13)
        summary["nextOutcome"] = next.0.receiptName
        let expected = late || switched ? "close.alreadyFocused" : "close.restored"
        try check(next.1 == 4 && next.0.receiptName == expected,"Second W returned \(next.0.receiptName), expected \(expected)")
        try wait("Next W did not close the exact recipient") {
            receipts("receiver",tag:wTag+1).contains { $0["kind"] as? String == "closed" && $0["id"] as? UInt32 == nextID }
        }
        if !switched && !late {
            // Validate where an ordinary key actually goes. No activation, AX write, click
            // or PID-directed key is permitted after the second close.
            func originIsTyping() -> Bool {
                let original = PendingWindowShortcut.Window(id:origin,pid:host)
                let validation = CloseWindowEnvironment(target:original,until:.now() + .milliseconds(80),canContinue:{true})
                return Probe.known(host) && front() == host && validation.keyboardPermitsReturn(from:original) &&
                    snapshot("host")["key"] as? UInt32 == origin &&
                    (try? window("host","two")["fieldFocused"] as? Bool) == true
            }
            try wait("The exact origin did not regain keyboard focus",originIsTyping)
            let keyTag = ordinaryTag + 2
            guard let keyDown = CGEvent(keyboardEventSource:nil,virtualKey:7,keyDown:true),
                  let keyUp = CGEvent(keyboardEventSource:nil,virtualKey:7,keyDown:false) else {
                throw TrialFailure.failed("Could not create the normal key pair")
            }
            for key in [keyDown,keyUp] {
                key.flags = []
                var character: UniChar = 120
                key.keyboardSetUnicodeString(stringLength:1,unicodeString:&character)
                key.setIntegerValueField(.eventSourceUserData,value:keyTag)
            }
            try check(originIsTyping(),"Origin lost keyboard focus before the normal key")
            keyDown.post(tap:.cgSessionEventTap)
            keyUp.post(tap:.cgSessionEventTap)
            try wait("Untargeted character did not edit the original Host field") {
                guard let edited = try? window("host","two")["text"] as? String else { return false }
                return originIsTyping() && edited != originalText && edited.contains("x") && receipts("host",tag:keyTag).contains {
                    $0["kind"] as? String == "editorKey" && $0["id"] as? UInt32 == origin && $0["sourcePID"] as? pid_t == getpid()
                }
            }
            summary["untargetedOriginKey"] = receipts("host",tag:keyTag)
            summary["originalFieldEdited"] = true
        }
        summary["passed"] = true
    }
}
#endif
