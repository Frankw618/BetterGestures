import CoreGraphics
import Foundation

/// System bindings used by the shortcut sender. Acceptance executables link their own
/// restricted bindings while compiling the same capture, focus and dispatch code.
enum ShortcutRoutingPlatform {
    static func closeInputCount(_ type: CGEventType) -> UInt32 {
        CGEventSource.counterForEventType(.hidSystemState, eventType: type)
    }

    static var closeModifierFlags: CGEventFlags { CGEventSource.flagsState(.combinedSessionState) }
    static var point: CGPoint? { CGEvent(source: nil)?.location }
    static func permits(_ window: PendingWindowShortcut.Window) -> Bool { window.pid > 0 }
    static func post(_ event: CGEvent, recipient: pid_t) { event.postToPid(recipient) }

    static func isModifierRestore(_ event: CGEvent) -> Bool {
        event.type == .mouseMoved &&
            event.getIntegerValueField(.eventSourceUserData) == CommandClickSender.eventTag &&
            event.getIntegerValueField(.mouseEventDeltaX) == 0 &&
            event.getIntegerValueField(.mouseEventDeltaY) == 0
    }

    // Keep synthesized clicks out of HID state. Hardware remains an independent
    // source of modifier changes and HID button remappers cannot consume the middle pair.
    static func deliveryTap(for event: CGEvent) -> CGEventTapLocation {
        guard event.getIntegerValueField(.eventSourceUserData) == CommandClickSender.eventTag else {
            return .cghidEventTap
        }
        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            guard event.flags == .maskCommand, event.getIntegerValueField(.mouseEventButtonNumber) == 0 else {
                return .cghidEventTap
            }
        case .otherMouseDown, .otherMouseUp:
            guard event.flags.isEmpty, event.getIntegerValueField(.mouseEventButtonNumber) == 2 else {
                return .cghidEventTap
            }
        case .mouseMoved:
            guard isModifierRestore(event) else { return .cghidEventTap }
        default: return .cghidEventTap
        }
        return .cgSessionEventTap
    }

    static func postGlobal(_ event: CGEvent) { event.post(tap: deliveryTap(for: event)) }

    struct ClickState {
        static let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskShift, .maskAlternate, .maskAlphaShift,
                                              .maskSecondaryFn, .maskHelp, .maskNumericPad]
        let session: CGEventFlags
        let hardware: CGEventFlags
        let changes: UInt32

        static func current() -> Self {
            Self(session: CGEventSource.flagsState(.combinedSessionState),
                 hardware: CGEventSource.flagsState(.hidSystemState),
                 changes: CGEventSource.counterForEventType(.combinedSessionState, eventType: .flagsChanged))
        }
    }

    static func postClick(_ down: CGEvent, _ up: CGEvent) -> Bool {
        deliverClick(down, up, read: ClickState.current, makeMotion: {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: down.location, mouseButton: .left)
        }, currentPoint: { point }, post: postGlobal)
    }

    // Quartz remembers the flags of the last mouse event even after its button
    // goes up. Restore the user's flags at the current pointer without a key event.
    static func deliverClick(_ down: CGEvent, _ up: CGEvent, read: () -> ClickState,
                             makeMotion: () -> CGEvent?, currentPoint: () -> CGPoint?,
                             post: (CGEvent) -> Void) -> Bool {
        guard let motion = makeMotion() else { return false }
        let before = read()
        // A revocation during the press must never suppress the matching release.
        for event in [down, up] {
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            post(event)
        }
        let after = read()
        let flags: CGEventFlags
        if before.hardware.intersection(ClickState.modifiers) != after.hardware.intersection(ClickState.modifiers) {
            flags = after.hardware
        } else if before.changes != after.changes {
            flags = after.session
        } else {
            flags = before.session
        }
        // The generic command bit on a synthesized left click doesn't encode
        // which side the user held. Keep the original device flags as well.
        guard !up.flags.isEmpty || !flags.intersection(ClickState.modifiers).isEmpty else { return true }
        motion.location = currentPoint() ?? down.location
        motion.flags = flags
        motion.setIntegerValueField(.eventSourceUserData, value: CommandClickSender.eventTag)
        motion.setIntegerValueField(.mouseEventDeltaX, value: 0)
        motion.setIntegerValueField(.mouseEventDeltaY, value: 0)
        motion.timestamp = DispatchTime.now().uptimeNanoseconds
        post(motion)
        return true
    }

    static func recordHit() {}
    static func recordFocus() {}
    static func recordWindowListRead() {}
    static func recordReturnRetry() {}
}
