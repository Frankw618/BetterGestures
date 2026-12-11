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
    static func postGlobal(_ event: CGEvent) { event.post(tap: .cghidEventTap) }

    static func recordHit() {}
    static func recordFocus() {}
    static func recordWindowListRead() {}
    static func recordReturnRetry() {}
}
