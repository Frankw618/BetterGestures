import AppKit
import ApplicationServices

/// Shared focus-only route for native swipes and a stationary pointer. macOS
/// owns cancellation, selection and exit. No keys or pointer events.
struct OverviewFocus: Sendable {
    let coordinator: CloseWindowCoordinator
    let pointerIsLocal: @Sendable () -> Bool

    private enum Trigger: Sendable {
        case swipe(OverviewSwipe)
        case hover(CGPoint)

        func permits(at point: CGPoint) -> Bool {
            switch self {
            case .swipe(let swipe): OverviewFocusPreferences(defaults: .standard).bindings().permits(swipe)
            case .hover(let stopped): point == stopped
            }
        }
    }

    /// One-way transfer from the read worker to the activation queue. The
    /// worker never touches the element after publishing it. Both the live
    /// AppKit hit and its AX identity are checked again before use.
    private struct WindowHint: @unchecked Sendable {
        let target: PendingWindowShortcut.Window
        let element: AXUIElement
    }

    struct Snapshot: Sendable {
        let point: CGPoint
        let inventory: PendingWindowShortcut.Inventory
        var covering: [PendingWindowShortcut.Window] { inventory.covering }

        func matchesHint(_ hint: PendingWindowShortcut.Window, hit: PendingWindowShortcut.Window, at livePoint: CGPoint) -> Bool {
            point == livePoint && hit == hint && covering.contains(hit)
        }

        init?(at point: CGPoint, records: [NSDictionary]) {
            self.point = point
            inventory = .init(at: point, records: records)
            guard !inventory.covering.isEmpty else { return nil }
        }

        static func read(at point: CGPoint) -> Self? {
            guard let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [NSDictionary]
            else { return nil }
            return Self(at: point, records: rows)
        }
    }

    private func windowHint(_ snapshot: Snapshot, hit: CGWindowID?, check: DispatchCheck) -> WindowHint? {
        guard let hit, let target = snapshot.covering.first(where: { $0.id == hit }),
              target.pid != getpid(), target.pid != check.context.frontmostPID, ShortcutRoutingPlatform.permits(target),
              ActionContext.windowOwnerDenial(target, excluded: check.context.excludedBundleIDs) == nil,
              check.current(), pointerIsLocal() else { return nil }
        let lookup = WindowLookup(until: check.deadline, canContinue: check.current)
        let app = AXUIElementCreateApplication(target.pid)
        // Only warm the numbered cross-app case. Don't traverse document
        // controls, sheets or toolbar hierarchies for a potential swipe.
        guard case .value(let windows) = lookup.elements(app, kAXWindowsAttribute) else { return nil }
        for window in windows {
            guard check.current() else { return nil }
            if case .value(hit) = lookup.readWindowNumber(of: window), lookup.owner(of: window) == target.pid {
                return WindowHint(target: target, element: window)
            }
        }
        return nil
    }

    func preflight(_ check: DispatchCheck) -> GestureActionDispatcher.OverviewRead? {
        guard pointerIsLocal(), check.allowed(), let point = ShortcutRoutingPlatform.point else { return nil }
        let initial = CloseWindowEnvironment.inputStamp()
        // Cold WindowManager, AppKit and WindowServer reads need not wait
        // for one another. Only this speculative worker waits for its result.
        let mode = captureBeforeDeadline(on: .global(qos: .userInteractive), until: check.deadline,
                                         while: check.current) { OverviewReader()?.isOpen(check) }
        let hit = PendingWindowShortcut.captureOnMain(until: check.deadline, while: check.current) {
            PendingWindowShortcut.interactiveWindow(at: point)
        }
        let stack = Snapshot.read(at: point)
        // An observed exit cannot become a new entry if the overview closes
        // during the same touch. An unavailable read can be tried at recognition.
        guard let open = mode() else { return nil }
        if open { return .exit }
        guard check.current(), let snapshot = stack else { return nil }
        let hint = windowHint(snapshot, hit: hit(), check: check)
        return .ready { swipe, current, input in
            guard input == initial else { return nil }
            return capture(.swipe(swipe), check: current, input: input, prepared: snapshot, hint: hint)
        }
    }

    /// Capture on the originating touch callback, outside the recognition lock.
    /// Never retarget if a previous shortcut keeps the sender busy.
    func capture(_ swipe: OverviewSwipe, check: DispatchCheck,
                 input: CloseWindowEnvironment.InputStamp) -> ShortcutSender.Prepared? {
        capture(.swipe(swipe), check: check, input: input, prepared: nil)
    }

    func hover(at point: CGPoint, check: DispatchCheck, input: CloseWindowEnvironment.InputStamp) {
        guard let perform = capture(.hover(point), check: check, input: input, prepared: nil) else { return }
        _ = perform()
    }

    private func capture(_ trigger: Trigger, check: DispatchCheck,
                         input: CloseWindowEnvironment.InputStamp, prepared: Snapshot?, hint: WindowHint? = nil) -> ShortcutSender.Prepared? {
        guard let original = check.context.frontmostPID, pointerIsLocal(), check.current(),
              CloseWindowEnvironment.inputStamp() == input,
              let point = ShortcutRoutingPlatform.point else { return nil }
        let snapshot: Snapshot
        let entering: @Sendable () -> Bool?
        if let prepared, prepared.point == point {
            snapshot = prepared
            entering = { true }
        } else {
            // No ready snapshot for this position. Use the original parallel
            // lookup with the full recognition budget, never wait for preflight.
            entering = captureBeforeDeadline(on: .global(qos: .userInteractive), until: check.deadline,
                                              while: check.current) { OverviewReader()?.isOpen(check).map { !$0 } }
            guard let fresh = Snapshot.read(at: point), check.current() else { return nil }
            snapshot = fresh
        }
        // AppKit decides which window receives a click, including floating
        // panels. A click-through overlay can precede the hit in the stack.
        let hit = PendingWindowShortcut.captureTarget(at: point, original: snapshot.covering,
                                                     until: check.deadline, while: check.current)
        return {
            // An opposite swipe while either overview is visible is an exit.
            guard check.allowed(), pointerIsLocal(),
                  trigger.permits(at: point),
                  case .success(let target) = hit(),
                  ShortcutRoutingPlatform.permits(target),
                  ActionContext.windowOwnerDenial(target, excluded: check.context.excludedBundleIDs) == nil,
                  entering() == true, check.current() else { return .targetUnavailable }

            return coordinator.performWindowAction(check: check, endsCloseSequence: true) {
                var started = false
                lazy var overview = OverviewReader()
                guard ActionContext.foreground().0 == original else { return .targetChanged }
                func permitsActivation() -> Bool {
                    // Stop even a partially completed activation when macOS
                    // opens the overview. Never raise a thumbnail on exit.
                    guard overview?.isOpen(check) == false else { return false }
                    let front = ActionContext.foreground()
                    guard front.0 == original || (started && front.0 == target.pid) else { return false }
                    return check.allowed(foreground: { front })
                }
                // A detached toolbar may have a WindowServer ID but no AX
                // surface of its own. Resolve a host only in this case, never
                // by trying the window behind a real panel or a failed write.
                var missing = false
                func focus(_ recipient: PendingWindowShortcut.Window, toolbar: ToolbarWindowBinding? = nil) -> Bool {
                    let window = PointerWindow(target: recipient, until: check.deadline, canContinue: check.current)
                    let warm = hint.flatMap {
                        prepared?.matchesHint($0.target, hit: recipient, at: point) == true ? $0.element : nil
                    }
                    return window.focus(while: check.current, overviewForeground: original, preparedWindow: warm, permitsActivation: {
                        if !started, let toolbar,
                           !toolbar.isCurrent(until: check.deadline, while: check.current) { return false }
                        return permitsActivation()
                    }, permitsWrite: {
                        ShortcutRoutingPlatform.point == point && pointerIsLocal() &&
                            !CGEventSource.buttonState(.hidSystemState, button: .left) &&
                            !CGEventSource.buttonState(.hidSystemState, button: .right) &&
                            CloseWindowEnvironment.inputStamp() == input && check.current()
                    }, beforeRetry: { _ in false }, willWrite: { _ in started = true }, missingSurface: { missing = true })
                }
                if focus(target) { return .sent }
                guard missing, !started, check.current(),
                      let binding = ToolbarWindowBinding.capture(hit: target, at: point, original: snapshot.covering,
                                                                 until: check.deadline, while: check.current),
                      snapshot.inventory.visible.contains(binding.host), ShortcutRoutingPlatform.permits(binding.host)
                else { return check.outcome(false, otherwise: .focusFailed) }
                return check.outcome(focus(binding.host, toolbar: binding), otherwise: .focusFailed)
            }
        }
    }

    /// One activation can perform three writes. Reuse only its process
    /// handle on that queue, never an earlier open/closed decision.
    private struct OverviewReader {
        let owner: NSRunningApplication
        let app: AXUIElement

        init?() {
            let bundle: String
            if #available(macOS 27, *) { bundle = "com.apple.WindowManager" }
            else { bundle = "com.apple.dock" }
            guard let process = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { return nil }
            owner = process
            app = AXUIElementCreateApplication(process.processIdentifier)
        }

        func isOpen(_ check: DispatchCheck) -> Bool? {
            guard check.current(), !owner.isTerminated else { return nil }
            let lookup = WindowLookup(until: check.deadline, canContinue: check.current)
            guard case .value(let children) = lookup.elements(app, kAXChildrenAttribute) else { return nil }
            for child in children {
                guard case .value(let role) = lookup.readRole(child) else { return nil }
                if role == kAXGroupRole {
                    guard case .value(let identifier) = lookup.readString(child, kAXIdentifierAttribute) else { return nil }
                    if OverviewFocus.isOverview(identifier) { return true }
                }
            }
            return check.current() && !owner.isTerminated ? false : nil
        }
    }

    static func isOverview(_ identifier: String) -> Bool {
        let id = identifier.lowercased()
        return id == "mc" || id.hasPrefix("mc.") || id == "appexpose" || id.hasPrefix("appexpose.")
    }
}
