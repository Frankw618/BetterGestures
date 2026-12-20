import CoreGraphics
import Foundation

/// The live event sinks are not linked into either candidate acceptance executable.
enum ShortcutRoutingPlatform {
    static func closeInputCount(_ type: CGEventType) -> UInt32 {
        let physical = CGEventSource.counterForEventType(.hidSystemState, eventType:type)
        #if RESTORE_CLOSE_ACCEPTANCE
        return Probe.inputCount(type, physical:physical)
        #else
        return physical
        #endif
    }
#if RESTORE_CLOSE_ACCEPTANCE
    static var closeModifierFlags: CGEventFlags { Probe.closeModifierFlags }
#else
    static var closeModifierFlags: CGEventFlags { CGEventSource.flagsState(.combinedSessionState) }
#endif
    static var point: CGPoint? { Probe.point }
    static func permits(_ window: PendingWindowShortcut.Window) -> Bool { Probe.permits(window) }
    static func post(_ event: CGEvent, recipient: pid_t) { Probe.post(event, recipient: recipient) }
    static func postClick(_ down: CGEvent, _ up: CGEvent) -> Bool {
        // The fixture owns its receiver and never changes global modifier state.
        postGlobal(down)
        postGlobal(up)
        return true
    }
    static func postGlobal(_ event: CGEvent) {
        #if BINDING_ACCEPTANCE
        Probe.postToFixtureForeground(event)
        #else
        Probe.rejectGlobal(event)
        #endif
    }
    static func recordHit() { Probe.recordHit() }
    static func recordFocus() { Probe.recordFocus() }
    static func recordWindowListRead() { Probe.recordWindowListRead() }
    static func recordReturnRetry() {
#if RESTORE_CLOSE_ACCEPTANCE
        Probe.recordReturnRetry()
#endif
    }
}
