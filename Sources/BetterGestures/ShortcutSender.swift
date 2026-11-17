import AppKit
import ApplicationServices
import CoreGraphics
import GestureCore
import IOKit.hidsystem
import os

struct ActionContext: Sendable {
    let excludedBundleIDs: Set<String>
    let frontmostPID: pid_t?
    let requiresOriginalForeground: Bool
    let isCurrent: @Sendable () -> Bool

    typealias Foreground = () -> (pid_t?, String?)

    static func foreground() -> (pid_t?, String?) {
        let app = NSWorkspace.shared.frontmostApplication
        return (app?.processIdentifier, app?.bundleIdentifier)
    }

    func denial(trusted: () -> Bool = { Accessibility.isTrusted },
                foreground: Foreground = Self.foreground) -> GestureOutcome? {
        guard isCurrent() else { return .cancelled }
        guard trusted() else { return .permissionDenied }
        let (pid, bundleID) = foreground()
        guard let pid else { return .targetUnavailable }
        if !excludedBundleIDs.isEmpty {
            guard let bundleID else { return .targetUnavailable }
            if excludedBundleIDs.contains(bundleID) { return .excludedApplication }
        }
        if requiresOriginalForeground && pid != frontmostPID { return .targetChanged }
        return isCurrent() ? nil : .cancelled
    }
}

/// Keep the first concrete failure when an OS check must return a Boolean (including on the main thread).
private struct DispatchCheck: Sendable {
    let context: ActionContext
    let deadline: DispatchTime
    private let failure = OSAllocatedUnfairLock<GestureOutcome?>(initialState: nil)

    init(_ context: ActionContext, _ deadline: DispatchTime) {
        self.context = context
        self.deadline = deadline
    }

    func reject(_ reason: GestureOutcome) -> Bool {
        let outcome: GestureOutcome
        if DispatchTime.now() >= deadline { outcome = .timedOut }
        else if !context.isCurrent() { outcome = .cancelled }
        else { outcome = reason }
        failure.withLock { if $0 == nil { $0 = outcome } }
        return false
    }

    func current() -> Bool {
        if DispatchTime.now() >= deadline { return reject(.timedOut) }
        return context.isCurrent() || reject(.cancelled)
    }

    func allowed(trusted: () -> Bool = { Accessibility.isTrusted }, foreground: ActionContext.Foreground = ActionContext.foreground) -> Bool {
        guard current() else { return false }
        if let reason = context.denial(trusted: trusted, foreground: foreground) { return reject(reason) }
        return current()
    }

    func outcome(_ sent: Bool, otherwise: GestureOutcome) -> GestureOutcome {
        if sent { return .sent }
        _ = current()
        return failure.withLock { $0 } ?? otherwise
    }

    func keyDeadline(ownsModifiers: Bool) -> DispatchTime {
        ownsModifiers ? min(deadline, .now() + .milliseconds(35)) : deadline
    }
}

enum ShortcutSender {
    typealias Prepared = @Sendable () -> GestureOutcome
    private static let recipientChecks = DispatchQueue(label: "dev.ozberk.BetterGestures.recipient", qos: .userInteractive)

    /// Called on the recognizing callback immediately after releasing its lock. The returned work
    /// runs in recognition order on the sending queue, with the original point, stack and deadline.
    static func capture(_ action: GestureAction, context: ActionContext, until deadline: DispatchTime) -> Prepared {
        let check = DispatchCheck(context, deadline)
        guard check.current() else { return { check.outcome(false, otherwise: .cancelled) } }
        if case .shortcut(let shortcut) = action {
            return { postPlainShortcut(shortcut, context: context, until: deadline) }
        }
        guard let point = CGEvent(source: nil)?.location, let windows = PendingWindowShortcut.windows(at: point) else {
            return { check.outcome(false, otherwise: .targetUnavailable) }
        }
        if case .focusedShortcut(let shortcut) = action {
            guard !windows.isEmpty else { return { .targetUnavailable } }
            let originalHit = PendingWindowShortcut.captureHit(at: point, until: deadline)
            return {
                guard check.allowed(), let id = originalHit() else { return check.outcome(false, otherwise: .targetUnavailable) }
                let pending = PendingWindowShortcut(windows: windows, deadline: deadline, intendedWindow: id)
                let hit = { PendingWindowShortcut.captureHit(at: point, until: deadline)() }
                let sent = pending.perform(currentWindows: PendingWindowShortcut.windows(at: point) ?? [], hitWindow: hit,
                    focus: { target -> PointerWindow? in
                        if let owner = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier,
                           context.excludedBundleIDs.contains(owner) { _ = check.reject(.excludedApplication); return nil }
                        let window: PointerWindow
                        do {
                            window = try PointerWindow(at: point, target: target, excluding: context.excludedBundleIDs, until: deadline)
                        } catch PointerWindow.LookupError.identityMismatch {
                            _ = check.reject(.targetChanged)
                            return nil
                        } catch {
                            _ = check.reject(.targetUnavailable)
                            return nil
                        }
                        guard hit() == target.id else { return nil }
                        guard window.focus(while: check.current, permitsInput: { check.allowed() })
                        else { _ = check.reject(.focusFailed); return nil }
                        return window
                    },
                    isFocused: { window in
                        if let reason = window.verificationFailure { return check.reject(reason) }
                        return true
                    },
                    post: { window in
                        let target = PendingWindowShortcut.Window(id: id, pid: window.pid)
                        let sent = postShortcut(shortcut, heldFlags: CGEventSource.flagsState(.combinedSessionState),
                                                beforeModifiers: { check.allowed() },
                                                beforeKey: { ownsModifiers in
                                                    let limit = check.keyDeadline(ownsModifiers: ownsModifiers)
                                                    let reason = focusedKeyFailure(target: target, until: limit,
                                                        hasFocus: window.hasFocus(until:), liveTarget: { until in
                                                            PointerClickTarget.capture(at: point, until: until, accepting: { live in
                                                                check.allowed(foreground: { (live.foregroundPID, live.foregroundBundleID) })
                                                            })()
                                                        })
                                                    if let reason { return check.reject(reason) }
                                                    return check.current()
                                                },
                                                post: { $0.postToPid(window.pid) })
                        return sent || check.reject(.eventCreationFailed)
                    })
                if sent { alignmentFeedback() }
                return check.outcome(sent, otherwise: .targetChanged)
            }
        }
        let original = PointerClickTarget.capture(at: point, until: deadline)
        return { performCommandClick(at: point, windows: windows, original: original, check: check) }
    }

    /// Identity/geometry was proved before claiming modifiers. Verify focus on that exact AX
    /// element, then sample the current pointer hit and foreground owner before posting the key.
    static func focusedKeyFailure(target: PendingWindowShortcut.Window, until deadline: DispatchTime,
                                  hasFocus: (DispatchTime) -> Bool, liveTarget: (DispatchTime) -> PointerClickTarget?) -> GestureOutcome? {
        guard DispatchTime.now() < deadline else { return .timedOut }
        let focused = hasFocus(deadline)
        guard DispatchTime.now() < deadline else { return .timedOut }
        guard focused else { return .focusFailed }
        let live = liveTarget(deadline)
        guard DispatchTime.now() < deadline else { return .timedOut }
        guard let live else { return .targetUnavailable }
        guard live.window == target.id else { return .targetChanged }
        return live.foregroundPID == target.pid ? nil : .focusFailed
    }

    static func postPlainShortcut(_ shortcut: KeyShortcut, context: ActionContext, until deadline: DispatchTime,
                                  heldFlags: CGEventFlags = CGEventSource.flagsState(.combinedSessionState),
                                  trusted: @escaping @Sendable () -> Bool = { Accessibility.isTrusted },
                                  foreground: @escaping @Sendable () -> (pid_t?, String?) = ActionContext.foreground,
                                  keyboard: (CGKeyCode) -> ModifierState = ModifierState.current,
                                  validationQueue: DispatchQueue = recipientChecks,
                                  postEvent: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }) -> GestureOutcome {
        let check = DispatchCheck(context, deadline)
        let sent = postShortcut(shortcut, heldFlags: heldFlags,
                                beforeModifiers: { check.allowed(trusted: trusted, foreground: foreground) },
                                beforeKey: { ownsModifiers in
                                    // Workspace notifications may still be queued even though the recipient changed.
                                    guard ownsModifiers else { return check.allowed(trusted: trusted, foreground: foreground) }
                                    let limit = check.keyDeadline(ownsModifiers: true)
                                    let read = captureBeforeDeadline(on: validationQueue, until: limit) {
                                        check.allowed(trusted: trusted, foreground: foreground)
                                    }
                                    guard let allowed = read() else { return check.reject(.timedOut) }
                                    return allowed && check.current()
                                }, keyboard: keyboard, post: postEvent)
        return check.outcome(sent, otherwise: .eventCreationFailed)
    }

    // Shared with the physical click filter so our generated press/release pass through together.
    static let commandClickEventTag: Int64 = 0x4247_434C_4943_4B

    static func clickOwnerDenial(_ listed: PendingWindowShortcut.Window?, excluded: Set<String>,
                                 bundleID: (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }) -> GestureOutcome? {
        guard !excluded.isEmpty, let listed else { return nil }
        guard let owner = bundleID(listed.pid), !owner.isEmpty else { return .targetUnavailable }
        return excluded.contains(owner) ? .excludedApplication : nil
    }

    private static func performCommandClick(at point: CGPoint, windows: [PendingWindowShortcut.Window],
                                            original: @Sendable () -> PointerClickTarget?, check: DispatchCheck) -> GestureOutcome {
        guard check.allowed(), let target = original() else { return check.outcome(false, otherwise: .targetUnavailable) }
        let excluded = check.context.excludedBundleIDs
        if let bundle = target.foregroundBundleID, excluded.contains(bundle) { return .excludedApplication }
        let listed = windows.first { $0.id == target.window }
        if let reason = clickOwnerDenial(listed, excluded: excluded) { return reason }

        var stackVerified = false
        let canClick = {
            let hitDeadline = stackVerified ? min(check.deadline, .now() + .milliseconds(35)) : check.deadline
            if !stackVerified, !target.matchesStack(windows, PendingWindowShortcut.windows(at: point)) {
                return check.reject(.targetChanged)
            }
            let recheckUnlistedStack = stackVerified && listed == nil
            let hit = PointerClickTarget.capture(at: point, until: hitDeadline, accepting: { hit in
                guard hit == target, check.allowed(foreground: { (hit.foregroundPID, hit.foregroundBundleID) }) else { return false }
                return !recheckUnlistedStack || target.matchesStack(windows, PendingWindowShortcut.windows(at: point))
            })()
            if DispatchTime.now() >= hitDeadline { return check.reject(.timedOut) }
            guard hit != nil else { return check.reject(.targetChanged) }
            stackVerified = true
            return true
        }
        func events() -> [CGEvent]? {
            let events = commandClickEvents(at: point, heldFlags: CGEventSource.flagsState(.combinedSessionState))
            if events == nil { _ = check.reject(.eventCreationFailed) }
            return events
        }
        let sent = postCommandClick(events(), deadline: check.deadline, canClick: canClick, permitsInput: check.current)
        if sent { alignmentFeedback() }
        return check.outcome(sent, otherwise: .timedOut)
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
                                 canClick: () -> Bool = { true }, permitsInput: () -> Bool = { true },
                                 pause: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
                                 keyboard: (CGKeyCode) -> ModifierState = ModifierState.current,
                                 now: () -> CGEventTimestamp = { DispatchTime.now().uptimeNanoseconds },
                                 post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }) -> Bool {
        func emit(_ event: CGEvent) {
            event.timestamp = now()
            post(event)
        }

        // Read held modifiers only after the initial, potentially queued target check.
        guard canClick(), let events = makeEvents(), permitsInput() else { return false }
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
        if ownsCommand {
            guard permitsInput(), canClick(), permitsInput(), now() < deadline.uptimeNanoseconds else { return false }
        }
        for event in events where event.type == .leftMouseDown || event.type == .leftMouseUp { emit(event) }
        return true
    }

    private static func alignmentFeedback() {
        DispatchQueue.main.async {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    static func postShortcut(_ shortcut: KeyShortcut, heldFlags: CGEventFlags,
                             beforeModifiers: () -> Bool = { true }, beforeKey: (Bool) -> Bool = { _ in true },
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
        // Check after event preparation. If the mode changes after claiming a modifier, skip
        // the action key and release the modifiers. An emitted key-down always gets its key-up.
        if !presses.isEmpty {
            guard beforeModifiers() else { return false }
            for event in presses { post(event) }
        }
        let sent = beforeKey(!presses.isEmpty)
        if sent {
            post(down)
            post(up)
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
