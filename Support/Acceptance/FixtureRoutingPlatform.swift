import CoreGraphics
import Foundation

/// The live event sinks are not linked into either candidate acceptance executable.
enum ShortcutRoutingPlatform {
    static var point: CGPoint? { Probe.point }
    static func permits(_ window: PendingWindowShortcut.Window) -> Bool { Probe.permits(window) }
    static func post(_ event: CGEvent, recipient: pid_t) { Probe.post(event, recipient: recipient) }
    static func postGlobal(_ event: CGEvent) { Probe.rejectGlobal(event) }
    static func recordHit() { Probe.recordHit() }
    static func recordFocus() { Probe.recordFocus() }
    static func recordWindowListRead() { Probe.recordWindowListRead() }
}
