import CoreGraphics
import Foundation
import os

/// A token survives aliases in a device's HID sender paths. A delayed release cannot end a newer press.
struct TrackpadPress: Sendable, Equatable {
    enum Phase { case down, drag, up }
    let device: UInt64
    let button: CGMouseButton
    let id: UInt64
    let generation: UInt64
}

/// Captures a trackpad button press and its matching drags and release when a mapped
/// click gesture uses the press. The event tap's thread owns the captured-button state.
final class InputFilter: @unchecked Sendable {
    private static let log = Logger(subsystem: DebugLogger.subsystem, category: "input")

    static let eventMask: CGEventMask = {
        let buttons: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                      .rightMouseDown, .rightMouseUp, .rightMouseDragged]
        return buttons.reduce(CGEventMask(0)) { $0 | CGEventMask(1) << $1.rawValue }
    }()

    private let handlePress: @Sendable (TrackpadPress, TrackpadPress.Phase) -> Bool
    private let hardwareButtonDown: @Sendable (CGMouseButton) -> Bool
    private let clickDevices = OSAllocatedUnfairLock(initialState: (map: [UInt64: UInt64](), generation: UInt64(0)))
    private let captureClicks = OSAllocatedUnfairLock(initialState: false)
    private var tap: CFMachPort?
    // A replacement Mach port uses the same event thread, including its button state.
    private lazy var eventLoop: CFRunLoop = {
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var loop: CFRunLoop!
        let thread = Thread {
            let keepAlive = Port()
            RunLoop.current.add(keepAlive, forMode: .default)
            loop = CFRunLoopGetCurrent()
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "InputFilter"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return loop
    }()
    private struct ButtonPress: Hashable {
        var sender: UInt64
        var button: CGMouseButton
    }
    private struct ObservedPress {
        let press: TrackpadPress
        let number: Int64
        let senders: Set<UInt64>
        let timestamp: UInt64
        let captured: Bool
        var interrupted = false
        var swallowed: Bool { captured && !interrupted }
    }
    private var presses: [ButtonPress: ObservedPress] = [:]
    private var nextPressID: UInt64 = 0

    init(handlePress: @escaping @Sendable (TrackpadPress, TrackpadPress.Phase) -> Bool,
         hardwareButtonDown: @escaping @Sendable (CGMouseButton) -> Bool = { CGEventSource.buttonState(.hidSystemState, button: $0) }) {
        self.handlePress = handlePress
        self.hardwareButtonDown = hardwareButtonDown
    }

    var isInstalled: Bool {
        guard let tap, CFMachPortIsValid(tap) else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    func setClickDevices(_ senders: [UInt64: UInt64], generation: UInt64 = 0) {
        clickDevices.withLock { $0 = (senders, generation) }
    }

    func setCaptureClicks(_ enabled: Bool) {
        captureClicks.withLock { $0 = enabled }
    }

    /// installs the event tap. fails (false) without the accessibility permission.
    /// call from the main thread.
    func install() -> Bool {
        if let tap, CFMachPortIsValid(tap) {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            if CGEvent.tapIsEnabled(tap: tap) { return true }
            CFMachPortInvalidate(tap)
        }
        tap = nil
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: Self.eventMask, callback: inputTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        self.tap = tap

        let loop = eventLoop
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [self] in
            reconcileInterruptedPresses()
            CFRunLoopAddSource(loop, source, .commonModes)
        }
        CFRunLoopWakeUp(loop)
        CGEvent.tapEnable(tap: tap, enable: true)
        Self.log.notice("event filter installed")
        return true
    }

    /// true if the event should be dropped.
    func shouldDrop(_ type: CGEventType, _ event: CGEvent) -> Bool {
        // A synthesized Command-click is the output of a gesture, even if fingers are still down.
        if event.getIntegerValueField(.eventSourceUserData) == ShortcutSender.commandClickEventTag {
            return false
        }
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // the system found the tap too slow and disabled it; turn it back on.
            DispatchQueue.main.async { [weak self] in
                if let tap = self?.tap, CFMachPortIsValid(tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            }
            reconcileInterruptedPresses()
            Self.log.notice("event filter was disabled by the system, turned it back on")
            return false
        case .leftMouseDown, .rightMouseDown:
            let button: CGMouseButton = type == .leftMouseDown ? .left : .right
            let sender = TrackpadClickSource.sender(of: event)
            let old = matching(button, sender: sender, number: 0)
            if let old {
                if old.value.timestamp > event.timestamp { return false }
                let number = event.getIntegerValueField(.mouseEventNumber)
                if old.value.press.generation == clickDevices.withLock({ $0.generation }),
                   number != 0 && number == old.value.number {
                    return old.value.swallowed
                }
                presses[old.key] = nil
            }
            // Install the replacement token before retiring the old one. Frames can arrive
            // on another thread between callbacks, even though Quartz orders the button events.
            let swallow = observe(event, button: button, sender: sender, phase: .down)
            if let old { _ = handlePress(old.value.press, .up) }
            return swallow
        case .leftMouseDragged, .leftMouseUp, .rightMouseDragged, .rightMouseUp:
            let button: CGMouseButton = type == .leftMouseDragged || type == .leftMouseUp ? .left : .right
            let released = type == .leftMouseUp || type == .rightMouseUp
            let sender = TrackpadClickSource.sender(of: event)
            let number = released ? event.getIntegerValueField(.mouseEventNumber) : 0
            if let (key, record) = matching(button, sender: sender, number: number) {
                guard event.timestamp >= record.timestamp else { return false }
                if released {
                    // After a new press or reconnect, a matching sender and recent timestamp
                    // cannot pair an up if either press number is missing. Leave the current
                    // press intact while hardware still reports the button down.
                    let uncertain = number == 0 || record.number == 0 || (record.interrupted && sender == 0)
                    if uncertain && hardwareButtonDown(button) { return false }
                    end(key)
                } else if captureClicks.withLock({ $0 }),
                          clickDevices.withLock({ $0.generation == record.press.generation && $0.map[sender] == record.press.device }) {
                    _ = handlePress(record.press, .drag)
                }
                return record.swallowed
            }
            // A native drag may already be underway when observation starts. Its down
            // belonged to the system, so its drags and release must continue there.
            guard !released, !presses.contains(where: { $0.key.button == button && $0.value.senders.contains(sender) })
                else { return false }
            return observe(event, button: button, sender: sender, phase: .drag)
        default:
            return false
        }
    }

    private func observe(_ event: CGEvent, button: CGMouseButton, sender: UInt64, phase: TrackpadPress.Phase) -> Bool {
        let devices = clickDevices.withLock { $0 }
        guard captureClicks.withLock({ $0 }), sender != 0, let device = devices.map[sender] else { return false }
        nextPressID &+= 1
        let press = TrackpadPress(device: device, button: button, id: nextPressID, generation: devices.generation)
        let handled = handlePress(press, phase)
        let swallow = phase == .down && handled
        let key = ButtonPress(sender: sender, button: button)
        // Drop oldest disconnected ownership when its device never delivered a release.
        if presses.count >= 32, let oldest = presses.filter({ devices.map[$0.key.sender] == nil })
            .min(by: { $0.value.press.id < $1.value.press.id }) {
            end(oldest.key)
        }
        let senders = Set(devices.map.compactMap { $0.value == device ? $0.key : nil })
        presses[key] = ObservedPress(press: press, number: event.getIntegerValueField(.mouseEventNumber),
                                     senders: senders, timestamp: event.timestamp,
                                     captured: swallow)
        return swallow
    }

    private func matching(_ button: CGMouseButton, sender: UInt64, number: Int64)
        -> Dictionary<ButtonPress, ObservedPress>.Element? {
        guard sender != 0 || number != 0 else { return nil }
        var matches = presses.lazy.filter { key, record in
            guard key.button == button else { return false }
            if sender == 0 { return number == record.number }
            return record.senders.contains(sender) && (number == 0 || record.number == 0 || number == record.number)
        }.makeIterator()
        guard let match = matches.next(), matches.next() == nil else { return nil }
        return match
    }

    private func end(_ key: ButtonPress) {
        if let record = presses.removeValue(forKey: key) { _ = handlePress(record.press, .up) }
    }

    private func reconcileInterruptedPresses() {
        // A press or release could have reached the system during the gap. Resume native
        // delivery, but keep already-attributed holds until a release can be verified.
        for (key, record) in presses {
            if hardwareButtonDown(record.press.button) {
                presses[key]?.interrupted = true
            } else {
                end(key)
            }
        }
    }
}

private func inputTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let filter = Unmanaged<InputFilter>.fromOpaque(refcon).takeUnretainedValue()
    return filter.shouldDrop(type, event) ? nil : Unmanaged.passUnretained(event)
}
