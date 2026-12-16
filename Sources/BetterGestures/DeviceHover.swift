import Foundation
import os

/// Universal Control exposes a device boundary, with no coordinates on the
/// other device. Each confirmed crossing gets at most one dwell and one pulse.
final class DeviceHover: Sendable {
    typealias Schedule = @Sendable (DispatchTime, @escaping @Sendable () -> Void) -> Void
    typealias Request = @Sendable (UInt64, @escaping @Sendable () -> Bool, @escaping @Sendable (Bool) -> Void) -> Void

    final class Visit: Sendable {
        fileprivate let finished = DispatchGroup()
        fileprivate let confirmed = OSAllocatedUnfairLock(initialState: false)
        init() { finished.enter() }

        func wait(for context: ActionContext, until deadline: DispatchTime) -> GestureOutcome? {
            let limit = min(deadline, context.recognizedAt + .milliseconds(500))
            if let failure = waitForAction(finished, until: limit, while: context.isCurrent) { return failure }
            return confirmed.withLock { $0 } ? nil : .cancelled
        }
    }

    private struct State {
        var delay: DispatchTimeInterval?
        var previous: DeviceFocus?
        var visit: Visit?
        var submitted: UInt64?

        mutating func end(confirmed: Bool = false) {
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
             DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline, execute: work)
         }) {
        self.read = read
        self.request = request
        self.cancel = cancel
        self.schedule = schedule
    }

    var enabled: Bool { state.withLock { $0.delay != nil } }
    var pending: Visit? { state.withLock { $0.visit } }

    func configure(enabled: Bool, hundredths: Int) {
        let delay: DispatchTimeInterval? = enabled ? .milliseconds(hundredths * 10) : nil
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
            if focus == [.pointer, .keyboard], s.submitted != nil { return (nil, nil) }
            let old = s.submitted
            s.end(confirmed: (previous == .keyboard && focus == []) ||
                  (previous == .pointer && focus == [.pointer, .keyboard]))
            if focus == .keyboard && previous?.contains(.pointer) == true {
                // macOS can return the pointer before it returns typing. The
                // local dwell owns focus. Do not pulse a side button on Mac.
                s.visit = Visit()
                return (old, nil)
            }
            guard previous?.contains(.pointer) == false, focus == .pointer else { return (old, nil) }
            let visit = Visit()
            s.visit = visit
            return (old, (visit, now + delay))
        }
        if let old { cancel(old) }
        if let (visit, deadline) = arrival {
            schedule(deadline) { [weak self] in self?.fire(visit, deadline: deadline) }
        }
    }

    private func fire(_ visit: Visit, deadline: DispatchTime) {
        let timestamp = KeyboardBridge.now
        let submit = state.withLock { s in
            guard s.visit === visit, s.submitted == nil else { return false }
            guard DispatchTime.now() < deadline + .milliseconds(500), read() == .pointer else {
                s.end()
                return false
            }
            s.submitted = timestamp
            return true
        }
        guard submit else { return }
        schedule(.now() + .milliseconds(550)) { [weak self] in
            guard let self else { return }
            let timedOut = state.withLock { s in
                guard s.visit === visit else { return false }
                s.end()
                return true
            }
            if timedOut { cancel(timestamp) }
        }
        request(timestamp, { [weak self] in
            guard let self else { return false }
            return state.withLock { $0.visit === visit } && read() == .pointer
        }, { [weak self] transferred in
            guard let self else { return }
            let current = state.withLock { s in
                guard s.visit === visit else { return false }
                s.end(confirmed: transferred)
                return true
            }
            if current {
                KeyboardConnection.log.info("Hover keyboard transfer confirmed=\(transferred, privacy: .public)")
            }
        })
    }
}
