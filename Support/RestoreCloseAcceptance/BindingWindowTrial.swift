#if BINDING_ACCEPTANCE
import AppKit
import GestureCore

extension Probe {
    /// Exercise ordinary dispatch without allowing synthetic input into personal apps.
    /// The OS chooses the key window of the independently verified foreground fixture.
    static func postToFixtureForeground(_ event: CGEvent) {
        let expected = state.withLock { ($0.bindingForeground, $0.target?.tag) }
        guard let pid = expected.0, let tag = expected.1, known(pid),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              [.keyDown, .keyUp, .flagsChanged].contains(event.type) else {
            rejectGlobal(event)
            return
        }
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        event.postToPid(pid)
        state.withLock { $0.globalPosts += 1 }
    }
}

extension Trial {
    func runBinding() throws {
        _ = try ambientModifierFlags()
        let on = !name.hasSuffix("-off"), same = name.hasPrefix("binding-same-")
        let targetRole = same ? "host" : "receiver"
        for role in ["host", "receiver"] {
            try command(role, "reset", ["behavior":"windowHandlerBinding", "delay":0])
        }
        try activate("host", "one")
        let sourcePID = try pid("host"), sourceID = try id("host", "one")
        let targetPID = try pid(targetRole), targetID = try id(targetRole, "two")
        let target = try window(targetRole, "two")
        guard let x = target["x"] as? Double, let y = target["y"] as? Double else {
            throw TrialFailure.failed("Missing fixture point")
        }
        let point = CGPoint(x:x, y:y)
        try check(targetID != sourceID, "Fixture windows must differ")
        // NSWindow reports its fresh number before WindowServer necessarily exposes its hit.
        try wait("Newly created target window is not exposed at the fixed test point") {
            front() == sourcePID && DispatchQueue.main.sync { PendingWindowShortcut.interactiveWindow(at: point) == targetID }
        }
        let tag = Int64(0x42475239) << 32 | (Int64(serial) & 0xffffffff)
        Probe.state.withLock { s in
            s = .init(target: .init(pid:targetPID,id:targetID,point:point,tag:tag))
            if !on { s.bindingForeground = sourcePID }
        }
        let chord = name == "binding-shift-w" ? "shift+cmd+w" : (on ? "cmd+t" : "cmd+w")
        let action = try GestureAction(parsing: (on ? "focus+" : "") + chord)
        let ctx = ActionContext(excludedBundleIDs:[], frontmostPID:on ? sourcePID : nil,
                                requiresOriginalForeground:false, isCurrent:{
            guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
            return (pid == sourcePID || pid == targetPID) && Probe.known(pid)
        })
        let result = ShortcutSender.capture(action, context:ctx, until:.now() + .milliseconds(500))()
        summary = ["action":action.text, "source":sourceID, "pointerTarget":targetID, "outcome":result.receiptName]
        try check(result == .sent, "Ordinary action entered the close coordinator or was refused")
        let role = on ? targetRole : "host", actualID = on ? targetID : sourceID
        try wait("Missing native window handler or release") {
            let entries = receipts(role,tag:tag)
            return entries.contains { $0["kind"] as? String == "bindingHandler" } &&
                   entries.contains { $0["kind"] as? String == "up" }
        }
        let events = receipts(role,tag:tag)
        let handlers = events.filter { $0["kind"] as? String == "bindingHandler" }
        let keyCode = chord.hasSuffix("+t") ? 17 : 13
        let flags: NSEvent.ModifierFlags = chord.hasPrefix("shift+") ? [.command,.shift] : .command
        let actualFlags = NSEvent.ModifierFlags(rawValue: handlers.first?["flags"] as? UInt ?? 0)
        try check(handlers.count == 1 && handlers[0]["id"] as? UInt32 == actualID &&
                  handlers[0]["keyCode"] as? Int == keyCode && actualFlags.intersection([.command,.shift,.option,.control]) == flags,
                  "Wrong window or chord")
        for other in ["host","receiver","third"] where other != role {
            try check(receipts(other,tag:tag).isEmpty, "Another test app received input")
        }
        let count = flags.contains(.shift) ? 6 : 4
        let posted = Probe.state.withLock { ($0.denied,$0.globalPosts,$0.sent) }
        try check(posted == (0, on ? 0 : count, on ? count : 0), "Incomplete chord or wrong endpoint")
        try check(front() == (on ? targetPID : sourcePID) && snapshot(role)["key"] as? UInt32 == actualID,
                  "Unexpected focus change")
        summary["receipts"] = events
        summary["frontAfter"] = front()
        summary["passed"] = true
    }
}
#endif
