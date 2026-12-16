import CoreGraphics
import Foundation

/// Ownership of native left-button sequences, confined to the Quartz event thread. It decides
/// which input can settle or restart a drag; the event tap performs every hardware query and post.
struct DragOwnership {
    typealias Devices = (map: [UInt64: UInt64], generation: UInt64)

    struct Native {
        let press: TrackpadPress
        let sender: UInt64
        let number: Int64
        let aliases: Set<UInt64>
        let downTime: UInt64
        let revision: UInt64
        var sawDrag = false

        func stillAttributed(in devices: Devices) -> Bool {
            devices.generation == press.generation && devices.map[sender] == press.device
        }
    }

    struct Submission {
        let drag: Native
        let tag: Int64
        let event: CGEvent  // Reserved payload. Only InputFilter may deliver it.
        let postedAt: TimeInterval

        enum Edge { case unrelated, nextDown, throughUp, conflictingDrag }

        func classify(_ type: CGEventType, sender: UInt64, number: Int64, timestamp: UInt64) -> Edge {
            guard timestamp >= drag.downTime else { return .unrelated }
            let sameSource = drag.aliases.contains(sender)
            switch type {
            case .leftMouseDown:
                if sameSource, number == drag.number, timestamp == drag.downTime { return .unrelated }
                return .nextDown
            case .leftMouseUp:
                return (sameSource || sender == 0) && (number == 0 || number == drag.number) ? .throughUp : .unrelated
            case .leftMouseDragged:
                return sameSource && (number == 0 || number == drag.number) ? .unrelated : .conflictingDrag
            default: return .unrelated
            }
        }
    }

    struct Tail {
        var press: TrackpadPress
        let number: Int64
        let senders: Set<UInt64>
        let timestamp: UInt64
        let revision: UInt64
        var lastLocation: CGPoint
        var lastMotionTime: UInt64

        /// Without an event number, an up requires both a known sender
        /// alias and its current assignment to this generation of the pad.
        func ownsUnnumberedUp(sender: UInt64, devices: Devices) -> Bool {
            sender != 0 && senders.contains(sender) &&
                devices.generation == press.generation && devices.map[sender] == press.device
        }

        func permitsRestart(revision current: UInt64?, devices: Devices, sender: UInt64? = nil) -> Bool {
            guard revision == current, devices.generation == press.generation else { return false }
            if let sender { return devices.map[sender] == press.device }
            return senders.contains { devices.map[$0] == press.device }
        }
    }

    enum TailRoute {
        case unrelated
        case replaced(TrackpadPress)  // retire the old observation, then process the new native input
        case ended(TrackpadPress)     // consume the natural up for the already released press
        case suppress
        case canResume(Tail)          // includes the last *prior* valid point for the new down
    }

    private enum Phase { case idle, tracking(Native), submitted(Submission) }
    private var phase: Phase = .idle
    private var tails: [Tail] = []
    private var restartable: TrackpadPress?
    private var observedLeftSender: UInt64?
    private(set) var blockedUntilRelease = false

    var isIdle: Bool { if case .idle = phase { tails.isEmpty } else { false } }
    var hasTails: Bool { !tails.isEmpty }
    var pending: Submission? { if case .submitted(let pending) = phase { pending } else { nil } }

    mutating func track(_ drag: Native) {
        guard !blockedUntilRelease, pending == nil else { return }
        phase = .tracking(drag)
    }

    func candidate(for press: TrackpadPress) -> Native? {
        guard case .tracking(let drag) = phase, drag.press == press, drag.sawDrag, !blockedUntilRelease else { return nil }
        return drag
    }

    mutating func submit(_ drag: Native, up: CGEvent, tag: Int64, at time: TimeInterval) {
        phase = .submitted(Submission(drag: drag, tag: tag, event: up, postedAt: time))
    }

    mutating func routingPolicyChanged(leftAlreadyHeld: Bool, observationInterrupted: Bool = false) {
        if observationInterrupted { phase = .idle }
        else { cancelCandidate() } // a settings change cannot settle an event already posted into HID
        restartable = nil
        observedLeftSender = nil
        blockedUntilRelease = leftAlreadyHeld
    }

    mutating func generatedDown(strictEnabled: Bool) {
        restartable = nil
        cancelCandidate()
        if strictEnabled { blockedUntilRelease = true }
    }

    mutating func observeUnclaimed(_ type: CGEventType) {
        if type == .leftMouseDown || type == .rightMouseDown || type == .leftMouseDragged { restartable = nil }
    }

    mutating func allButtonsUp() {
        blockedUntilRelease = false
        observedLeftSender = nil
    }

    private mutating func cancelCandidate() {
        if case .tracking = phase { phase = .idle }
    }

    mutating func observeNative(_ type: CGEventType, sender: UInt64, number: Int64, timestamp: UInt64,
                                devices: Devices, isSystem: () -> Bool, leftDown: () -> Bool) {
        let device = devices.map[sender]
        let native: Native? = if case .tracking(let drag) = phase { drag } else { nil }
        if let drag = native, drag.aliases.contains(sender) || sender == 0 {
            if timestamp < drag.downTime { return }
            if type == .leftMouseUp, number > 0, number != drag.number { return }
        }
        switch type {
        case .leftMouseDown:
            if let old = observedLeftSender, old != sender, device == nil || devices.map[old] != device {
                blockedUntilRelease = true
            }
            observedLeftSender = sender
            let attributable = sender != 0 && device != nil && isSystem()
            if !attributable {
                cancelCandidate()
                blockedUntilRelease = true
            } else if let drag = native, drag.number != number || drag.press.device != device {
                cancelCandidate()
            }
        case .leftMouseDragged:
            guard var drag = native else {
                if observedLeftSender == nil { observedLeftSender = sender }
                if device == nil { blockedUntilRelease = true }
                return
            }
            guard drag.number == number, drag.press.device == device, drag.aliases.contains(sender),
                  timestamp >= drag.downTime, isSystem() else {
                cancelCandidate()
                if drag.press.device != device { blockedUntilRelease = true }
                return
            }
            if !drag.sawDrag { drag.sawDrag = true; phase = .tracking(drag) }
        case .leftMouseUp:
            if let drag = native, number == drag.number || sender == 0 || drag.press.device == device { cancelCandidate() }
            if !leftDown() || (!blockedUntilRelease && observedLeftSender == sender) { allButtonsUp() }
        default: break
        }
    }

    func stillOwes(_ submission: Submission, currentPress: TrackpadPress?, devices: Devices) -> Bool {
        let drag = submission.drag
        guard currentPress == drag.press else { return false }
        return !drag.aliases.contains { devices.map[$0].map { $0 != drag.press.device } ?? false }
    }

    mutating func discardSubmission() {
        if case .submitted = phase { phase = .idle }
    }

    /// Return whether this settled up may authorize a subsequent drag. A valid but late or
    /// disabled-policy up still balances the existing down and still owns its native tail.
    mutating func settle(_ submission: Submission, at time: TimeInterval, location: CGPoint, timestamp: UInt64,
                         eligibleRevision: UInt64?, devices: Devices) -> Bool {
        let drag = submission.drag
        let resume = time - submission.postedAt <= 0.250 && !blockedUntilRelease &&
            drag.revision == eligibleRevision && drag.stillAttributed(in: devices)
        phase = .idle
        observedLeftSender = nil
        remember(Tail(press: drag.press, number: drag.number, senders: drag.aliases, timestamp: drag.downTime,
                      revision: drag.revision, lastLocation: location, lastMotionTime: timestamp))
        restartable = resume ? drag.press : nil
        return resume
    }

    private mutating func remember(_ tail: Tail) {
        tails.append(tail)
        if tails.count > 8 { tails.removeFirst() }
    }

    mutating func routeTail(_ type: CGEventType, sender: UInt64, number: Int64, timestamp: UInt64,
                            devices: Devices, isSystem: () -> Bool, location: () -> CGPoint) -> TailRoute {
        // A posted up can be acknowledged just before the unnumbered
        // native up. Only an uninterrupted, attributable tail qualifies.
        // New input, reassignment or any observation gap ends this proof.
        if number == 0, type == .leftMouseUp, let restartable,
           let index = tails.firstIndex(where: { $0.press == restartable }),
           tails[index].ownsUnnumberedUp(sender: sender, devices: devices), isSystem() {
            if timestamp < tails[index].timestamp { return .suppress }
            tails.remove(at: index)
            self.restartable = nil
            return .ended(restartable)
        }
        guard number > 0, sender != 0, let index = tails.firstIndex(where: {
            $0.number == number && $0.senders.contains(sender) && timestamp >= $0.timestamp
        }) else { return .unrelated }
        let tail = tails[index]
        let reused = devices.map[sender].map { $0 != tail.press.device || devices.generation != tail.press.generation } ?? false
        if type == .leftMouseDown || reused {
            tails.remove(at: index)
            restartable = nil
            return .replaced(tail.press)
        }
        guard isSystem() else { return .unrelated }
        if type == .leftMouseUp {
            tails.remove(at: index)
            if restartable == tail.press { restartable = nil }
            return .ended(tail.press)
        }
        guard timestamp >= tail.lastMotionTime else { return .suppress }
        let point = location()
        guard point.x.isFinite, point.y.isFinite else { return .suppress }
        tails[index].lastLocation = point
        tails[index].lastMotionTime = timestamp
        guard type == .leftMouseDragged, restartable == tail.press, case .idle = phase,
              !blockedUntilRelease, observedLeftSender == nil else { return .suppress }
        return .canResume(tail)
    }

    mutating func claimTail(_ press: TrackpadPress) -> Tail? {
        guard restartable == press, let index = tails.firstIndex(where: { $0.press == press }) else { return nil }
        restartable = nil
        return tails.remove(at: index)
    }

    mutating func abandonRestart() { restartable = nil }

    mutating func endRedrag(_ tail: Tail, press: TrackpadPress, preserveTail: Bool, mayResume: Bool,
                            eligibleRevision: UInt64?, devices: Devices) -> Bool {
        var next = tail
        next.press = press
        let resume = mayResume && !blockedUntilRelease && next.permitsRestart(revision: eligibleRevision, devices: devices)
        if preserveTail { remember(next) }
        restartable = resume ? press : nil
        return resume
    }
}
