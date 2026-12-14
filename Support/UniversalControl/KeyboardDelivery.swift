import Foundation

/// Runs on the helper's existing serial report queue. A single request owns
/// the handoff and its chord. Nothing is left queued after a failure.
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

    func post(key: UInt16, modifiers: UInt8, timestamp: UInt64, target: KeyboardBridge.Target) -> Result {
        guard let chord = VirtualChord(key: key, modifiers: modifiers) else { return .unsupported }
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

        if handoff, let failure = transfer(timestamp: timestamp) { return failure }

        // A focused chord requires both devices to remain remote until delivery.
        let destination: KeyboardBridge.Target = handoff ? .focused : target
        func rejection() -> Result? {
            guard currentUser(), sessionOpen(), destination.accepts(focus()) else { return .targetChanged }
            guard !handoff || permitsHandoff() else { return .handoffFailed }
            guard now() &- timestamp < KeyboardBridge.lifetime else { return .expired }
            guard keyboardReady() else { return .disconnected }
            return nil
        }
        if let failure = rejection() { return failure }
        var cancelled: Result?
        let posted = postChord(chord) {
            cancelled = rejection()
            return cancelled == nil
        }
        return cancelled ?? (posted ? .posted : .disconnected)
    }

    private func transfer(timestamp: UInt64) -> Result? {
        guard currentUser(), sessionOpen(), permitsHandoff(), focus() == .pointer else { return .targetChanged }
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
