import CoreGraphics
import Foundation
import os

/// Captures a trackpad button press and its matching drags and release when a mapped
/// click gesture uses the press. The event tap's thread owns the captured-button state.
final class InputFilter: @unchecked Sendable {
    private static let log = Logger(subsystem: DebugLogger.subsystem, category: "input")

    static let eventMask: CGEventMask = {
        let buttons: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                      .rightMouseDown, .rightMouseUp, .rightMouseDragged]
        return buttons.reduce(CGEventMask(0)) { $0 | CGEventMask(1) << $1.rawValue }
    }()

    private let fingerCount: @Sendable (UInt64) -> Int
    /// true if the click was used as a gesture; the click is swallowed then.
    private let onClick: @Sendable (UInt64) -> Bool
    private let clickDevices = OSAllocatedUnfairLock(initialState: [UInt64: UInt64]())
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
    private struct CapturedPress {
        let number: Int64
        let senders: Set<UInt64>
        let started: UInt64
    }
    private var swallowedButtons: [ButtonPress: CapturedPress] = [:]

    init(fingerCount: @escaping @Sendable (UInt64) -> Int, onClick: @escaping @Sendable (UInt64) -> Bool) {
        self.fingerCount = fingerCount
        self.onClick = onClick
    }

    var isInstalled: Bool {
        guard let tap, CFMachPortIsValid(tap) else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    func setClickDevices(_ senders: [UInt64: UInt64]) {
        clickDevices.withLock { $0 = senders }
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
            swallowedButtons.removeAll(keepingCapacity: true)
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
            swallowedButtons.removeAll(keepingCapacity: true)
            Self.log.notice("event filter was disabled by the system, turned it back on")
            return false
        case .leftMouseDown, .rightMouseDown:
            let button: CGMouseButton = type == .leftMouseDown ? .left : .right
            let sender = TrackpadClickSource.sender(of: event)
            let devices = clickDevices.withLock { $0 }
            // A new physical press replaces this sender's previous press even if the device
            // is no longer eligible for recognition after a rescan.
            if let old = capturedButton(button, sender: sender) { swallowedButtons[old] = nil }
            guard sender != 0, let device = devices[sender] else { return false }
            let key = ButtonPress(sender: sender, button: button)
            let swallow = captureClicks.withLock { $0 } && fingerCount(device) >= 3 && onClick(device)
            if swallow {
                // A disconnected device may never send an up. Keep enough room for all eight
                // devices' two buttons plus their previous generation of outstanding releases.
                if swallowedButtons.count >= 32, let oldest = swallowedButtons
                    .filter({ devices[$0.key.sender] == nil }).min(by: { $0.value.started < $1.value.started }) {
                    swallowedButtons[oldest.key] = nil
                }
                let sources = Set(devices.compactMap { $0.value == device ? $0.key : nil })
                swallowedButtons[key] = CapturedPress(number: event.getIntegerValueField(.mouseEventNumber),
                                                       senders: sources, started: DispatchTime.now().uptimeNanoseconds)
            } else {
                swallowedButtons[key] = nil
            }
            return swallow
        case .leftMouseDragged, .leftMouseUp:
            return dropButtonEvent(event, button: .left, released: type == .leftMouseUp)
        case .rightMouseDragged, .rightMouseUp:
            return dropButtonEvent(event, button: .right, released: type == .rightMouseUp)
        default:
            return false
        }
    }

    private func capturedButton(_ button: CGMouseButton, sender: UInt64, releaseNumber: Int64 = 0) -> ButtonPress? {
        guard sender != 0 else { return nil }
        var matches = swallowedButtons.lazy.filter { key, press in
            key.button == button && press.senders.contains(sender) &&
                (releaseNumber == 0 || press.number == 0 || press.number == releaseNumber)
        }.makeIterator()
        guard let match = matches.next(), matches.next() == nil else { return nil }
        return match.key
    }

    private func dropButtonEvent(_ event: CGEvent, button: CGMouseButton, released: Bool) -> Bool {
        guard !swallowedButtons.isEmpty else { return false }
        let sender = TrackpadClickSource.sender(of: event)
        let number = event.getIntegerValueField(.mouseEventNumber)
        let key: ButtonPress
        if sender != 0 {
            // Use the ownership established at mouse-down. The live sender map can change
            // while this press is held, including disappearing altogether on disconnect.
            guard let captured = capturedButton(button, sender: sender, releaseNumber: released ? number : 0) else { return false }
            key = captured
        } else {
            // Quartz can omit the sender on the release. Its nonzero press number still
            // identifies the matching up; drags have no such documented guarantee.
            guard released, number != 0 else { return false }
            let matches = swallowedButtons.keys.filter { $0.button == button && swallowedButtons[$0]?.number == number }
            guard matches.count == 1, let match = matches.first else { return false }
            key = match
        }
        if released { swallowedButtons[key] = nil }
        return true
    }
}

private func inputTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let filter = Unmanaged<InputFilter>.fromOpaque(refcon).takeUnretainedValue()
    return filter.shouldDrop(type, event) ? nil : Unmanaged.passUnretained(event)
}
