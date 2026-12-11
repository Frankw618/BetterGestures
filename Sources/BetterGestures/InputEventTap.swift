import CoreGraphics
import Foundation

/// A distinct registration per port. Operations that mutate a port run on the
/// same run loop as its callbacks. The main-thread health check only reads it.
protocol InputEventTap: AnyObject, Sendable {
    var isEnabled: Bool { get }
    func enable() -> Bool
    func invalidate()
}

final class QuartzInputEventTap: InputEventTap, @unchecked Sendable {
    private weak var owner: InputFilter?
    private var port: CFMachPort!
    private var source: CFRunLoopSource!

    init?(_ filter: InputFilter) {
        owner = filter
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: InputFilter.eventMask, callback: { proxy, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let tap = Unmanaged<QuartzInputEventTap>.fromOpaque(refcon).takeUnretainedValue()
                let drop = tap.owner?.receive(type, event, from: tap, insertBefore: { $0.tapPostEvent(proxy) })
                return drop == true ? nil : Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return nil }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return nil
        }
        self.port = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
    }

    deinit {
        if let port, CFMachPortIsValid(port) { CFMachPortInvalidate(port) }
    }

    var isEnabled: Bool { CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port) }

    func enable() -> Bool {
        guard CFMachPortIsValid(port) else { return false }
        CGEvent.tapEnable(tap: port, enable: true)
        return isEnabled
    }

    func invalidate() {
        // Keep the callback context alive until removal on this same run loop.
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
        CFMachPortInvalidate(port)
    }
}
