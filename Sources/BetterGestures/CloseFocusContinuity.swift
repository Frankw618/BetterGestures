import AppKit
import ApplicationServices
import os

/// One command can select one successor when closing a native window tab. Keep the first
/// change until the caller can prove that relationship. A second distinct change, including a
/// trip back to the old window, cannot be explained by that one tab close.
struct CloseFocusTrail {
    typealias Window = PendingWindowShortcut.Window
    enum Focus: Equatable { case window(Window), desktop, unknown }
    private(set) var expected: Window
    private var changedTo: Focus?
    private var applicationSample: Focus?
    private var ambiguity: String?
    private var interruption: String?
    var externallyInterrupted: Bool { interruption != nil }
    private var conflictingEvidence: String? {
        if let ambiguity { return ambiguity }
        if let changedTo, let applicationSample, applicationSample != .window(expected), applicationSample != changedTo {
            return "incompatibleApplicationSample"
        }
        return nil
    }
    var needsObservation: Bool { !externallyInterrupted && conflictingEvidence == nil }
    var diagnostic: String {
        "expected=\(expected.id) changedTo=\(changedTo.map(String.init(describing:)) ?? "none") " +
            "appSample=\(applicationSample.map(String.init(describing:)) ?? "none") " +
            "ambiguity=\(conflictingEvidence ?? "none") external=\(interruption ?? "none")"
    }

    init(target: Window) { expected = target }

    mutating func interrupt(_ reason: String = "stopped") {
        if interruption == nil { interruption = reason }
    }

    mutating func observe(_ focus: Focus, role: String? = nil) {
        if case .window(let window) = focus, window.pid != expected.pid { interrupt("foreignPID.\(window.pid)"); return }
        guard needsObservation else { return }
        guard focus != .unknown else { ambiguity = "unidentified.\(role ?? "noRole")"; return }
        if let changedTo {
            if focus != changedTo { ambiguity = "followedBy.\(focus)" }
        } else if focus != .window(expected) {
            changedTo = focus
        }
    }

    /// Finder can post AXFocusedWindowChanged ON its AXApplication. Its current focused
    /// window is a sample taken when the notification arrives, not the notification's
    /// original recipient. Never fold multiple such events into a single final reading.
    mutating func observeApplication(sample: Focus) {
        guard needsObservation else { return }
        if case .window(let window) = sample, window.pid != expected.pid { interrupt("foreignPID.\(window.pid)"); return }
        guard applicationSample == nil else { ambiguity = "multipleApplicationChanges"; return }
        applicationSample = sample
    }

    mutating func observeRetiredTarget() {
        // A late notification carrying the old AX handle is ordinary during a close.
        // Once a different recipient has been observed, these two histories cannot
        // be distinguished from selecting the old target again before it closed.
        if changedTo != nil || (applicationSample != nil && applicationSample != .window(expected)) {
            ambiguity = "oldTargetAfterHandoff"
        }
    }

    /// The caller has independently proven the target closed and the current keyboard
    /// recipient. A known desktop event can accompany a keyless handoff. An unidentified
    /// or vanished third window never counts as desktop evidence.
    func permitsCompletedClose(current: Window?) -> Bool {
        guard needsObservation, current == nil || current?.pid == expected.pid else { return false }
        let terminal = current.map(Focus.window) ?? .desktop
        if let changedTo, changedTo != terminal { return false }
        if let applicationSample, applicationSample != .unknown, applicationSample != .window(expected) {
            return applicationSample == terminal
        }
        return true
    }

    mutating func permits(verifiedSuccessor: Window?) -> Bool {
        let allowed = verifiedSuccessor ?? expected
        guard permitsCompletedClose(current: allowed) else { return false }
        // A bare app notification cannot establish that a window still focused at the
        // next gesture was never left. A separately proven native tab successor can
        // account for one app-scoped change.
        guard applicationSample == nil || allowed != expected else { return false }
        expected = allowed
        changedTo = nil
        applicationSample = nil
        return true
    }
}

/// Exists only while a pointer-close may carry its original window into a later gesture.
/// The registration and AX callbacks share the main run loop. stop() invalidates the token
/// immediately and retains its callback context through main-thread teardown.
final class CloseFocusContinuity: @unchecked Sendable {
    typealias Window = PendingWindowShortcut.Window
    private let trail: OSAllocatedUnfairLock<CloseFocusTrail>
    private let registration: Registration

    /// Each main-thread operation has its own budget. A successful registration
    /// can survive this budget and supply an origin to a later gesture.
    struct Request: Sendable {
        let deadline: DispatchTime
        let isCurrent: @Sendable () -> Bool

        func current() -> Bool { DispatchTime.now() < deadline && isCurrent() }

        func onMain<Value: Sendable>(_ operation: @escaping @MainActor @Sendable () -> Value?) -> Value? {
            guard current() else { return nil }
            let result: Value?
            if Thread.isMainThread {
                result = MainActor.assumeIsolated { operation() }
            } else {
                result = PendingWindowShortcut.captureOnMain(until: deadline, while: isCurrent, read: operation)()
            }
            return current() ? result : nil
        }
    }

    // The CF reference is retained across queues; all observer-side AX queries on it run
    // on the main run loop. Continuity uses this frozen reference only for CFEqual.
    private struct CapturedElements: @unchecked Sendable {
        let original: AXUIElement?
        let windows: [AXUIElement: Window]
    }

    @MainActor private init?(target: Window, elements: CapturedElements, request: Request) {
        let history = OSAllocatedUnfairLock(initialState: CloseFocusTrail(target: target))
        trail = history
        registration = Registration(target: target, elements: elements, trail: history, isCurrent: request.isCurrent)
        guard registration.install(request) else { return nil }
    }

    static func arm(target: Window, element: AXUIElement?, windows: [AXUIElement: Window],
                    until deadline: DispatchTime, while isCurrent: @escaping @Sendable () -> Bool) -> CloseFocusContinuity? {
        let captured = CapturedElements(original: element, windows: windows)
        let request = Request(deadline: deadline, isCurrent: isCurrent)
        return request.onMain {
            CloseFocusContinuity(target: target, elements: captured, request: request)
        }
    }

    enum NoticeIdentity { case window(Window), role(WindowRead<String>) }

    /// A focus notification's associated object may stop answering during Finder's
    /// window animation. Look it up in the pre-post inventory by its AX object identity.
    /// Any retry is on that exact notification object, never the latest focused window.
    static func identifyNotice<Element: Hashable>(_ notified: Element, frozen: [Element: Window],
                                                   readRole: (Element) -> WindowRead<String>) -> NoticeIdentity {
        if let captured = frozen[notified] { return .window(captured) }
        let first = readRole(notified)
        if case .unavailable(let reason) = first,
           reason == .timedOut || reason == .axError(AXError.cannotComplete.rawValue) {
            return .role(readRole(notified))
        }
        return .role(first)
    }

    var hasExternalInterruption: Bool { trail.withLock { $0.externallyInterrupted } }
    var diagnostic: String { trail.withLock { $0.diagnostic } }

    func isValid(allowing verifiedSuccessor: Window?, until deadline: DispatchTime,
                 while isCurrent: @escaping @Sendable () -> Bool) -> Bool {
        guard validate(Request(deadline: deadline, isCurrent: isCurrent)) else { return false }
        return trail.withLock { $0.permits(verifiedSuccessor: verifiedSuccessor) }
    }

    func permitsCompletedClose(current: Window?, until deadline: DispatchTime,
                               while isCurrent: @escaping @Sendable () -> Bool) -> Bool {
        validate(Request(deadline: deadline, isCurrent: isCurrent)) && stillPermitsCompletedClose(current: current)
    }

    func stillPermitsCompletedClose(current: Window?) -> Bool {
        trail.withLock { $0.permitsCompletedClose(current: current) }
    }

    private func validate(_ request: Request) -> Bool {
        guard trail.withLock({ $0.needsObservation }) else { return false }
        // A late main-queue block may only drain notifications. Commit any
        // successor on the caller's queue after the wait is known to be valid.
        return request.onMain { [registration] in registration.drain(request) } == true
    }

    func stop() {
        trail.withLock { $0.interrupt() }
        let saved = registration
        if Thread.isMainThread { MainActor.assumeIsolated { saved.remove() } }
        else { DispatchQueue.main.async { saved.remove() } }
    }

    deinit { stop() }

    /// AX notices are delivered serially on the main run loop. Marking the trail invalid
    /// takes effect before cleanup is queued, so a pending AX message cannot start IPC.
    static func processNotice(in trail: OSAllocatedUnfairLock<CloseFocusTrail>,
                              read: () -> Void, retire: () -> Void) {
        guard trail.withLock({ $0.needsObservation }) else { return }
        read()
        if !trail.withLock({ $0.needsObservation }) { retire() }
    }

    @MainActor private final class Registration {
        private static let log = Logger(subsystem: "dev.ozberk.BetterGestures", category: "close-observation")
        let target: Window
        let elements: CapturedElements
        let app: AXUIElement
        let trail: OSAllocatedUnfairLock<CloseFocusTrail>
        let isCurrent: @Sendable () -> Bool
        private var observer: AXObserver?
        private var tokens: [NSObjectProtocol] = []
        private let drainMode = "BetterGestures.CloseFocusNotifications" as CFString

        init(target: Window, elements: CapturedElements, trail: OSAllocatedUnfairLock<CloseFocusTrail>,
             isCurrent: @escaping @Sendable () -> Bool) {
            self.target = target
            self.elements = elements
            app = AXUIElementCreateApplication(target.pid)
            self.trail = trail
            self.isCurrent = isCurrent
        }

        func install(_ request: Request) -> Bool {
            guard request.current() else { return false }
            let center = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification,
                         NSWorkspace.didWakeNotification, NSWorkspace.screensDidSleepNotification,
                         NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willPowerOffNotification] {
                tokens.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.interrupted(name.rawValue)
                })
            }
            for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification,
                         NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didHideApplicationNotification] {
                tokens.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self, target] notice in
                    let pid = (notice.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                    let activation = name == NSWorkspace.didActivateApplicationNotification
                    if pid == nil || (activation ? pid != target.pid : pid == target.pid) {
                        self?.interrupted("\(name.rawValue).\(pid ?? 0)")
                    }
                })
            }
            let deadline = request.deadline.uptimeNanoseconds
            let remaining = deadline - min(deadline, DispatchTime.now().uptimeNanoseconds)
            func accepted(_ status: AXError) -> Bool {
                AccessibilityRevocations.shared.observe(status, current: request.current()) == .success
            }
            guard remaining > 0, request.current(),
                  accepted(AXUIElementSetMessagingTimeout(app, min(0.05, Float(remaining) / 1e9))),
                  accepted(AXObserverCreate(target.pid, { _, element, _, context in
                      guard let context else { return }
                      MainActor.assumeIsolated {
                          Unmanaged<Registration>.fromOpaque(context).takeUnretainedValue().focusedWindowChanged(element)
                      }
                  }, &observer)), let observer, request.current(),
                  accepted(AXObserverAddNotification(observer, app, kAXFocusedWindowChangedNotification as CFString,
                                                     Unmanaged.passUnretained(self).toOpaque())) else {
                remove()
                return false
            }
            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, CFRunLoopMode(drainMode))
            guard drain(request) else { remove(); return false }
            return true
        }

        /// Drain this AX source only. Running the main default mode here would re-enter UI
        /// actions while the dispatch queue is waiting to consume the previous gesture.
        func drain(_ request: Request) -> Bool {
            guard observer != nil else { return false }
            while request.current() && isCurrent() && trail.withLock({ $0.needsObservation }) {
                switch CFRunLoopRunInMode(CFRunLoopMode(drainMode), 0, true) {
                case .handledSource: continue
                case .timedOut:
                    return request.current() &&
                        NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid &&
                        trail.withLock { $0.needsObservation }
                default: return false
                }
            }
            return false
        }

        func focusedWindowChanged(_ element: AXUIElement) {
            guard isCurrent() else { interrupted("invalidated"); return }
            CloseFocusContinuity.processNotice(in: trail, read: { readNotice(element) }, retire: removeAfterCallback)
        }

        private func readNotice(_ element: AXUIElement) {
            let deadline = DispatchTime.now() + .milliseconds(55)
            let live: @Sendable () -> Bool = { [trail, isCurrent] in
                isCurrent() && trail.withLock { $0.needsObservation }
            }
            let lookup = WindowLookup(until: deadline, canContinue: live)
            // Check the actual CF object before issuing AX requests. A Finder window
            // transition can delay AXRole even for the application itself.
            if CFEqual(element, app) {
                recordApplicationSample(lookup: lookup, until: deadline)
                return
            }
            let role: WindowRead<String>
            switch CloseFocusContinuity.identifyNotice(element, frozen: elements.windows, readRole: { notified in
                let until = min(deadline, .now() + .milliseconds(25))
                return WindowLookup(until: until, canContinue: live).readRole(notified)
            }) {
            case .window(let captured):
                if captured == target, !captured.isOnScreen() {
                    trail.withLock { $0.observeRetiredTarget() }
                    return
                }
                trail.withLock { $0.observe(.window(captured)) }
                return
            case .role(let read): role = read
            }
            if case .value(kAXApplicationRole) = role, lookup.owner(of: element) == target.pid {
                recordApplicationSample(lookup: lookup, until: deadline)
                return
            }
            let focus: CloseFocusTrail.Focus
            if case .value(kAXWindowRole) = role, let window = lookup.identity(of: element) {
                focus = .window(window)
            } else if let original = elements.original, CFEqual(element, original) {
                // A queued notification can carry the exact old AX object after it has
                // lost its window number. This supplies no new recipient or desktop proof.
                trail.withLock { $0.observeRetiredTarget() }
                return
            } else {
                let env = CloseWindowEnvironment(target: target, until: deadline, canContinue: live)
                focus = env.isDesktopNotification(element) ? .desktop : .unknown
            }
            // This trace identifies only AX roles and window numbers, never UI content.
            let roleName = String(describing: role)
            Self.log.debug("focus notice pid=\(self.target.pid) target=\(self.target.id) role=\(roleName, privacy: .public) recipient=\(String(describing: focus), privacy: .public)")
            trail.withLock { $0.observe(focus, role: roleName) }
        }

        private func recordApplicationSample(lookup: WindowLookup, until deadline: DispatchTime) {
            let env = CloseWindowEnvironment(target: target, until: deadline, canContinue: lookup.canContinue)
            let sample: CloseFocusTrail.Focus
            switch lookup.readElement(app, kAXFocusedWindowAttribute) {
            case .value(let focused):
                if let frozen = elements.windows[focused] { sample = .window(frozen) }
                else if case .value(kAXWindowRole) = lookup.readRole(focused), let window = lookup.identity(of: focused) {
                    sample = .window(window)
                } else {
                    sample = env.isDesktopNotification(focused) ? .desktop : .unknown
                }
            case .unavailable(.noValue):
                sample = env.hasNoKeyWindow() ? .desktop : .unknown
            case .unavailable:
                sample = .unknown
            }
            Self.log.debug("app focus notice pid=\(self.target.pid) target=\(self.target.id) sample=\(String(describing: sample), privacy: .public)")
            trail.withLock { $0.observeApplication(sample: sample) }
        }

        nonisolated private func interrupted(_ reason: String) {
            let first = trail.withLock { history in
                let needed = history.needsObservation
                history.interrupt(reason)
                return needed
            }
            if first { removeAfterCallback() }
        }

        nonisolated private func removeAfterCallback() {
            DispatchQueue.main.async { [weak self] in self?.remove() }
        }

        func remove() {
            if let observer {
                let source = AXObserverGetRunLoopSource(observer)
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, CFRunLoopMode(drainMode))
                self.observer = nil
            }
            let center = NSWorkspace.shared.notificationCenter
            for token in tokens { center.removeObserver(token) }
            tokens.removeAll()
        }
    }
}
