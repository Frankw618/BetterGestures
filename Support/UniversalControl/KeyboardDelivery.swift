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
/// overtake a handoff while the remote keyboard is settling.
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
    func focusPointer(timestamp: UInt64) -> Bool {
        prepare(timestamp: timestamp, target: .handoff) == nil &&
            rejection(timestamp: timestamp, target: .handoff) == nil
    }

    func post(key: UInt16, modifiers: UInt8, timestamp: UInt64, target: KeyboardBridge.Target) -> Result {
        guard let chord = VirtualChord(key: key, modifiers: modifiers) else { return .unsupported }
        if let failure = prepare(timestamp: timestamp, target: target) { return failure }
        if let failure = rejection(timestamp: timestamp, target: target) { return failure }
        var cancelled: Result?
        let posted = postChord(chord) {
            cancelled = rejection(timestamp: timestamp, target: target)
            return cancelled == nil
        }
        return cancelled ?? (posted ? .posted : .disconnected)
    }

    private func prepare(timestamp: UInt64, target: KeyboardBridge.Target) -> Result? {
        let handoff = target == .handoff
        guard currentUser(), sessionOpen(), target.accepts(focus()) else { return .targetChanged }
        guard !handoff || permitsHandoff() else { return .handoffFailed }
        guard now() &- timestamp < KeyboardBridge.lifetime else { return .expired }
        guard start() else { return .disconnected }
        while !keyboardReady() || (handoff && !pointerReady()) {
            guard sessionOpen(), target.accepts(focus()) else { return .targetChanged }
            guard !handoff || permitsHandoff() else { return .handoffFailed }
            let budget = KeyboardBridge.lifetime - (handoff ? Self.minRemaining : 0)
            guard now() &- timestamp < budget else { return .disconnected }
            pause()
        }

        return handoff ? transfer(timestamp: timestamp) : nil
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

    private func transfer(timestamp: UInt64) -> Result? {
        guard currentUser(), focus() == .pointer, sessionOpen(), permitsHandoff() else { return .targetChanged }
        let began = now()
        guard began &- timestamp < KeyboardBridge.lifetime - Self.minRemaining else { return .expired }
        guard requestFocus() else { return .handoffFailed }
        var since: UInt64?
        while true {
            guard sessionOpen(), permitsHandoff() else { return .targetChanged }
            guard keyboardReady(), pointerReady() else { return .disconnected }
            guard let state = focus(), state.contains(.pointer) else { return .targetChanged }
            let time = now()
            guard time &- timestamp < KeyboardBridge.lifetime else { return .expired }
            if let since {
                guard state.contains(.keyboard) else { return .targetChanged }
                if time &- since >= Self.settle { return nil }
            } else {
                guard time &- began < Self.focusWait else { return .handoffFailed }
                if state.contains(.keyboard) { since = time }
            }
            pause()
        }
    }
}
