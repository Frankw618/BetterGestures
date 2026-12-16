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
    private struct Anchor {
        let id: Int
        let x, y: Double
    }
    private let anchors = OSAllocatedUnfairLock(initialState: [UInt64: Anchor]())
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
            guard let first = frame.pressedTouches.first, frame.hasFiniteSample else {
                pads[id] = nil
                return nil
            }
            let anchor = pads[id]
            let point = frame.pressedTouches.count == 1 ? first :
                frame.pressedTouches.first(where: { $0.id == anchor?.id }) ?? first
            let next = Anchor(id: point.id, x: point.x, y: point.y)
            guard let anchor, anchor.id == point.id, point.phase == .touching else {
                pads[id] = next
                return nil
            }
            let dx = point.x - anchor.x, dy = point.y - anchor.y
            let resolution = 0.00025
            guard dx * dx + dy * dy >= resolution * resolution else { return nil }
            pads[id] = next
            return frame.pressedTouches.count == 1 ? .pointer : .gesture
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
