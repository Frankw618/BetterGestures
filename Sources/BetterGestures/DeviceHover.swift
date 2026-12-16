import Foundation
import os

/// Universal Control exposes a device boundary, with no coordinates on the
/// other device. Each confirmed crossing gets at most one dwell and one pulse.
final class DeviceHover: Sendable {
    typealias Schedule = @Sendable (DispatchTime, @escaping @Sendable (DispatchTime) -> Void) -> Void
    typealias Request = @Sendable (Bool, UInt64, @escaping @Sendable () -> Bool, @escaping @Sendable (Bool) -> Void) -> Void

    final class Visit: Sendable {
        fileprivate let finished = DispatchGroup()
        fileprivate let confirmed = OSAllocatedUnfairLock(initialState: false)
        let remote: Bool
        var split: DeviceFocus { remote ? .pointer : .keyboard }
        var destination: DeviceFocus { remote ? [.keyboard, .pointer] : [] }

        init(remote: Bool) {
            self.remote = remote
            finished.enter()
        }

        func wait(for context: ActionContext, until deadline: DispatchTime) -> GestureOutcome? {
            let limit = min(deadline, context.recognizedAt + .milliseconds(500))
            if let failure = waitForAction(finished, until: limit, while: context.isCurrent) { return failure }
            return confirmed.withLock { $0 } ? nil : .cancelled
        }
    }

    private struct State {
        var dwell = PointerDwell<Bool>()
        var delay: DispatchTimeInterval?
        var previous: DeviceFocus?
        var visit: Visit?
        var submitted: UInt64?

        mutating func end(confirmed: Bool = false) {
            dwell.cancel()
            visit?.confirmed.withLock { $0 = confirmed }
            visit?.finished.leave()
            visit = nil
            submitted = nil
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let read: @Sendable () -> DeviceFocus?
    private let request: Request
    private let cancel: @Sendable (UInt64) -> Void
    private let schedule: Schedule

    init(read: @escaping @Sendable () -> DeviceFocus?, request: @escaping Request,
         cancel: @escaping @Sendable (UInt64) -> Void,
         schedule: @escaping Schedule = { deadline, work in
             DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline) { work(.now()) }
         }) {
        self.read = read
        self.request = request
        self.cancel = cancel
        self.schedule = schedule
    }

    var enabled: Bool { state.withLock { $0.delay != nil } }
    var pending: Visit? { state.withLock { $0.visit } }
    var returningToMac: Bool { state.withLock { $0.visit?.remote == false && $0.submitted != nil } }

    func configure(enabled: Bool, delay interval: DispatchTimeInterval) {
        let delay: DispatchTimeInterval? = enabled ? interval : nil
        let old = state.withLock { s -> UInt64? in
            guard s.delay != delay else { return nil }
            let old = s.submitted
            s.end()
            s.delay = delay
            // Re-enabling while already away must never create a fresh press.
            s.previous = enabled ? read() : nil
            return old
        }
        if let old { cancel(old) }
    }

    /// Runs in notification order. A change in keyboard ownership alone is
    /// never a new arrival. Unknown ownership breaks continuity.
    func observe(_ focus: DeviceFocus?, at now: DispatchTime = .now()) {
        let (old, arrival) = state.withLock { s -> (UInt64?, (Visit, DispatchTime)?) in
            guard let delay = s.delay, focus != s.previous else { return (nil, nil) }
            let previous = s.previous
            s.previous = focus
            if let visit = s.visit, focus == visit.destination, s.submitted != nil { return (nil, nil) }
            let old = s.submitted
            s.end(confirmed: focus != nil && focus == s.visit?.destination)
            guard let previous, let focus, focus == .pointer || focus == .keyboard,
                  previous.contains(.pointer) != focus.contains(.pointer) else { return (old, nil) }
            let remote = focus.contains(.pointer)
            guard let due = s.dwell.move(to: remote, at: now, delay: delay) else { return (old, nil) }
            let visit = Visit(remote: remote)
            s.visit = visit
            return (old, (visit, due))
        }
        if let old { cancel(old) }
        if let (visit, deadline) = arrival {
            arm(visit, at: deadline)
        }
    }

    private func arm(_ visit: Visit, at deadline: DispatchTime) {
        schedule(deadline) { [weak self] now in self?.fire(visit, deadline: deadline, now: now) }
    }

    private func fire(_ visit: Visit, deadline: DispatchTime, now: DispatchTime) {
        let timestamp = KeyboardBridge.now
        let wake = state.withLock { s -> PointerDwell<Bool>.Wake in
            guard s.visit === visit, s.submitted == nil else { return .idle }
            let result = s.dwell.wake(at: now)
            guard case .focus = result else { return result }
            let live = read()
            guard now < deadline + .milliseconds(500), live == visit.split else {
                s.end(confirmed: live == visit.destination)
                return .idle
            }
            s.submitted = timestamp
            return result
        }
        switch wake {
        case .idle: return
        case .wait(let due): arm(visit, at: due); return
        case .focus: break
        }
        schedule(.now() + .milliseconds(550)) { [weak self] _ in
            guard let self else { return }
            let timedOut = state.withLock { s in
                guard s.visit === visit else { return false }
                s.end()
                return true
            }
            if timedOut { cancel(timestamp) }
        }
        request(visit.remote, timestamp, { [weak self] in
            guard let self else { return false }
            return state.withLock { $0.visit === visit } && read() == visit.split
        }, { [weak self] transferred in
            guard let self else { return }
            let current = state.withLock { s in
                guard s.visit === visit else { return false }
                s.end(confirmed: transferred)
                return true
            }
            if current {
                KeyboardConnection.log.info("Hover keyboard transfer remote=\(visit.remote, privacy: .public) confirmed=\(transferred, privacy: .public)")
            }
        })
    }
}
