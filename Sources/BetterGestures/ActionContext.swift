import AppKit
import WindowFocusKit
import ApplicationServices
import os
import Synchronization

/// AX access is process-wide. A denial observed between status polls must
/// retire older work even when the very next call succeeds. No window or
/// permission decision is cached, and a late, cancelled read cannot advance it.
final class AccessibilityRevocations: Sendable {
    static let shared = AccessibilityRevocations()
    private let count = Atomic<UInt64>(0)
    var generation: UInt64 { count.load(ordering: .acquiring) }

    @discardableResult
    func observe(_ status: AXError, current: @autoclosure () -> Bool = true) -> AXError {
        if status == .apiDisabled && current() { count.wrappingAdd(1, ordering: .releasing) }
        return status
    }
}

/// Only allocated for a debug action. Stages may overlap on separate queues.
/// Keep a bounded timeline of relative timestamps, never window titles or contents.
final class RouteTrace: Sendable {
    private let start: DispatchTime
    private let entries = OSAllocatedUnfairLock(initialState: [(String, DispatchTime)]())

    init(start: DispatchTime) { self.start = start }

    func mark(_ name: String) {
        entries.withLock { if $0.count < 64 { $0.append((name, .now())) } }
    }

    func summary() -> String {
        entries.withLock { $0 }.map { name, time in
            name + "=" + String(format: "%.2fms", GestureTiming.elapsed(start, max(start, time)) * 1000)
        }.joined(separator: " ")
    }
}

/// Last synchronous stage reached by this action. Background reads may overlap
/// and must never overwrite the stage of the caller that is waiting for them.
enum RouteStage: String, Sendable {
    case capture, queue, resolve, coordinator, origin, focus, activation, focusWait, snapshot, verify, send, restore
}

/// Only synchronous boundaries are comparable. Never add concurrent AX reads
/// together or retain window data in a gesture history entry.
struct RouteTiming: Equatable, Sendable {
    var longest: RouteStage?
    var duration: TimeInterval = 0
    var focusPolls = 0
    var lastMiss: WindowFocusResult?
    var lastPresence: CloseWindowPresence?

    mutating func include(_ step: RouteStage, _ elapsed: TimeInterval?) {
        guard let elapsed, elapsed > duration else { return }
        longest = step
        duration = elapsed
    }
}

struct ActionContext: Sendable {
    private struct Progress {
        var stage = RouteStage.capture
        var began: DispatchTime?
        var timing = RouteTiming()

        func snapshot(at now: DispatchTime) -> RouteTiming {
            var result = timing
            if let began, now > began {
                result.include(stage, GestureTiming.elapsed(began, now))
            }
            return result
        }

        mutating func enter(_ next: RouteStage, at now: DispatchTime) {
            guard next != stage || began == nil else { return }
            timing = snapshot(at: now)
            stage = next
            began = now
        }
    }

    private let progress = OSAllocatedUnfairLock(initialState: Progress())
    var stage: RouteStage { progress.withLock { $0.stage } }

    func enter(_ stage: RouteStage, at time: DispatchTime = .now()) {
        progress.withLock { $0.enter(stage, at: time) }
        trace?.mark(stage.rawValue + ".begin")
    }

    @discardableResult
    func recordFocusWait(_ miss: WindowFocusResult, at time: DispatchTime = .now()) -> Int {
        let polls = progress.withLock {
            $0.enter(.focusWait, at: time)
            $0.timing.focusPolls += 1
            $0.timing.lastMiss = miss
            return $0.timing.focusPolls
        }
        trace?.mark("focus.retry")
        return polls
    }

    func routeTiming(at time: DispatchTime) -> RouteTiming {
        progress.withLock { $0.snapshot(at: time) }
    }

    func recordPresence(_ presence: CloseWindowPresence) {
        progress.withLock { $0.timing.lastPresence = presence }
        trace?.mark("presence.\(presence)")
    }

    let excludedBundleIDs: Set<String>
    let frontmostPID: pid_t?
    let requiresOriginalForeground: Bool
    let trace: RouteTrace?
    let recognizedAt: DispatchTime
    private let revocations: AccessibilityRevocations
    private let permissionGeneration: UInt64
    let isCurrent: @Sendable () -> Bool
    /// Read live ownership only at the final boundary of a local operation.
    /// AX polling and cancellation checks never need a device round trip.
    var localDeviceIsCurrent: @Sendable () -> Bool = { true }
    let canCommandClick: (@Sendable () -> Bool)?
    // Only a confirmed return from Universal Control may account for its
    // own button pair between window capture and delivery.
    var completedDeviceInput: @Sendable (CloseWindowEnvironment.InputStamp) -> CloseWindowEnvironment.InputStamp = { $0 }
    var cancellation: GestureOutcome {
        revocations.generation == permissionGeneration ? .cancelled : .permissionDenied
    }
    /// A preference change may retire the return without cancelling a chord
    /// that is already being delivered.
    let returnIsCurrent: @Sendable () -> Bool
    let closeCompletion: (@Sendable (GestureOutcome) -> Void)?

    init(excludedBundleIDs: Set<String>, frontmostPID: pid_t?, requiresOriginalForeground: Bool,
         recognizedAt: DispatchTime = .now(), trace: RouteTrace? = nil,
         canCommandClick: (@Sendable () -> Bool)? = nil,
         returnEnabled: @escaping @Sendable () -> Bool = { true },
         closeCompletion: (@Sendable (GestureOutcome) -> Void)? = nil,
         revocations: AccessibilityRevocations = .shared,
         isCurrent: @escaping @Sendable () -> Bool) {
        self.excludedBundleIDs = excludedBundleIDs
        self.frontmostPID = frontmostPID
        self.requiresOriginalForeground = requiresOriginalForeground
        self.recognizedAt = recognizedAt
        self.trace = trace
        self.canCommandClick = canCommandClick
        self.closeCompletion = closeCompletion
        self.revocations = revocations
        let generation = revocations.generation
        permissionGeneration = generation
        // A retained tab association needs only these checks. Capturing the
        // context itself would also keep its completion and dispatcher alive.
        self.isCurrent = { isCurrent() && revocations.generation == generation }
        self.returnIsCurrent = { [current = self.isCurrent] in returnEnabled() && current() }
    }

    static func windowOwnerDenial(_ listed: PendingWindowShortcut.Window?, excluded: Set<String>,
                                 bundleID: (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }) -> GestureOutcome? {
        guard !excluded.isEmpty, let listed else { return nil }
        guard let owner = bundleID(listed.pid), !owner.isEmpty else { return .targetUnavailable }
        return excluded.contains(owner) ? .excludedApplication : nil
    }

    typealias Foreground = () -> (pid_t?, String?)

    static func foreground() -> (pid_t?, String?) {
        let app = NSWorkspace.shared.frontmostApplication
        return (app?.processIdentifier, app?.bundleIdentifier)
    }

    func denial(trusted: () -> Bool = { Accessibility.isTrusted },
                foreground: Foreground = Self.foreground) -> GestureOutcome? {
        guard isCurrent() else { return cancellation }
        guard trusted() else { return .permissionDenied }
        guard isCurrent() else { return cancellation }
        if !requiresOriginalForeground && excludedBundleIDs.isEmpty { return nil }
        let (pid, bundleID) = foreground()
        guard let pid else { trace?.mark("foreground.missingPID"); return .targetUnavailable }
        if !excludedBundleIDs.isEmpty {
            guard let bundleID else { trace?.mark("foreground.missingBundle"); return .targetUnavailable }
            if excludedBundleIDs.contains(bundleID) { return .excludedApplication }
        }
        if requiresOriginalForeground && pid != frontmostPID { return .targetChanged }
        return isCurrent() ? nil : cancellation
    }
}

/// Keep the first concrete failure when an OS check must return a Boolean (including on the main thread).
struct DispatchCheck: Sendable {
    let context: ActionContext
    let deadline: DispatchTime
    private let failure = OSAllocatedUnfairLock<GestureOutcome?>(initialState: nil)

    init(_ context: ActionContext, _ deadline: DispatchTime) {
        self.context = context
        self.deadline = deadline
    }

    func reject(_ reason: GestureOutcome) -> Bool {
        let outcome: GestureOutcome
        if DispatchTime.now() >= deadline { outcome = .timedOut }
        else if !context.isCurrent() { outcome = context.cancellation }
        else { outcome = reason }
        failure.withLock { if $0 == nil { $0 = outcome } }
        return false
    }

    func current() -> Bool {
        if DispatchTime.now() >= deadline { return reject(.timedOut) }
        return context.isCurrent() || reject(.cancelled)
    }

    func permitsLocalInput() -> Bool {
        guard context.localDeviceIsCurrent() else { return reject(.cancelled) }
        return current()
    }

    /// Read the input counters after any lookup that can block, including
    /// the final Universal Control ownership read.
    func unchangedInput(since stamp: CloseWindowEnvironment.InputStamp,
                        read: () -> CloseWindowEnvironment.InputStamp = CloseWindowEnvironment.inputStamp) -> Bool {
        guard read() == stamp else { return reject(.targetChanged) }
        return current()
    }

    func permitsPointerWrite(since stamp: CloseWindowEnvironment.InputStamp,
                             read: () -> CloseWindowEnvironment.InputStamp = CloseWindowEnvironment.inputStamp) -> Bool {
        guard permitsLocalInput() else { return false }
        guard !read().hasMouseChange(since: stamp) else { return reject(.targetChanged) }
        return current()
    }

    /// Only a still-unsettled activation takes this path. A click during the
    /// transition supersedes it, even if focus would eventually come back.
    func permitsFocusRetry(_ miss: WindowFocusResult, since initial: CloseWindowEnvironment.InputStamp,
                           input: () -> CloseWindowEnvironment.InputStamp = CloseWindowEnvironment.inputStamp,
                           trusted: () -> Bool = { Accessibility.isTrusted },
                           presence: () -> CloseWindowPresence) -> Bool {
        guard current() else { return false }
        guard trusted() else { return reject(.permissionDenied) }
        guard !input().hasMouseChange(since: initial) else { return reject(.targetChanged) }
        // Check after two unsuccessful waits, then every fifth retry. A hidden
        // or temporarily unreadable window can still become key. Only a proven
        // destruction retires the gesture before its ordinary deadline.
        let polls = context.recordFocusWait(miss)
        if polls % 5 == 3 {
            let live = presence()
            context.recordPresence(live)
            if live == .destroyed { return reject(.targetUnavailable) }
        }
        return current()
    }

    func allowed(trusted: () -> Bool = { Accessibility.isTrusted }, foreground: ActionContext.Foreground = ActionContext.foreground) -> Bool {
        guard DispatchTime.now() < deadline else { return reject(.timedOut) }
        if let reason = context.denial(trusted: trusted, foreground: foreground) { return reject(reason) }
        return current()
    }

    func outcome(_ sent: Bool, otherwise: GestureOutcome) -> GestureOutcome {
        if sent { return .sent }
        _ = current()
        return failure.withLock { $0 } ?? otherwise
    }
}

enum Accessibility {
    static var isTrusted: Bool {
        let trusted = AXIsProcessTrusted()
        if !trusted { AccessibilityRevocations.shared.observe(.apiDisabled) }
        return trusted
    }

    /// shows the system permission prompt (does nothing if already granted).
    static func request() {
        // kAXTrustedCheckOptionPrompt is a global `var`, swift 6 won't let us use it directly.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
}
