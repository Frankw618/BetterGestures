import CoreGraphics
import Foundation
import os

/// filters trackpad scroll and click events before they reach apps:
///
/// - scroll: swallows scrolls while 3+ fingers are down. with the system's 3-finger gestures off,
///   macos turns three fingers into a scroll; this way the movement is only our gesture.
///   two-finger scrolling and mouse wheels aren't touched.
/// - click: asks `onClick` on every press; if the click was used as a gesture, the press, drags
///   and release are swallowed.
///
/// The event tap's thread owns the scroll tail and captured-button state.
final class InputFilter: @unchecked Sendable {
    private static let log = Logger(subsystem: DebugLogger.subsystem, category: "input")

    struct Options: Sendable, Equatable {
        var blockScroll = false
        var captureClicks = false
    }

    private let fingerState: @Sendable () -> TouchPipeline.FingerState
    private let uptime: @Sendable () -> UInt64
    /// true if the click was used as a gesture; the click is swallowed then.
    private let onClick: @Sendable (UInt64) -> Bool
    private let clickDevices = OSAllocatedUnfairLock(initialState: [UInt64: UInt64]())
    private let options = OSAllocatedUnfairLock(initialState: (value: Options(), ignoredScrollEpoch: Int?.none))
    private var tap: CFMachPort?
    // A replacement Mach port uses the same event thread, including its button and scroll state.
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
    private enum ScrollTail {
        case direct, waitingForMomentum, momentum(lastEvent: UInt64), finished
    }
    private var scrollEpoch: Int?
    private var scrollTail = ScrollTail.direct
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

    init(fingerState: @escaping @Sendable () -> TouchPipeline.FingerState, onClick: @escaping @Sendable (UInt64) -> Bool,
         uptime: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.fingerState = fingerState
        self.onClick = onClick
        self.uptime = uptime
    }

    var isInstalled: Bool {
        guard let tap, CFMachPortIsValid(tap) else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    func setClickDevices(_ senders: [UInt64: UInt64]) {
        clickDevices.withLock { $0 = senders }
    }

    /// with options off events pass through untouched; the tap stays installed.
    func setOptions(_ value: Options) {
        options.withLock { current in
            if value.blockScroll, !current.value.blockScroll {
                let fingers = fingerState()
                // A tail that started while filtering was off belongs to the previous mode.
                current.ignoredScrollEpoch = fingers.maxCount < 3 ? fingers.threeFingerEpoch : nil
            }
            current.value = value
        }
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
        let types: [CGEventType] = [.scrollWheel, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                    .rightMouseDown, .rightMouseUp, .rightMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | CGEventMask(1) << $1.rawValue }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: inputTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        self.tap = tap

        let loop = eventLoop
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [self] in
            discardInterruptedInput()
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
            discardInterruptedInput()
            Self.log.notice("event filter was disabled by the system, turned it back on")
            return false
        case .scrollWheel:
            return shouldDropScroll(event)
        case .leftMouseDown, .rightMouseDown:
            let button: CGMouseButton = type == .leftMouseDown ? .left : .right
            let sender = TrackpadClickSource.sender(of: event)
            let devices = clickDevices.withLock { $0 }
            // A new physical press replaces this sender's previous press even if the device
            // is no longer eligible for recognition after a rescan.
            if let old = capturedButton(button, sender: sender) { swallowedButtons[old] = nil }
            guard sender != 0, let device = devices[sender] else { return false }
            let key = ButtonPress(sender: sender, button: button)
            let swallow = options.withLock({ $0.value.captureClicks })
                && fingerState().counts[device, default: 0] >= 3 && onClick(device)
            if swallow {
                // A disconnected device may never send an up. Keep enough room for all eight
                // devices' two buttons plus their previous generation of outstanding releases.
                if swallowedButtons.count >= 32, let oldest = swallowedButtons
                    .filter({ devices[$0.key.sender] == nil }).min(by: { $0.value.started < $1.value.started }) {
                    swallowedButtons[oldest.key] = nil
                }
                let sources = Set(devices.compactMap { $0.value == device ? $0.key : nil })
                swallowedButtons[key] = CapturedPress(number: event.getIntegerValueField(.mouseEventNumber),
                                                       senders: sources, started: uptime())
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

    private func discardInterruptedInput() {
        // The tap may have missed both a mouse-up and the end of momentum while disabled.
        swallowedButtons.removeAll(keepingCapacity: true)
        scrollEpoch = nil
        scrollTail = .direct
        let fingers = fingerState()
        options.withLock { $0.ignoredScrollEpoch = fingers.maxCount < 3 ? fingers.threeFingerEpoch : nil }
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

    private func shouldDropScroll(_ event: CGEvent) -> Bool {
        // leave mouse wheel (non-continuous) scrolls alone.
        guard event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 else { return false }

        let current = options.withLock { $0 }
        guard current.value.blockScroll else { return false }
        let fingers = fingerState()
        guard let device = fingers.threeFingerDevice, fingers.threeFingerEpoch != current.ignoredScrollEpoch else { return false }
        let sender = TrackpadClickSource.sender(of: event)
        if sender != 0, let knownDevice = clickDevices.withLock({ $0[sender] }), knownDevice != device {
            return false
        }
        let firstScroll = scrollEpoch != fingers.threeFingerEpoch
        if firstScroll {
            scrollEpoch = fingers.threeFingerEpoch
            scrollTail = .direct
        }
        let drop = fingers.liftedAt.map { shouldDropScrollAfterLift(event, lift: $0) } ?? true
        if firstScroll, drop { Self.log.info("blocked a 3+ finger scroll") }
        return drop
    }

    private func shouldDropScrollAfterLift(_ event: CGEvent, lift: UInt64) -> Bool {
        if case .finished = scrollTail { return false }
        let phase = CGScrollPhase(rawValue: UInt32(clamping: event.getIntegerValueField(.scrollWheelEventScrollPhase)))
        let rawMomentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        guard let momentum = CGMomentumScrollPhase(rawValue: UInt32(clamping: rawMomentum)) else { return false }
        // Allow a 150 ms handoff at lift or between momentum updates. Both callbacks stamp receipt
        // on the host clock, so synthetic events with no device timestamp work the same way.
        let time = uptime()
        func near(_ earlier: UInt64) -> Bool { time >= earlier && time - earlier <= 150_000_000 }
        if phase == .began || phase == .mayBegin {
            scrollTail = .finished
            return false
        }
        var attributable = near(lift)
        if case .momentum(let previous) = scrollTail, momentum != .begin {
            attributable = near(previous)
        }
        guard attributable else {
            scrollTail = .finished
            return false
        }
        switch momentum {
        case .begin, .continuous:
            scrollTail = .momentum(lastEvent: time)
        case .end:
            scrollTail = .finished
        case .none:
            guard case .direct = scrollTail else { return false }
            if phase == .cancelled { scrollTail = .finished }
            if phase == .ended { scrollTail = .waitingForMomentum }
        @unknown default:
            return false
        }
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
