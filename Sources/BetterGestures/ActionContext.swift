import AppKit
import ApplicationServices
import os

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

struct ActionContext: Sendable {
    let excludedBundleIDs: Set<String>
    let frontmostPID: pid_t?
    let requiresOriginalForeground: Bool
    let trace: RouteTrace?
    let recognizedAt: DispatchTime
    let isCurrent: @Sendable () -> Bool
    let closeCompletion: (@Sendable (GestureOutcome) -> Void)?

    init(excludedBundleIDs: Set<String>, frontmostPID: pid_t?, requiresOriginalForeground: Bool,
         recognizedAt: DispatchTime = .now(), trace: RouteTrace? = nil,
         closeCompletion: (@Sendable (GestureOutcome) -> Void)? = nil,
         isCurrent: @escaping @Sendable () -> Bool) {
        self.excludedBundleIDs = excludedBundleIDs
        self.frontmostPID = frontmostPID
        self.requiresOriginalForeground = requiresOriginalForeground
        self.recognizedAt = recognizedAt
        self.trace = trace
        self.closeCompletion = closeCompletion
        self.isCurrent = isCurrent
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
        guard isCurrent() else { return .cancelled }
        guard trusted() else { return .permissionDenied }
        guard isCurrent() else { return .cancelled }
        if !requiresOriginalForeground && excludedBundleIDs.isEmpty { return nil }
        let (pid, bundleID) = foreground()
        guard let pid else { trace?.mark("foreground.missingPID"); return .targetUnavailable }
        if !excludedBundleIDs.isEmpty {
            guard let bundleID else { trace?.mark("foreground.missingBundle"); return .targetUnavailable }
            if excludedBundleIDs.contains(bundleID) { return .excludedApplication }
        }
        if requiresOriginalForeground && pid != frontmostPID { return .targetChanged }
        return isCurrent() ? nil : .cancelled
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
        else if !context.isCurrent() { outcome = .cancelled }
        else { outcome = reason }
        failure.withLock { if $0 == nil { $0 = outcome } }
        return false
    }

    func current() -> Bool {
        if DispatchTime.now() >= deadline { return reject(.timedOut) }
        return context.isCurrent() || reject(.cancelled)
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
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// shows the system permission prompt (does nothing if already granted).
    static func request() {
        // kAXTrustedCheckOptionPrompt is a global `var`, swift 6 won't let us use it directly.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
}
