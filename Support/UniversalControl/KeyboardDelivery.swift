import Foundation
import Synchronization

/// Each crossing can issue one focus request. Newer crossings and cancellations
/// retire older work even while the report queue is waiting on the driver.
final class HoverTransfers: Sendable {
    private let latest = Atomic<UInt64>(0)
    private let cancelledThrough = Atomic<UInt64>(0)

    func begin(_ timestamp: UInt64, now: UInt64) -> Bool {
        guard now &- timestamp < KeyboardBridge.lifetime,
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
        guard transfer(remote: remote, timestamp: timestamp) == nil else { return false }
        let expected: DeviceFocus = remote ? [.pointer, .keyboard] : []
        return currentUser() && focus() == expected && sessionOpen() && permitsHandoff() &&
            now() &- timestamp < KeyboardBridge.lifetime && keyboardReady()
    }

    func post(key: UInt16, modifiers: UInt8, timestamp: UInt64, target: KeyboardBridge.Target) -> Result {
        guard let chord = VirtualChord(key: key, modifiers: modifiers) else { return .unsupported }
        if target == .handoff {
            // A focused shortcut can only transfer to the remote device.
            if let failure = transfer(remote: true, timestamp: timestamp) { return failure }
        } else if let failure = prepare(timestamp: timestamp, handoff: false, accepts: target.accepts) {
            return failure
        }
        if let failure = rejection(timestamp: timestamp, target: target) { return failure }
        var cancelled: Result?
        let posted = postChord(chord) {
            cancelled = rejection(timestamp: timestamp, target: target)
            return cancelled == nil
        }
        return cancelled ?? (posted ? .posted : .disconnected)
    }

    private func prepare(timestamp: UInt64, handoff: Bool, accepts: (DeviceFocus?) -> Bool) -> Result? {
        guard currentUser(), sessionOpen(), accepts(focus()) else { return .targetChanged }
        guard !handoff || permitsHandoff() else { return .handoffFailed }
        guard now() &- timestamp < KeyboardBridge.lifetime else { return .expired }
        guard start() else { return .disconnected }
        while !keyboardReady() || (handoff && !pointerReady()) {
            guard sessionOpen(), accepts(focus()) else { return .targetChanged }
            guard !handoff || permitsHandoff() else { return .handoffFailed }
            let budget = KeyboardBridge.lifetime - (handoff ? Self.minRemaining : 0)
            guard now() &- timestamp < budget else { return .disconnected }
            pause()
        }

        return nil
    }

    private func rejection(timestamp: UInt64, target: KeyboardBridge.Target) -> Result? {
        // Both devices must remain remote after a handoff.
        let destination: KeyboardBridge.Target = target == .handoff ? .focused : target
        guard currentUser(), destination.accepts(focus()), sessionOpen() else { return .targetChanged }
        guard target != .handoff || permitsHandoff() else { return .handoffFailed }
        guard now() &- timestamp < KeyboardBridge.lifetime else { return .expired }
        guard keyboardReady() else { return .disconnected }
        return nil
    }

    private func transfer(remote: Bool, timestamp: UInt64) -> Result? {
        // Only the keyboard may cross. The pointer must already be on the
        // requested device and stay there through the complete transfer.
        let initial: DeviceFocus = remote ? .pointer : .keyboard
        if let failure = prepare(timestamp: timestamp, handoff: true, accepts: { $0 == initial }) { return failure }
        guard currentUser(), focus() == initial, sessionOpen(), permitsHandoff() else { return .targetChanged }
        let began = now()
        guard began &- timestamp < KeyboardBridge.lifetime - Self.minRemaining else { return .expired }
        guard requestFocus() else { return .handoffFailed }
        var since: UInt64?
        while true {
            guard sessionOpen(), permitsHandoff() else { return .targetChanged }
            guard keyboardReady(), pointerReady() else { return .disconnected }
            guard let state = focus(), state.contains(.pointer) == remote else { return .targetChanged }
            let time = now()
            guard time &- timestamp < KeyboardBridge.lifetime else { return .expired }
            if let since {
                guard state.contains(.keyboard) == remote else { return .targetChanged }
                if time &- since >= Self.settle { return nil }
            } else {
                guard time &- began < Self.focusWait else { return .handoffFailed }
                if state.contains(.keyboard) == remote { since = time }
            }
            pause()
        }
    }
}
