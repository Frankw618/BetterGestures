import AppKit
import ApplicationServices
import CoreGraphics
import GestureCore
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
            commandClick(completion: completion)
        }
    }

    private static let queue = DispatchQueue(label: "dev.ozberk.BetterGestures.shortcuts", qos: .userInteractive)

    private static func sendToWindowUnderPointer(_ shortcut: KeyShortcut, excludedBundleIDs: Set<String>,
                                                 completion: @escaping @Sendable (Bool) -> Void) {
        let deadline = DispatchTime.now() + .milliseconds(500)
        guard let point = CGEvent(source: nil)?.location else { completion(false); return }
        let windows = PendingWindowShortcut.windows(at: point)
        guard !windows.isEmpty else { completion(false); return }

        // Pin AppKit's exact hit as soon as the main thread is available, independently of
        // earlier AX work. Never wait for the main thread while holding the touch callback lock.
        let selection = OSAllocatedUnfairLock<CGWindowID?>(initialState: nil)
        let capture = DispatchGroup()
        DispatchQueue.main.async(group: capture) {
            guard DispatchTime.now() < deadline else { return }
            let id = PendingWindowShortcut.interactiveWindow(at: point)
            selection.withLock { $0 = id }
        }
        queue.async {
            guard Accessibility.isTrusted, capture.wait(timeout: deadline) == .success,
                  let id = selection.withLock({ $0 }) else { completion(false); return }
            let pending = PendingWindowShortcut(windows: windows, deadline: deadline, intendedWindow: id)
            let sent = pending.perform(
                currentWindows: PendingWindowShortcut.windows(at: point),
                hitWindow: { PendingWindowShortcut.hitWindow(at: point) },
                focus: { target -> PointerWindow? in
                    guard let window = PointerWindow(at: point, owner: target.pid, excluding: excludedBundleIDs),
                          PendingWindowShortcut.hitWindow(at: point) == target.id,
                          window.focus(until: deadline) else { return nil }
                    return window
                },
                post: { window in
                    window.isFocused && DispatchTime.now() < deadline && post(shortcut, to: window.pid)
                }
            )
            if sent { alignmentFeedback() }
            completion(sent)
        }
    }

    // Shared with the physical click filter so our generated press/release pass through together.
    static let commandClickEventTag: Int64 = 0x4247_434C_4943_4B

    private static func commandClick(completion: @escaping @Sendable (Bool) -> Void) {
        let point = CGEvent(source: nil)?.location
        queue.async {
            guard Accessibility.isTrusted, let point, let events = commandClickEvents(at: point)
            else { completion(false); return }
            for event in events { event.post(tap: .cghidEventTap) }
            alignmentFeedback()
            completion(true)
        }
    }

    static func commandClickEvents(at point: CGPoint) -> [CGEvent]? {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                               mouseCursorPosition: point, mouseButton: .left) else { return nil }
        let events = [down, up]
        for event in events {
            event.flags = .maskCommand
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.eventSourceUserData, value: commandClickEventTag)
        }
        return events
    }

    private static func alignmentFeedback() {
        DispatchQueue.main.async {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    /// Release modifiers in reverse order so the system doesn't leave them held.
    private static func post(_ shortcut: KeyShortcut, to pid: pid_t? = nil) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        let modifiers = modifierKeys.filter { shortcut.modifiers.contains($0.modifier) }
        var flags: CGEventFlags = []
        var events: [CGEvent?] = []

        for m in modifiers {
            flags.insert(m.flag)
            events.append(modifierEvent(source, m.keyCode, flags: flags))
        }
        let keyFlags = flags.union(hardwareFlags(for: shortcut.keyCode))
        events.append(keyEvent(source, CGKeyCode(shortcut.keyCode), down: true, flags: keyFlags))
        events.append(keyEvent(source, CGKeyCode(shortcut.keyCode), down: false, flags: keyFlags))
        for m in modifiers.reversed() {
            flags.remove(m.flag)
            events.append(modifierEvent(source, m.keyCode, flags: flags))
        }

        // Construct the whole sequence before posting anything, including modifier key-up.
        let sequence = events.compactMap { $0 }
        guard sequence.count == events.count else { return false }
        for event in sequence {
            if let pid { event.postToPid(pid) }
            else { event.post(tap: .cghidEventTap) }
        }
        return true
    }

    private static let modifierKeys: [(modifier: KeyShortcut.Modifiers, keyCode: CGKeyCode, flag: CGEventFlags)] = [
        (.control, 59, .maskControl),
        (.option, 58, .maskAlternate),
        (.shift, 56, .maskShift),
        (.command, 55, .maskCommand),
        (.function, 63, .maskSecondaryFn),
    ]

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
