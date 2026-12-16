import Foundation
import Synchronization

/// Each crossing can issue one focus request. Newer crossings and cancellations
/// retire older work even while the report queue is waiting on the driver.
final class HoverTransfers: Sendable {
    private let latest = Atomic<UInt64>(0)
    private let cancelledThrough = Atomic<UInt64>(0)

    func begin(_ timestamp: UInt64, now: UInt64) -> Bool {
        guard KeyboardBridge.isFresh(timestamp, at: now),
              latest.max(timestamp, ordering: .acquiringAndReleasing).oldValue < timestamp else { return false }
        return current(timestamp)
    }

    func current(_ timestamp: UInt64) -> Bool {
        latest.load(ordering: .acquiring) == timestamp && cancelledThrough.load(ordering: .acquiring) < timestamp
    }

    func cancel(through timestamp: UInt64) {
        _ = cancelledThrough.max(timestamp, ordering: .releasing)
    }
}

/// Hover and shortcuts share the serial report queue. A later key cannot
/// overtake a handoff while the keyboard is settling on either device.
struct KeyboardDelivery {
    typealias Result = KeyboardBridge.Result

    let currentUser: () -> Bool
    let sessionOpen: () -> Bool
    let permitsHandoff: () -> Bool
    let focus: () -> DeviceFocus?
    let start: () -> Bool
    let keyboardReady: () -> Bool
    let pointerReady: () -> Bool
    let requestFocus: () -> Bool
    let postChord: (VirtualChord, _ afterFn: () -> Bool) -> Bool
    var now: () -> UInt64 = { KeyboardBridge.now }
    var pause: () -> Void = { Thread.sleep(forTimeInterval: 0.004) }

    // On this iPad a change in inputstate preceded keyboard report reset.
    // Keep the original lifetime across both transfer and settling.
    static let settle: UInt64 = 180_000_000
    private static let focusWait: UInt64 = 180_000_000
    private static let minRemaining = settle + 20_000_000

    /// Transfer focus without generating a key or modifier report.
    func focusPointer(remote: Bool, timestamp: UInt64) -> Bool {
        let handoff = DeviceFocus.Handoff(remote: remote)
        guard transfer(handoff, timestamp: timestamp) == nil else { return false }
        return rejection(timestamp: timestamp, handoff: true, accepts: { $0 == handoff.destination }) == nil
    }

    func post(key: UInt16, modifiers: UInt8, timestamp: UInt64, target: KeyboardBridge.Target) -> Result {
        guard let chord = VirtualChord(key: key, modifiers: modifiers) else { return .unsupported }
        if target == .handoff {
            // A focused shortcut can only transfer to the remote device.
            if let failure = transfer(.init(remote: true), timestamp: timestamp) { return failure }
        } else if let failure = prepare(timestamp: timestamp, handoff: false, accepts: target.accepts) {
            return failure
        }
        let destination: KeyboardBridge.Target = target == .handoff ? .focused : target
        func validate() -> Result? {
            rejection(timestamp: timestamp, handoff: target == .handoff, accepts: destination.accepts)
        }
        if let failure = validate() { return failure }
        var cancelled: Result?
        let posted = postChord(chord) {
            cancelled = validate()
            return cancelled == nil
        }
        return cancelled ?? (posted ? .posted : .disconnected)
    }

    private func prepare(timestamp: UInt64, handoff: Bool, accepts: (DeviceFocus?) -> Bool) -> Result? {
        if let failure = rejection(timestamp: timestamp, handoff: handoff, needsReady: false, accepts: accepts) {
            return failure
        }
        guard start() else { return .disconnected }
        while !keyboardReady() || (handoff && !pointerReady()) {
            guard sessionOpen(), accepts(focus()) else { return .targetChanged }
            guard !handoff || permitsHandoff() else { return .handoffFailed }
            guard KeyboardBridge.isFresh(timestamp, at: now(), reserving: handoff ? Self.minRemaining : 0)
            else { return .disconnected }
            pause()
        }

        return nil
    }

    private func rejection(timestamp: UInt64, handoff: Bool, needsReady: Bool = true,
                           accepts: (DeviceFocus?) -> Bool) -> Result? {
        guard currentUser(), accepts(focus()), sessionOpen() else { return .targetChanged }
        guard !handoff || permitsHandoff() else { return .handoffFailed }
        guard KeyboardBridge.isFresh(timestamp, at: now()) else { return .expired }
        guard !needsReady || keyboardReady() else { return .disconnected }
        return nil
    }

    private func transfer(_ handoff: DeviceFocus.Handoff, timestamp: UInt64) -> Result? {
        // Only the keyboard may cross. The pointer must already be on the
        // requested device and stay there through the complete transfer.
        let initial = handoff.split
        if let failure = prepare(timestamp: timestamp, handoff: true, accepts: { $0 == initial }) { return failure }
        guard currentUser(), focus() == initial, sessionOpen(), permitsHandoff() else { return .targetChanged }
        let began = now()
        guard KeyboardBridge.isFresh(timestamp, at: began, reserving: Self.minRemaining) else { return .expired }
        guard requestFocus() else { return .handoffFailed }
        var since: UInt64?
        while true {
            guard sessionOpen(), permitsHandoff() else { return .targetChanged }
            guard keyboardReady(), pointerReady() else { return .disconnected }
            guard let state = focus(), state.pointerIsRemote == handoff.remote else { return .targetChanged }
            let time = now()
            guard KeyboardBridge.isFresh(timestamp, at: time) else { return .expired }
            if let since {
                guard state == handoff.destination else { return .targetChanged }
                if time &- since >= Self.settle { return nil }
            } else {
                guard time &- began < Self.focusWait else { return .handoffFailed }
                if state == handoff.destination { since = time }
            }
            pause()
        }
    }
}
