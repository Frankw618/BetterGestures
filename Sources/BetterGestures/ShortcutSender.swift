import AppKit
import ApplicationServices
import CoreGraphics
import GestureCore
import IOKit.hidsystem
import os

enum ShortcutSender {
    /// Completes after posting the input events, or with false if dispatch was skipped.
    static func send(_ action: GestureAction, excludedBundleIDs: Set<String>,
                     completion: @escaping @Sendable (Bool) -> Void) {
        switch action {
        case .shortcut(let shortcut):
            queue.async { completion(Accessibility.isTrusted && post(shortcut)) }
        case .focusedShortcut(let shortcut):
            sendToWindowUnderPointer(shortcut, excludedBundleIDs: excludedBundleIDs, completion: completion)
        case .commandClick:
            commandClick(excluding: excludedBundleIDs, completion: completion)
        }
    }

    private static let queue = DispatchQueue(label: "dev.ozberk.BetterGestures.shortcuts", qos: .userInteractive)

    private static func sendToWindowUnderPointer(_ shortcut: KeyShortcut, excludedBundleIDs: Set<String>,
                                                 completion: @escaping @Sendable (Bool) -> Void) {
        let deadline = DispatchTime.now() + .milliseconds(500)
        guard let point = CGEvent(source: nil)?.location else { completion(false); return }
        guard let windows = PendingWindowShortcut.windows(at: point), !windows.isEmpty else { completion(false); return }

        // Pin AppKit's exact hit as soon as the main thread is available, independently of
        // earlier AX work. Never wait for the main thread while holding the touch callback lock.
        let originalHit = PendingWindowShortcut.captureHit(at: point, until: deadline)
        queue.async {
            guard DispatchTime.now() < deadline, Accessibility.isTrusted, let id = originalHit()
            else { completion(false); return }
            let hitWindow = { PendingWindowShortcut.captureHit(at: point, until: deadline)() }
            let pending = PendingWindowShortcut(windows: windows, deadline: deadline, intendedWindow: id)
            let sent = pending.perform(
                currentWindows: PendingWindowShortcut.windows(at: point) ?? [],
                hitWindow: hitWindow,
                focus: { target -> PointerWindow? in
                    guard let window = PointerWindow(at: point, target: target, excluding: excludedBundleIDs, until: deadline),
                          hitWindow() == target.id, window.focus() else { return nil }
                    return window
                },
                isFocused: { $0.isFocused },
                post: { window in
                    // Focus can move within the same PID during the last main-thread hit test.
                    window.hasFocus && DispatchTime.now() < deadline && post(shortcut, to: window.pid)
                }
            )
            if sent { alignmentFeedback() }
            completion(sent)
        }
    }

    // Shared with the physical click filter so our generated press/release pass through together.
    static let commandClickEventTag: Int64 = 0x4247_434C_4943_4B

    private static func commandClick(excluding excluded: Set<String>, completion: @escaping @Sendable (Bool) -> Void) {
        let deadline = DispatchTime.now() + .milliseconds(500)
        guard let point = CGEvent(source: nil)?.location, let stack = PendingWindowShortcut.windows(at: point)
        else { completion(false); return }
        let original = PointerClickTarget.capture(at: point, until: deadline)
        queue.async {
            guard Accessibility.isTrusted, let target = original(),
                  target.foregroundBundleID.map(excluded.contains) != true
            else { completion(false); return }
            let listed = stack.first { $0.id == target.window }
            if !excluded.isEmpty, let listed, let owner = NSRunningApplication(processIdentifier: listed.pid),
               let bundle = owner.bundleIdentifier, excluded.contains(bundle) { completion(false); return }

            var stackVerified = false
            let canClick = {
                // Once Command is down, a busy main thread must not keep it held for the
                // rest of the original queue deadline.
                let hitDeadline = stackVerified ? min(deadline, .now() + .milliseconds(35)) : deadline
                guard PointerClickTarget.capture(at: point, until: hitDeadline)() == target else { return false }
                // Once the gesture-time stack is confirmed, the same interactive window ID
                // and foreground process suffice. Desktop/system surfaces can lack a listed ID.
                if !stackVerified || listed == nil {
                    stackVerified = target.matchesStack(stack, PendingWindowShortcut.windows(at: point))
                }
                return stackVerified && DispatchTime.now() < hitDeadline
            }
            let sent = postCommandClick(commandClickEvents(at: point, heldFlags: CGEventSource.flagsState(.combinedSessionState)),
                                        deadline: deadline, canClick: canClick)
            if sent { alignmentFeedback() }
            completion(sent)
        }
    }

    static func commandClickEvents(at point: CGPoint, heldFlags: CGEventFlags) -> [CGEvent]? {
        guard let source = CGEventSource(stateID: .privateState) else { return nil }
        var events: [CGEvent] = []
        // Some click handlers track Command via keyboard events. Only release it if we pressed it.
        let needsCommand = Modifier.command.isNeeded(in: heldFlags)
        if needsCommand {
            guard let press = modifierEvent(source, Modifier.command.keyCode, flags: heldFlags.union(.maskCommand)) else { return nil }
            events.append(press)
        }
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: .left) else { return nil }
            event.flags = .maskCommand
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.eventSourceUserData, value: commandClickEventTag)
            events.append(event)
        }
        if needsCommand {
            guard let release = modifierEvent(source, Modifier.command.keyCode, flags: heldFlags) else { return nil }
            events.append(release)
        }
        return events
    }

    // Called on the serial shortcut queue so another synthesized shortcut cannot interleave.
    @discardableResult
    static func postCommandClick(_ makeEvents: @autoclosure () -> [CGEvent]?, deadline: DispatchTime = .distantFuture,
                                 canClick: () -> Bool = { true },
                                 pause: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
                                 keyboard: (CGKeyCode) -> ModifierState = ModifierState.current,
                                 now: () -> CGEventTimestamp = { DispatchTime.now().uptimeNanoseconds },
                                 post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }) -> Bool {
        func emit(_ event: CGEvent) {
            event.timestamp = now()
            post(event)
        }

        // Read held modifiers only after the initial, potentially queued target check.
        guard canClick(), let events = makeEvents() else { return false }
        let ownsCommand = events.first?.type == .flagsChanged
        let start = now()
        guard start < deadline.uptimeNanoseconds else { return false }
        if ownsCommand, let press = events.first {
            let leadNanoseconds: UInt64 = 80_000_000
            guard deadline.uptimeNanoseconds - start > leadNanoseconds else { return false }
            emit(press)
            pause(Double(leadNanoseconds) / 1_000_000_000)
        }
        defer {
            if ownsCommand, let release = events.last,
               prepareRelease(release, key: .command, owned: [.command], remaining: [], keyboard: keyboard) {
                emit(release)
            }
        }
        // Never cancel between a mouse press and its release.
        if ownsCommand, !canClick() { return false }
        for event in events where event.type == .leftMouseDown || event.type == .leftMouseUp { emit(event) }
        return true
    }

    private static func alignmentFeedback() {
        DispatchQueue.main.async {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private static func post(_ shortcut: KeyShortcut, to pid: pid_t? = nil) -> Bool {
        postShortcut(shortcut, heldFlags: CGEventSource.flagsState(.combinedSessionState)) { event in
            if let pid { event.postToPid(pid) }
            else { event.post(tap: .cghidEventTap) }
        }
    }

    static func postShortcut(_ shortcut: KeyShortcut, heldFlags: CGEventFlags,
                             keyboard: (CGKeyCode) -> ModifierState = ModifierState.current,
                             post: (CGEvent) -> Void) -> Bool {
        guard let source = CGEventSource(stateID: .privateState) else { return false }
        let requested = Modifier.keys.filter { shortcut.modifiers.contains($0.modifier) }
        let owned = requested.filter { $0.isNeeded(in: heldFlags) }
        var flags = heldFlags
        var presses: [CGEvent] = []
        var releases: [(Modifier, CGEvent)] = []
        for key in owned {
            flags.insert(key.flag)
            guard let press = modifierEvent(source, key.keyCode, flags: flags),
                  let release = modifierEvent(source, key.keyCode, flags: []) else { return false }
            presses.append(press)
            releases.append((key, release))
        }

        // Only the configured chord goes on the action key, even when an unrelated key is
        // physically held. A newly focused PID receives these flags on both edges as well.
        let keyFlags = requested.reduce(hardwareFlags(for: shortcut.keyCode)) { $0.union($1.flag) }
        guard let down = keyEvent(source, CGKeyCode(shortcut.keyCode), down: true, flags: keyFlags),
              let up = keyEvent(source, CGKeyCode(shortcut.keyCode), down: false, flags: keyFlags) else { return false }
        for event in presses { post(event) }
        post(down)
        post(up)
        var remaining = owned.reduce(CGEventFlags()) { $0.union($1.flag) }
        for (key, event) in releases.reversed() {
            remaining.remove(key.flag)
            if prepareRelease(event, key: key, owned: owned, remaining: remaining, keyboard: keyboard) {
                // Releases were preallocated before the action key. Stamp them in posting order.
                event.timestamp = DispatchTime.now().uptimeNanoseconds
                post(event)
            }
        }
        return true
    }

    struct ModifierState {
        let keyIsPhysicallyDown: Bool
        let sessionFlags: CGEventFlags
        let hardwareFlags: CGEventFlags

        static func current(_ key: CGKeyCode) -> Self {
            Self(keyIsPhysicallyDown: CGEventSource.keyState(.hidSystemState, key: key),
                 sessionFlags: CGEventSource.flagsState(.combinedSessionState),
                 hardwareFlags: CGEventSource.flagsState(.hidSystemState))
        }
    }

    private struct Modifier {
        let modifier: KeyShortcut.Modifiers
        let keyCode: CGKeyCode
        let flag: CGEventFlags
        let leftMask: CGEventFlags
        let rightMask: CGEventFlags

        init(_ modifier: KeyShortcut.Modifiers, _ code: CGKeyCode, _ flag: CGEventFlags, _ left: Int32, _ right: Int32) {
            self.modifier = modifier
            keyCode = code
            self.flag = flag
            leftMask = CGEventFlags(rawValue: UInt64(left))
            rightMask = CGEventFlags(rawValue: UInt64(right))
        }

        func isNeeded(in held: CGEventFlags) -> Bool { !held.contains(flag) }

        static let command = Self(.command, 55, .maskCommand, NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK)
        static let keys: [Self] = [
            Self(.control, 59, .maskControl, NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK),
            Self(.option, 58, .maskAlternate, NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK),
            Self(.shift, 56, .maskShift, NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK),
            .command, Self(.function, 63, .maskSecondaryFn, 0, 0)
        ]
    }

    /// Only remove our own modifiers from the combined session. HID state identifies a
    /// physical takeover; the session also contains other sources such as remapping utilities.
    private static func prepareRelease(_ event: CGEvent, key: Modifier, owned: [Modifier], remaining: CGEventFlags,
                                       keyboard: (CGKeyCode) -> ModifierState) -> Bool {
        let state = keyboard(key.keyCode)
        guard !state.keyIsPhysicallyDown else { return false }
        var flags = state.sessionFlags
        for generated in owned {
            flags.subtract(generated.leftMask)
            if generated.rightMask.isEmpty || !flags.contains(generated.rightMask) { flags.remove(generated.flag) }
        }
        event.flags = flags.union(state.hardwareFlags).union(remaining)
        return true
    }

    /// a real keyboard sends numericPad+fn with arrow keys and fn with f/navigation keys.
    /// system shortcuts (e.g. ⌃← for spaces) are registered with these flags and won't match without them.
    private static func hardwareFlags(for keyCode: UInt16) -> CGEventFlags {
        if (123...126).contains(keyCode) { return [.maskNumericPad, .maskSecondaryFn] }
        return KeyShortcut.hardwareSetsFunctionFlag(keyCode: keyCode) ? [.maskSecondaryFn] : []
    }

    private static func keyEvent(_ source: CGEventSource?, _ code: CGKeyCode, down: Bool, flags: CGEventFlags) -> CGEvent? {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        event?.flags = flags
        return event
    }

    private static func modifierEvent(_ source: CGEventSource?, _ code: CGKeyCode, flags: CGEventFlags) -> CGEvent? {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
        event?.type = .flagsChanged
        event?.flags = flags
        return event
    }
}

enum Accessibility {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// shows the system permission prompt (does nothing if already granted).
    static func request() {
        // kAXTrustedCheckOptionPrompt is a global `var`, swift 6 won't let us use it directly.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
}
