import CoreGraphics
import GestureCore
import IOKit.hidsystem

/// Posts a balanced chord, leaving focus and recipient decisions to the caller.
enum KeyboardEventSender {
    static func postShortcut(_ shortcut: KeyShortcut, heldFlags: CGEventFlags,
                             beforeModifiers: () -> Bool = { true }, beforeKey: (Bool) -> Bool = { _ in true },
                             keyboard: (CGKeyCode) -> ModifierState = ModifierState.current,
                             makeSource: () -> CGEventSource? = { CGEventSource(stateID: .privateState) },
                             makeEvent: (CGEventSource, CGKeyCode, Bool) -> CGEvent? = {
                                 CGEvent(keyboardEventSource: $0, virtualKey: $1, keyDown: $2)
                             },
                             trace: RouteTrace? = nil, post: (CGEvent) -> Void) -> Bool {
        guard let source = makeSource() else { return false }
        // Both modifier edges use flagsChanged. The flags at delivery distinguish the release.
        func modifierEvent(_ code: CGKeyCode, flags: CGEventFlags) -> CGEvent? {
            let event = makeEvent(source, code, true)
            event?.type = .flagsChanged
            event?.flags = flags
            return event
        }

        let requested = Modifier.keys.filter { shortcut.modifiers.contains($0.modifier) }
        let owned = requested.filter { $0.isNeeded(in: heldFlags) }
        var flags = heldFlags
        var presses: [CGEvent] = []
        var releases: [(Modifier, CGEvent)] = []
        for key in owned {
            flags.insert(key.flag)
            guard let press = modifierEvent(key.keyCode, flags: flags),
                  let release = modifierEvent(key.keyCode, flags: []) else { return false }
            presses.append(press)
            releases.append((key, release))
        }

        // Only the configured chord goes on the action key, even when an unrelated key is
        // physically held. A newly focused PID receives these flags on both edges as well.
        let keyFlags = requested.reduce(hardwareFlags(for: shortcut.keyCode)) { $0.union($1.flag) }
        guard let down = makeEvent(source, shortcut.keyCode, true) else { return false }
        down.flags = keyFlags
        guard let up = makeEvent(source, shortcut.keyCode, false) else { return false }
        up.flags = keyFlags

        // Check after event preparation. If the mode changes after claiming a modifier, skip
        // the action key and release the modifiers. An emitted key-down always gets its key-up.
        if !presses.isEmpty {
            guard beforeModifiers() else { return false }
            trace?.mark("modifiers.begin")
            for event in presses { post(event) }
        }
        let sent = beforeKey(!presses.isEmpty)
        if sent {
            trace?.mark("key.begin")
            post(down)
            post(up)
            trace?.mark("key.end")
        }
        var remaining = owned.reduce(CGEventFlags()) { $0.union($1.flag) }
        for (key, event) in releases.reversed() {
            remaining.remove(key.flag)
            if prepareRelease(event, key: key, owned: owned, remaining: remaining, keyboard: keyboard) {
                // Releases were preallocated before the action key. Stamp them in posting order.
                event.timestamp = DispatchTime.now().uptimeNanoseconds
                post(event)
            }
        }
        return sent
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

        static let keys: [Self] = [
            Self(.control, 59, .maskControl, NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK),
            Self(.option, 58, .maskAlternate, NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK),
            Self(.shift, 56, .maskShift, NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK),
            Self(.command, 55, .maskCommand, NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK),
            Self(.function, 63, .maskSecondaryFn, 0, 0)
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

    /// Preserve the key's intrinsic flags, including for physical keys recorded as "keycode:N".
    private static func hardwareFlags(for keyCode: UInt16) -> CGEventFlags {
        switch keyCode {
        case 123...126: return [.maskNumericPad, .maskSecondaryFn] // arrows
        case 65, 67, 69, 71, 75, 76, 78, 81...89, 91, 92, 95: return .maskNumericPad // ANSI/JIS keypad
        default: return KeyShortcut.hardwareSetsFunctionFlag(keyCode: keyCode) ? [.maskSecondaryFn] : []
        }
    }
}

extension DispatchCheck {
    /// Closing and ordinary window shortcuts verify the recipient once,
    /// then check ownership and user input before each new press.
    func postWindowChord(_ shortcut: KeyShortcut, heldFlags: CGEventFlags,
                         input: () -> CloseWindowEnvironment.InputStamp = CloseWindowEnvironment.inputStamp,
                         verify: (CloseWindowEnvironment.InputStamp) -> Bool,
                         keyboard: (CGKeyCode) -> KeyboardEventSender.ModifierState = KeyboardEventSender.ModifierState.current,
                         post: (CGEvent) -> Void) -> Bool {
        var verified: CloseWindowEnvironment.InputStamp?
        func readyToPost() -> Bool {
            let before = verified ?? input()
            if verified == nil {
                context.enter(.verify)
                defer { context.trace?.mark("verify.end") }
                guard verify(before) else { return false }
                verified = before
                context.enter(.send)
            }
            return permitsLocalInput() && unchangedInput(since: before, read: input)
        }
        return KeyboardEventSender.postShortcut(shortcut, heldFlags: heldFlags, beforeModifiers: readyToPost,
                                                beforeKey: { _ in readyToPost() }, keyboard: keyboard,
                                                trace: context.trace, post: post)
    }
}
