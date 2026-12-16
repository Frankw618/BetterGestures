import Foundation
import GestureCore
import os
import Synchronization

/// A single-finger displacement is visible on the Mac even when Universal
/// Control removes all pointer events from the Mac's window event stream.
/// Keep independent anchors so contact replacement or a second pad cannot
/// turn two unrelated positions into a movement.
final class PointerMotion: Sendable {
    enum Activity { case pointer, gesture }
    // Share the frame's immutable point buffer. No per-finger allocations
    // for a steady touch or for the usual one-finger pointer movement.
    private let anchors = OSAllocatedUnfairLock(initialState: [UInt64: [TouchPoint]]())
    private let last = Atomic<UInt64>(0)
    private let active = Atomic(false)

    var latest: DispatchTime? {
        let value = last.load(ordering: .acquiring)
        return value == 0 ? nil : DispatchTime(uptimeNanoseconds: value)
    }

    func configure(enabled: Bool) {
        guard active.exchange(enabled, ordering: .acquiringAndReleasing) != enabled else { return }
        if !enabled { reset() }
    }

    func reset() {
        anchors.withLock { $0.removeAll(keepingCapacity: true) }
        last.store(0, ordering: .releasing)
    }

    /// Compare to the last accepted position, not the preceding frame.
    /// Slow drift accumulates, while subpixel sensor jitter stays put.
    func activity(in frame: TouchFrame) -> Activity? {
        guard active.load(ordering: .acquiring) else { return nil }
        return anchors.withLock { pads in
            let id = frame.deviceID
            let points = frame.pressedTouches
            guard let first = points.first, frame.hasFiniteSample, !frame.hasUncertainPalm,
                  points.count == frame.pressedIDs.count else {
                pads[id] = nil
                return nil
            }
            guard let previous = pads[id] else {
                pads[id] = points
                return nil
            }
            func moved(_ point: TouchPoint, since anchor: TouchPoint) -> Bool {
                let dx = point.x - anchor.x, dy = point.y - anchor.y
                let resolution = 0.00025
                return dx * dx + dy * dy >= resolution * resolution
            }
            if points.count == 1, previous.count == 1, previous[0].id == first.id, first.phase == .touching {
                guard moved(first, since: previous[0]) else { return nil }
                pads[id] = points
                return .pointer
            }
            // A moving non-leading finger must also postpone a pending
            // transfer. A multi-finger lift cannot authorize a new one.
            var changed = previous.count != points.count
            for point in points {
                guard point.phase == .touching, let anchor = previous.first(where: { $0.id == point.id }) else {
                    changed = true
                    continue
                }
                if moved(point, since: anchor) {
                    pads[id] = points
                    return .gesture
                }
            }
            if changed { pads[id] = points }
            return nil
        }
    }

    func record(at now: DispatchTime) {
        _ = last.max(now.uptimeNanoseconds, ordering: .releasing)
    }
}

/// Window and device dwell both start at the later of entry and last motion.
/// A timer already waiting can rearm without scheduling work on each frame.
struct PointerDwell<Target: Equatable & Sendable>: Sendable {
    enum Wake: Equatable {
        case idle
        case wait(DispatchTime)
        case focus(Target)
    }

    private var target: Target?
    private var changedAt: DispatchTime?
    private var deadline: DispatchTime?
    private var interval: DispatchTimeInterval = .never
    private var completed = false

    /// Time since the last actual change, measured before the next move to
    /// obtain the movement interval, or while stationary for the dwell time.
    func elapsed(at now: DispatchTime) -> TimeInterval? {
        guard let changedAt, now >= changedAt else { return nil }
        return GestureTiming.elapsed(changedAt, now)
    }

    mutating func move(to next: Target, at now: DispatchTime, delay: DispatchTimeInterval) -> DispatchTime? {
        guard next != target else { return nil }
        if let changedAt, now < changedAt { return nil }
        target = next
        completed = false
        interval = delay
        restart(at: now)
        return deadline
    }

    private mutating func restart(at time: DispatchTime) {
        changedAt = time
        deadline = time + interval
    }

    mutating func wake(at now: DispatchTime, lastMotion: DispatchTime? = nil) -> Wake {
        if deadline != nil, let lastMotion, let changedAt, lastMotion > changedAt {
            restart(at: lastMotion)
        }
        guard let deadline, let target else { return .idle }
        guard now >= deadline else { return .wait(deadline) }
        self.deadline = nil
        return .focus(target)
    }

    mutating func cancel() { self = Self() }

    /// Keep the last target for deduplication, but do not resume a lookup
    /// that already ran to completion before the side button arrived.
    mutating func finish() {
        completed = true
        deadline = nil
    }

    /// Preserve the original deadline across the keyboard handoff pulse.
    mutating func resume(at same: Target, now: DispatchTime) -> DispatchTime? {
        guard !completed, same == target else { return nil }
        deadline = max(deadline ?? now, now)
        return deadline
    }
}
