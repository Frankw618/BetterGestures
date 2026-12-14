import AppKit
import ApplicationServices

/// Capture the original window and ask for focus once. macOS owns the entire
/// gesture, including cancellation, selection and exit. No keys or pointer events.
struct OverviewFocus: Sendable {
    let coordinator: CloseWindowCoordinator
    let pointerIsLocal: @Sendable () -> Bool

    /// Capture on the originating touch callback, outside the recognition lock.
    /// Never retarget if a previous shortcut keeps the sender busy.
    func capture(_ swipe: OverviewSwipe, check: DispatchCheck,
                 input: CloseWindowEnvironment.InputStamp) -> ShortcutSender.Prepared? {
        guard let original = check.context.frontmostPID, pointerIsLocal(), check.current(),
              CloseWindowEnvironment.inputStamp() == input,
              let point = ShortcutRoutingPlatform.point else { return nil }
        // The first WindowManager AX connection can take tens of milliseconds.
        // Overlap that read with target resolution. No activation until it completes.
        let entering = captureBeforeDeadline(on: .global(qos: .userInteractive), until: check.deadline,
                                             while: check.current) { Self.outsideOverview(check) }
        guard let records = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [NSDictionary],
              check.current() else { return nil }
        let covering = PendingWindowShortcut.windows(at: point, in: records)
        guard !covering.isEmpty else { return nil }
        let hit = PendingWindowShortcut.captureTarget(at: point, original: covering,
                                                     until: check.deadline, while: check.current)
        let ordinary = Set(records.compactMap { row -> CGWindowID? in
            guard row[kCGWindowLayer as String] as? Int == 0 else { return nil }
            return row[kCGWindowNumber as String] as? CGWindowID
        })
        return {
            // An opposite swipe while either overview is visible is an exit.
            guard check.allowed(), pointerIsLocal(),
                  OverviewFocusPreferences(defaults: .standard).bindings().permits(swipe),
                  case .success(let target) = hit(),
                  ordinary.contains(target.id), ShortcutRoutingPlatform.permits(target),
                  ActionContext.windowOwnerDenial(target, excluded: check.context.excludedBundleIDs) == nil,
                  NSRunningApplication(processIdentifier: target.pid)?.activationPolicy == .regular,
                  entering() == true, check.current() else { return .targetUnavailable }

            return coordinator.performWindowAction(check: check, endsCloseSequence: true) {
                let window = PointerWindow(target: target, until: check.deadline, canContinue: check.current)
                var started = false
                let focused = window.focus(while: check.current, permitsActivation: {
                    // The original sample rules out swiping out of an overview.
                    // A fresh one prevents a slow lookup from focusing a thumbnail.
                    guard started || Self.outsideOverview(check) else { return false }
                    let front = ActionContext.foreground().0
                    guard front == original || (started && front == target.pid),
                          pointerIsLocal(), check.allowed(),
                          !CGEventSource.buttonState(.hidSystemState, button: .left),
                          !CGEventSource.buttonState(.hidSystemState, button: .right),
                          CloseWindowEnvironment.inputStamp() == input else { return false }
                    return check.current()
                }, beforeRetry: { _ in false }, willWrite: { _ in started = true })
                return check.outcome(focused, otherwise: .focusFailed)
            }
        }
    }

    static func outsideOverview(_ check: DispatchCheck) -> Bool {
        let owner: String
        if #available(macOS 27, *) { owner = "com.apple.WindowManager" }
        else { owner = "com.apple.dock" }
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: owner).first?.processIdentifier,
              check.current() else { return false }
        let lookup = WindowLookup(until: check.deadline, canContinue: check.current)
        guard case .value(let children) = lookup.elements(AXUIElementCreateApplication(pid), kAXChildrenAttribute)
        else { return false }
        for child in children {
            guard case .value(let role) = lookup.readRole(child) else { return false }
            if role == kAXGroupRole {
                guard case .value(let identifier) = lookup.readString(child, kAXIdentifierAttribute),
                      !isOverview(identifier) else { return false }
            }
        }
        return check.current()
    }

    static func isOverview(_ identifier: String) -> Bool {
        let id = identifier.lowercased()
        return id == "mc" || id.hasPrefix("mc.") || id == "appexpose" || id.hasPrefix("appexpose.")
    }
}
