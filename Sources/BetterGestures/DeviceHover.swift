import Foundation
import GestureCore
import IOKit
import os

/// Universal Control exposes a device boundary, with no coordinates on the
/// other device. Trackpad displacement restarts the dwell on either side.
/// Each confirmed crossing can submit at most one pulse.
final class DeviceHover: Sendable {
    typealias Schedule = @Sendable (DispatchTime, @escaping @Sendable (DispatchTime) -> Void) -> Void
    typealias Request = @Sendable (Bool, UInt64, @escaping @Sendable () -> Bool, @escaping @Sendable (Bool) -> Void) -> Void

    final class Visit: Sendable {
        typealias Stamp = CloseWindowEnvironment.InputStamp

        /// A real mouse can also have a button 8. Only one complete pair
        /// from the return request's virtual pointer may explain an extra
        /// otherMouseDown between window capture and dispatch.
        private enum Button {
            case none, down(UInt64, Stamp), up(UInt64, Stamp, submitted: UInt64), invalid
        }
        private let button = OSAllocatedUnfairLock(initialState: Button.none)
        fileprivate let finished = DispatchGroup()
        fileprivate let confirmed = OSAllocatedUnfairLock(initialState: false)
        let handoff: DeviceFocus.Handoff
        let entered: DispatchTime
        var remote: Bool { handoff.remote }

        init(_ handoff: DeviceFocus.Handoff, entered: DispatchTime) {
            self.handoff = handoff
            self.entered = entered
            finished.enter()
        }

        func wait(for context: ActionContext, until deadline: DispatchTime) -> GestureOutcome? {
            let limit = min(deadline, context.recognizedAt + KeyboardBridge.lifetimeInterval)
            if let failure = waitForAction(finished, until: limit, while: context.isCurrent) { return failure }
            return confirmed.withLock { $0 } ? nil : .cancelled
        }

        fileprivate func recordButton(isDown: Bool, stamp: Stamp, sender: UInt64, submitted: UInt64) -> Bool {
            button.withLock { state in
                switch (state, isDown) {
                case (.none, true) where sender != 0: state = .down(sender, stamp)
                case (.down(sender, stamp), false): state = .up(sender, stamp, submitted: submitted)
                default: state = .invalid; return false
                }
                return true
            }
        }

        func completedDeviceInput(_ initial: Stamp) -> Stamp {
            completedDeviceInput(initial, current: CloseWindowEnvironment.inputStamp, isVirtual: Self.isVirtualPointer)
        }

        func completedDeviceInput(_ initial: Stamp, current: () -> Stamp, isVirtual: (UInt64) -> Bool) -> Stamp {
            guard let pair = verifiedButton(since: initial, isVirtual: isVirtual),
                  current() == pair.stamp else { return initial }
            return pair.stamp
        }

        fileprivate func verifiedButton(since initial: Stamp, isVirtual: (UInt64) -> Bool)
            -> (stamp: Stamp, submitted: UInt64)? {
            guard !remote, confirmed.withLock({ $0 }),
                  case .up(let sender, let edge, let submitted) = button.withLock({ $0 }),
                  edge.leftDown == initial.leftDown, edge.rightDown == initial.rightDown,
                  edge.keyDown == initial.keyDown, edge.otherDown == initial.otherDown &+ 1,
                  isVirtual(sender) else { return nil }
            return (edge, submitted)
        }

        /// Only background workers look up this one device, after settlement
        /// and outside both locks. Its HID interface and event service expose
        /// the same DriverKit serial as the virtual pointing device.
        fileprivate static func isVirtualPointer(_ sender: UInt64) -> Bool {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(sender))
            guard service != 0 else { return false }
            defer { IOObjectRelease(service) }
            let serial = IORegistryEntryCreateCFProperty(service, "SerialNumber" as CFString,
                                                         kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            return serial == "pqrs.org:Karabiner-DriverKit-VirtualHIDPointing"
        }
    }

    private struct State {
        var dwell = PointerDwell<Bool>()
        var delay: DispatchTimeInterval?
        var previous: DeviceFocus?
        var visit: Visit?
        weak var returned: Visit?
        var submitted: UInt64?
        var claimed = false
        var physicalMotion: DispatchTime?

        mutating func end(confirmed: Bool = false) {
            dwell.cancel()
            // Keep the completed identity through a late keyboard-followed
            // notification. Another crossing or device reset revokes it.
            if !confirmed { returned = nil }
            else if claimed, visit?.remote == false { returned = visit }
            visit?.confirmed.withLock { $0 = confirmed }
            visit?.finished.leave()
            visit = nil
            submitted = nil
            claimed = false
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    let motion = PointerMotion()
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
    var returningToMac: Bool { state.withLock { $0.visit?.remote == false && $0.claimed } }

    @discardableResult
    func returnButton(isDown: Bool, stamp: Visit.Stamp, sender: UInt64) -> Visit? {
        state.withLock { s in
            guard s.claimed, let submitted = s.submitted, let visit = s.visit, !visit.remote,
                  visit.recordButton(isDown: isDown, stamp: stamp, sender: sender, submitted: submitted)
            else { return nil }
            return visit
        }
    }

    /// The helper settles independently of AppKit. Subscribe without
    /// occupying either the hover worker or the keyboard sender.
    func confirmReturn(_ visit: Visit, since initial: Visit.Stamp,
                       current: @escaping @Sendable () -> Visit.Stamp = CloseWindowEnvironment.inputStamp,
                       isVirtual: @escaping @Sendable (UInt64) -> Bool = Visit.isVirtualPointer,
                       now: @escaping @Sendable () -> UInt64 = { KeyboardBridge.now },
                       completion: @escaping @MainActor @Sendable (Visit.Stamp?) -> Void) {
        visit.finished.notify(queue: .global(qos: .userInitiated)) { [weak self] in
            let pair = visit.verifiedButton(since: initial, isVirtual: isVirtual)
            DispatchQueue.main.async { [weak self] in
                guard let self, let pair, KeyboardBridge.isFresh(pair.submitted, at: now()),
                      current() == pair.stamp, self.read() == visit.handoff.destination,
                      self.state.withLock({ $0.returned === visit }) else { completion(nil); return }
                completion(pair.stamp)
            }
        }
    }

    /// Sample policy and the matching wait together. A crossing on the other
    /// device must never be allowed to release this shortcut.
    func routing(for focus: DeviceFocus) -> (enabled: Bool, wait: Visit?) {
        state.withLock { s in
            (s.delay != nil, s.visit?.remote == focus.pointerIsRemote ? s.visit : nil)
        }
    }

    func configure(enabled: Bool, delay interval: DispatchTimeInterval) {
        let delay: DispatchTimeInterval? = enabled ? interval : nil
        let old = state.withLock { s -> UInt64? in
            guard s.delay != delay else { return nil }
            let old = s.submitted
            s.end()
            motion.configure(enabled: enabled)
            s.physicalMotion = nil
            s.delay = delay
            // Re-enabling while already away must never create a fresh press.
            s.previous = enabled ? read() : nil
            return old
        }
        if let old { cancel(old) }
    }

    func resetTracking() {
        let old = state.withLock { s in
            let old = s.submitted
            s.end()
            s.physicalMotion = nil
            motion.reset()
            return old
        }
        if let old { cancel(old) }
    }

    /// Called directly from the existing ordered input stream. No window
    /// query, timer creation or XPC wait is needed for ordinary movement.
    func track(_ frame: TouchFrame, at now: @autoclosure () -> DispatchTime = .now()) {
        switch motion.activity(in: frame) {
        case .pointer: physicalPointerMoved(at: now())
        case .gesture:
            // Never authorize a crossing from a swipe or scroll. Only
            // postpone a pending pulse so it cannot overlap the gesture.
            if pending != nil { pointerMoved(at: now()) }
        case nil: break
        }
    }

    func physicalPointerMoved(at now: DispatchTime) {
        pointerMoved(at: now, physical: true)
    }

    func pointerMoved(at now: DispatchTime, physical: Bool = false) {
        let (obsolete, restart) = state.withLock { s -> (UInt64?, (Visit, DispatchTime)?) in
            guard s.delay != nil else { return (nil, nil) }
            if let latest = motion.latest, now < latest { return (nil, nil) }
            if physical { s.physicalMotion = max(now, s.physicalMotion ?? now) }
            motion.record(at: now)
            guard let visit = s.visit, let stamp = s.submitted, s.previous == visit.handoff.split,
                  let delay = s.delay, now >= visit.entered else { return (nil, nil) }
            // Once handed to the helper, cancellation can still prevent a
            // pending pulse. Never risk a second down for the same crossing.
            if s.claimed {
                s.end()
                return (stamp, nil)
            }
            // Still waiting for XPC preparation. No input has escaped.
            s.submitted = nil
            s.dwell.cancel()
            let due = s.dwell.move(to: visit.remote, at: now, delay: delay)
            return (stamp, due.map { (visit, $0) })
        }
        if let obsolete { cancel(obsolete) }
        if let (visit, deadline) = restart { arm(visit, at: deadline) }
    }

    /// Runs in notification order. A change in keyboard ownership alone is
    /// never a new arrival. Unknown ownership breaks continuity.
    func observe(_ focus: DeviceFocus?, at now: DispatchTime = .now()) {
        let (old, arrival) = state.withLock { s -> (UInt64?, (Visit, DispatchTime)?) in
            guard let delay = s.delay, focus != s.previous else { return (nil, nil) }
            let change = DeviceFocus.Change(previous: s.previous, current: focus)
            s.previous = focus
            // An old pad movement cannot authorize a later crossing from
            // an external device that did not supply any motion samples.
            if focus == nil || (change.crossed && focus?.pointerIsRemote == false) { s.physicalMotion = nil }
            if change.keyboardFollowed && s.submitted != nil { return (nil, nil) }
            let old = s.submitted
            s.end(confirmed: change.keyboardFollowed)
            guard change.crossed, let handoff = focus?.handoff,
                  let due = s.dwell.move(to: handoff.remote, at: now, delay: delay) else { return (old, nil) }
            let visit = Visit(handoff, entered: now)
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
        let live = read()
        let (wake, idle) = state.withLock { s -> (PointerDwell<Bool>.Wake, TimeInterval) in
            guard s.visit === visit, s.submitted == nil else { return (.idle, 0) }
            let result = s.dwell.wake(at: now, lastMotion: motion.latest)
            guard case .focus = result else { return (result, 0) }
            guard now < deadline + KeyboardBridge.lifetimeInterval, live == visit.handoff.split else {
                s.end(confirmed: live == visit.handoff.destination)
                return (.idle, 0)
            }
            // Mouse events can disappear beyond the Mac edge. Only an
            // observed physical source can establish that remote motion
            // stopped. Allow for the OS notification trailing the last frame.
            if visit.remote && (s.physicalMotion.map { $0 + .milliseconds(100) >= visit.entered } != true) {
                s.end()
                return (.idle, 0)
            }
            s.submitted = timestamp
            return (result, s.dwell.elapsed(at: now) ?? 0)
        }
        switch wake {
        case .idle: return
        case .wait(let due): arm(visit, at: due); return
        case .focus: break
        }
        schedule(.now() + KeyboardBridge.lifetimeInterval + .milliseconds(50)) { [weak self] _ in
            guard let self else { return }
            let timedOut = state.withLock { s in
                guard s.visit === visit, s.submitted == timestamp else { return false }
                s.end()
                return true
            }
            if timedOut { cancel(timestamp) }
        }
        request(visit.remote, timestamp, { [weak self] in
            guard let self, read() == visit.handoff.split else { return false }
            return state.withLock { s in
                // Motion and submission share the same lock. A new movement
                // before this point has already retired this timestamp.
                guard s.visit === visit, s.submitted == timestamp else { return false }
                s.claimed = true
                return true
            }
        }, { [weak self] transferred in
            guard let self else { return }
            let current = state.withLock { s in
                guard s.visit === visit, s.submitted == timestamp else { return false }
                s.end(confirmed: transferred)
                return true
            }
            if current {
                KeyboardConnection.log.info("Hover keyboard transfer remote=\(visit.remote, privacy: .public) idleMS=\(idle * 1000, privacy: .public) confirmed=\(transferred, privacy: .public)")
            }
        })
    }
}
