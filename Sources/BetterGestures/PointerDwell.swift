import Foundation

/// One monotonic clock for both hover policies. On Mac the target is a
/// position. Across Universal Control it is a device. Repeated observations
/// of the same target neither restart its delay nor trigger another focus.
struct PointerDwell<Target: Equatable & Sendable>: Sendable {
    enum Wake: Equatable {
        case idle
        case wait(DispatchTime)
        case focus(Target)
    }

    private var target: Target?
    private var changedAt: DispatchTime?
    private var deadline: DispatchTime?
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
        changedAt = now
        completed = false
        deadline = now + delay
        return deadline
    }

    mutating func wake(at now: DispatchTime) -> Wake {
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
