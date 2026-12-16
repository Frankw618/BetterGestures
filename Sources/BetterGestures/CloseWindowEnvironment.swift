import AppKit
import ApplicationServices
import Darwin
import os

/// Live observations of the visual window that received this gesture's Command-W.
final class CloseWindowEnvironment {
    typealias Window = PendingWindowShortcut.Window

    struct Origin: @unchecked Sendable, Equatable {
        let window: Window
        fileprivate let application: NSRunningApplication
        fileprivate let element: AXUIElement
        fileprivate let foreground: pid_t
    }

    struct TargetSnapshot: @unchecked Sendable {
        fileprivate let window: Window
        fileprivate let application: NSRunningApplication?
        fileprivate let element: AXUIElement?
        fileprivate let wasOnScreen: Bool
        fileprivate let tabs: CloseWindowTabs<AXUIElement>?
        fileprivate let visibleWindows: Set<CGWindowID>?
        fileprivate let nativePair: NativeWindowTabPair?
        let observedWindows: [AXUIElement: Window]
        var observedElement: AXUIElement? { element }
    }

    enum Effect: Equatable {
        case unavailable, unchanged, closed, tabChanged, dialog
    }

    struct InputStamp: Equatable, Sendable {
        let leftDown, rightDown, otherDown, keyDown: UInt32

        func hasMouseChange(since earlier: Self) -> Bool {
            leftDown != earlier.leftDown || rightDown != earlier.rightDown || otherDown != earlier.otherDown
        }
        func hasKeyChange(since earlier: Self) -> Bool { keyDown != earlier.keyDown }
    }

    static func inputStamp() -> InputStamp {
        func count(_ type: CGEventType) -> UInt32 {
            ShortcutRoutingPlatform.closeInputCount(type)
        }
        return InputStamp(leftDown: count(.leftMouseDown), rightDown: count(.rightMouseDown),
                          otherDown: count(.otherMouseDown), keyDown: count(.keyDown))
    }

    private let target: Window
    private let lookup: WindowLookup
    private let deadline: DispatchTime
    private let current: @Sendable () -> Bool
    // Used only within one restore. A window reference can be reused; its dialog state can change at every write.
    private var dialogTarget: AXUIElement?
    private(set) var returnWrites = 0
    enum DialogFailure: Equatable, CustomStringConvertible {
        case beforeRead, afterRead, unrecognizedSurface, unknownPresence
        case visibleWithoutAXMatch, incompleteAXMatch
        case attribute(String, WindowReadFailure)
        case unexpectedRole(String)

        var description: String {
            switch self {
            case .beforeRead: "dialog.deadlineBeforeRead"
            case .afterRead: "dialog.deadlineAfterRead"
            case .unrecognizedSurface: "focusedWindow.unrecognizedSurface"
            case .unknownPresence: "closeTarget.unknownCGPresence"
            case .visibleWithoutAXMatch: "closeTarget.visibleWithoutAXMatch"
            case .incompleteAXMatch: "closeTarget.incompleteAXMatch"
            case .attribute(let key, let failure): "\(key).\(failure)"
            case .unexpectedRole(let role): "unexpectedRole.\(role)"
            }
        }
    }
    private(set) var dialogFailure: DialogFailure?
    private(set) var observationDetail = "none"

    private func denied(_ detail: String) -> Bool {
        observationDetail = detail
        return false
    }

    private func dialogValue<T>(_ read: WindowRead<T>, _ attribute: String) -> T? {
        switch read {
        case .value(let value): return value
        case .unavailable(let reason):
            dialogFailure = .attribute(attribute, reason)
            return nil
        }
    }

    init(target: Window, until deadline: DispatchTime, canContinue: @escaping @Sendable () -> Bool) {
        self.target = target
        self.deadline = deadline
        let current: @Sendable () -> Bool = { DispatchTime.now() < deadline && canContinue() }
        self.current = current
        lookup = WindowLookup(until: deadline, canContinue: current)
    }

    func foregroundPID() -> pid_t? {
        guard current() else { return nil }
        if Thread.isMainThread { return NSWorkspace.shared.frontmostApplication?.processIdentifier }
        return PendingWindowShortcut.captureOnMain(until: deadline, while: current) {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }()
    }

    private static let originLog = Logger(subsystem: "dev.ozberk.BetterGestures", category: "close-routing")

    private enum OriginStage: String {
        case systemFocusedElement, responderSurface, keyboardOwnerUnavailable, keyboardOwnerDiffersFromForeground
        case applicationFocusedWindow, applicationWindowIdentity, applicationFocusProof, keyboardOwnerChanged, applicationSurface
        case captureInactive, foregroundUnavailable, surfaceIdentity, applicationGone, foregroundChanged
        case retryAfterCannotComplete, retryUnlistedWindow, selectionChangedDuringRetry
    }

    private func keyboardSurface(onFailure: (OriginStage, WindowReadFailure?) -> Void = { _, _ in },
                                 onUnlisted: (AXUIElement, Window) -> Void = { _, _ in }) -> WindowSurface<AXUIElement>? {
        func failed(_ stage: OriginStage, _ reason: WindowReadFailure? = nil) -> WindowSurface<AXUIElement>? {
            onFailure(stage, reason)
            return nil
        }
        switch lookup.systemFocusedElement() {
        case .value(let responder):
            switch lookup.surfaceResolver.surface(containing: responder) {
            case .value(let surface): return surface
            case .unavailable(let reason): return failed(.responderSurface, reason)
            }
        case .unavailable(.unsupported), .unavailable(.noValue):
            // A nonactivating panel can own the keyboard while a different application owns the menu bar.
            guard let pid = CloseKeyboardOwner.read() else { return failed(.keyboardOwnerUnavailable) }
            guard pid == foregroundPID() else { return failed(.keyboardOwnerDiffersFromForeground) }
            let element: AXUIElement
            switch lookup.readElement(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute) {
            case .value(let focused): element = focused
            case .unavailable(let reason): return failed(.applicationFocusedWindow, reason)
            }
            guard let window = lookup.identity(of: element, onUnlisted: { onUnlisted(element, $0) }),
                  window.pid == pid else { return failed(.applicationWindowIdentity) }
            guard PointerWindow(target: window, until: deadline, canContinue: current).isFocused() else { return failed(.applicationFocusProof) }
            guard CloseKeyboardOwner.read() == pid else { return failed(.keyboardOwnerChanged) }
            switch lookup.surfaceResolver.surface(containing: element) {
            case .value(let surface): return surface
            case .unavailable(let reason): return failed(.applicationSurface, reason)
            }
        case .unavailable(let reason): return failed(.systemFocusedElement, reason)
        }
    }

    func focusedWindow() -> Window? {
        guard let surface = keyboardSurface() else { return nil }
        return lookup.identity(of: surface.element)
    }

    /// Recheck both the WindowServer keyboard owner and the exact AX surface. A menu-bar
    /// owner cannot authorize taking focus from another application's nonactivating panel.
    func keyboardPermitsReturn(from expected: Window?) -> Bool {
        guard let expected else { return hasNoKeyWindow() }
        return current() && CloseKeyboardOwner.read() == expected.pid &&
            focusedWindow() == expected && CloseKeyboardOwner.read() == expected.pid && current()
    }

    private func isFinderDesktop(_ element: AXUIElement) -> Bool {
        guard NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier == "com.apple.finder",
              lookup.owner(of: element) == target.pid, case .value(kAXScrollAreaRole) = lookup.readRole(element),
              case .value("AXDesktop") = lookup.readString(element, kAXSubroleAttribute) else { return false }
        // _AXUIElementGetWindow can return failure for elements without a backing window.
        // Its absence alone is never a desktop proof. Transport failures remain inconclusive.
        let read = lookup.readWindowNumber(of: element)
        if Self.desktopHasNoBackingWindow(read) { return current() }
        if case .unavailable(let reason) = read { return denied("desktop.number.\(reason)") }
        return denied("desktop.numbered")
    }

    static func desktopHasNoBackingWindow(_ read: WindowRead<CGWindowID>) -> Bool {
        switch read {
        case .unavailable(.noValue), .unavailable(.axError(AXError.failure.rawValue)),
             .unavailable(.axError(AXError.illegalArgument.rawValue)): return true
        default: return false
        }
    }

    /// Finder exposes a different focused group and inventory entry for the same desktop.
    /// Only follow same-process non-window ancestors until reaching the actual inventory entry.
    private func isDesktopResponder(_ responder: AXUIElement, desktop: AXUIElement?) -> Bool {
        Self.isDesktopResponder(responder, desktop: desktop, owned: { lookup.owner(of: $0) == target.pid },
            role: { lookup.attribute($0, kAXRoleAttribute) as? String }, parent: {
                guard case .value(let parent) = lookup.readElement($0, kAXParentAttribute) else { return nil }
                return parent
            })
    }

    func isDesktopNotification(_ element: AXUIElement) -> Bool {
        guard NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier == "com.apple.finder",
              case .value(let windows) = lookup.elements(AXUIElementCreateApplication(target.pid), kAXWindowsAttribute)
        else { return false }
        let desktops = windows.filter(isFinderDesktop)
        return desktops.count == 1 && isDesktopResponder(element, desktop: desktops[0]) && current()
    }

    static func isDesktopResponder<Element: Hashable>(_ responder: Element, desktop: Element?,
                                                       owned: (Element) -> Bool, role: (Element) -> String?,
                                                       parent: (Element) -> Element?) -> Bool {
        guard let desktop else { return false }
        var node = responder
        var visited = Set<Element>()
        for _ in 0..<32 {
            guard owned(node), visited.insert(node).inserted else { return false }
            if node == desktop { return true }
            guard let role = role(node),
                  WindowSurfaceKind(role: role) == nil, role != kAXApplicationRole,
                  let next = parent(node) else { return false }
            node = next
        }
        return false
    }

    /// Distinguish a foreground app with no key window left from a failed/unsupported focus read.
    /// A nonactivating panel can own physical input despite another application's empty AXWindows.
    func hasNoKeyWindow() -> Bool {
        let app = AXUIElementCreateApplication(target.pid)
        guard current(), foregroundPID() == target.pid else { return denied("keyless.front") }
        guard CloseKeyboardOwner.read() == target.pid else { return denied("keyless.owner") }
        guard case .value(true) = lookup.readBoolean(app, kAXFrontmostAttribute) else { return denied("keyless.AXFrontmost") }
        guard case .value(let windows) = lookup.elements(app, kAXWindowsAttribute) else { return denied("keyless.AXWindows") }
        var desktop: AXUIElement?
        for window in windows {
            if isFinderDesktop(window) {
                guard desktop == nil else { return denied("keyless.ambiguousDesktop") }
                desktop = window
                continue
            }
            guard case .value(true) = lookup.readBoolean(window, kAXMinimizedAttribute) else {
                return observationDetail.hasPrefix("desktop.") ? false : denied("keyless.unminimizedEntry")
            }
        }
        func noDocumentFocused() -> Bool {
            switch lookup.readElement(app, kAXFocusedWindowAttribute) {
            case .unavailable(.noValue): return true
            case .value(let focused): return isDesktopResponder(focused, desktop: desktop)
            case .unavailable: return false
            }
        }
        guard noDocumentFocused() else { return denied("keyless.focusedWindow") }
        switch lookup.systemFocusedElement() {
        case .unavailable(.noValue): break
        case .value(let element):
            guard lookup.owner(of: element) == target.pid else { return denied("keyless.responderOwner") }
            if case .value(kAXApplicationRole) = lookup.readRole(element) { break }
            guard isDesktopResponder(element, desktop: desktop) else { return denied("keyless.responderSurface") }
        case .unavailable(let reason): return denied("keyless.systemResponder.\(reason)")
        }
        guard noDocumentFocused() else { return denied("keyless.changedFocusedWindow") }
        guard current(), CloseKeyboardOwner.read() == target.pid, foregroundPID() == target.pid else { return denied("keyless.changedOwner") }
        observationDetail = "keyless.verified"
        return true
    }

    func activeDialog(includingTarget: Bool = false) -> Bool? {
        dialogFailure = nil
        guard current() else { dialogFailure = .beforeRead; return nil }
        let app = AXUIElementCreateApplication(target.pid)
        let result = hasDialog(in: app, includingTarget: includingTarget)
        guard current() else {
            if dialogFailure == nil { dialogFailure = .afterRead }
            return nil
        }
        return result
    }

    /// A target withdrawing from AXWindows may hand the keyboard directly to a sheet before
    /// its application publishes the new AXFocusedWindow. Only positive evidence stops a return here.
    func targetOwnsKeyboardSheet() -> Bool {
        guard case .value(let responder) = lookup.systemFocusedElement(), lookup.owner(of: responder) == target.pid,
              case .value(let surface) = lookup.surfaceResolver.surface(containing: responder),
              surface.kind == .sheet, lookup.owner(of: surface.element) == target.pid else { return false }
        return current()
    }

    enum OriginCapture<Value> {
        case value(Value), unavailable(WindowReadFailure), selectionChanged
    }

    enum OriginFailure: Equatable {
        case system(WindowReadFailure?), unlisted
    }

    /// A new window can appear in AX a few milliseconds before it is listed.
    /// Stop waiting as soon as its record exists. The caller still has to
    /// prove keyboard ownership, AX identity and visibility from scratch.
    private func waitForListing(_ window: Window, since input: InputStamp) -> Bool {
        let start = DispatchTime.now()
        for offset in [2, 7, 15] {
            let end = min(deadline, start + .milliseconds(offset))
            let now = DispatchTime.now()
            guard current(), Self.inputStamp() == input else { return false }
            if now < end {
                Thread.sleep(forTimeInterval: Double(end.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9)
            }
            guard current(), Self.inputStamp() == input else { return false }
            if offset == 15 { return true }
            var missing = false
            if window.isOnScreen(onUnlisted: { missing = true }) { return true }
            if !missing { return false }
        }
        return false
    }

    /// The original AX reference is a constraint on a new proof. It never
    /// authorizes a return on its own, even if its window number reappears.
    static func retryOrigin<Value: Equatable>(after failure: OriginFailure, reference: () -> Value?,
                                               sameContext: () -> Bool?, ownerMatches: () -> Bool?, wait: () -> Bool,
                                               reread: () -> WindowRead<Value>) -> OriginCapture<Value> {
        let transient = WindowReadFailure.axError(AXError.cannotComplete.rawValue)
        if case .system(let reason) = failure, reason != transient { return .unavailable(reason ?? .invalidValue) }
        func interruption() -> OriginCapture<Value>? {
            switch sameContext() {
            case true: nil
            case false: .selectionChanged
            case nil: .unavailable(.timedOut)
            }
        }
        if let stop = interruption() { return stop }
        let firstOwner = ownerMatches()
        guard firstOwner != false, failure != .unlisted || firstOwner == true else { return .unavailable(.invalidValue) }
        var ownerConfirmed = firstOwner == true
        let expected = reference()
        if let stop = interruption() { return stop }
        guard let expected else { return .unavailable(.noValue) }
        let attempts = failure == .unlisted ? 1 : 2
        for _ in 0..<attempts {
            let ready = wait()
            if let stop = interruption() { return stop }
            guard ready else { return .unavailable(.invalidValue) }
            let owner = ownerMatches()
            if failure == .unlisted && owner == nil { return .unavailable(.invalidValue) }
            if let matches = owner {
                guard matches else { return ownerConfirmed ? .selectionChanged : .unavailable(.invalidValue) }
                ownerConfirmed = true
            }
            let result = reread()
            if let stop = interruption() { return stop }
            switch result {
            case .value(let result):
                guard result == expected else { return .selectionChanged }
                let finalOwner = ownerMatches()
                if let stop = interruption() { return stop }
                guard finalOwner == true else {
                    return finalOwner == false && ownerConfirmed ? .selectionChanged : .unavailable(.invalidValue)
                }
                return .value(result)
            case .unavailable(let reason) where reason == transient: continue
            case .unavailable(let reason): return .unavailable(reason)
            }
        }
        return .unavailable(transient)
    }

    func captureOrigin(since input: InputStamp = CloseWindowEnvironment.inputStamp()) -> OriginCapture<Origin> {
        var foreground: pid_t?
        func report(_ stage: OriginStage, _ reason: WindowReadFailure? = nil) {
            let ax = reason.map { String(describing: $0) } ?? "-"
            Self.originLog.notice("origin capture unavailable targetPID=\(self.target.pid) targetWindow=\(self.target.id) frontPID=\(foreground ?? 0) stage=\(stage.rawValue, privacy: .public) ax=\(ax, privacy: .public) expired=\(DispatchTime.now() >= self.deadline)")
        }
        guard current() else { report(.captureInactive); return .unavailable(.timedOut) }
        foreground = foregroundPID()
        guard let foreground else { report(.foregroundUnavailable); return .unavailable(.noValue) }
        func reference(_ element: AXUIElement, _ window: Window) -> Origin? {
            guard let app = NSRunningApplication(processIdentifier: window.pid), !app.isTerminated else { report(.applicationGone); return nil }
            guard foregroundPID() == foreground else { report(.foregroundChanged); return nil }
            guard current() else { report(.captureInactive); return nil }
            return Origin(window: window, application: app, element: element, foreground: foreground)
        }
        var pending: (element: AXUIElement, window: Window)?
        func remember(_ element: AXUIElement, _ window: Window) { pending = (element, window) }
        var failedStage: OriginStage?
        var failedRead: WindowReadFailure?
        if let surface = keyboardSurface(onFailure: { failedStage = $0; failedRead = $1 }, onUnlisted: remember) {
            if let window = lookup.identity(of: surface.element, onUnlisted: { remember(surface.element, $0) }) {
                return reference(surface.element, window).map(OriginCapture.value) ?? .unavailable(.invalidValue)
            }
            failedStage = .surfaceIdentity
        }
        guard let failedStage else { return .unavailable(.invalidValue) }
        let failure: OriginFailure
        if let pending, pending.window.pid == foreground {
            failure = .unlisted
        } else if failedStage == .systemFocusedElement, failedRead == .axError(AXError.cannotComplete.rawValue) {
            failure = .system(failedRead)
        } else {
            report(failedStage, failedRead)
            return .unavailable(failedRead ?? .invalidValue)
        }
        let retry = Self.retryOrigin(after: failure, reference: {
            if let pending { return reference(pending.element, pending.window) }
            let app = AXUIElementCreateApplication(foreground)
            guard case .value(let key) = lookup.readElement(app, kAXFocusedWindowAttribute),
                  let window = lookup.identity(of: key), window.pid == foreground else { return nil }
            return reference(key, window)
        }, sameContext: {
            guard Self.inputStamp() == input else { return false }
            guard current(), let live = foregroundPID() else { return nil }
            return live == foreground && Self.inputStamp() == input
        }, ownerMatches: {
            CloseKeyboardOwner.read().map { $0 == foreground }
        }, wait: {
            if let pending { return waitForListing(pending.window, since: input) }
            lookup.waitForFocusPoll()
            return true
        }, reread: { () -> WindowRead<Origin> in
            if pending != nil {
                // Reread the keyboard surface, including the application-level
                // proof for double noValue. Require an explicit number again.
                guard let surface = keyboardSurface(), let window = lookup.identity(of: surface.element, requiringNumber: true),
                      let verified = reference(surface.element, window) else { return .unavailable(.invalidValue) }
                return .value(verified)
            }
            switch lookup.systemFocusedElement() {
            case .unavailable(let reason): return .unavailable(reason)
            case .value(let responder):
                switch lookup.surfaceResolver.surface(containing: responder) {
                case .unavailable(let reason): return .unavailable(reason)
                case .value(let surface):
                    guard let window = lookup.identity(of: surface.element),
                          let verified = reference(surface.element, window) else { return .unavailable(.invalidValue) }
                    return .value(verified)
                }
            }
        })
        switch retry {
        case .value(let recovered):
            Self.originLog.notice("origin capture recovered unlisted=\(failure == .unlisted) frontPID=\(foreground) originWindow=\(recovered.window.id)")
        case .unavailable(let reason):
            report(failure == .unlisted ? .retryUnlistedWindow : .retryAfterCannotComplete, reason)
        case .selectionChanged:
            report(.selectionChangedDuringRetry)
        }
        return retry
    }

    func canRestore(_ origin: Origin) -> Bool {
        guard current(), origin.window.pid == origin.foreground,
              !origin.application.isTerminated,
              NSRunningApplication(processIdentifier: origin.window.pid)?.isEqual(origin.application) == true,
              !origin.application.isHidden, origin.window.isOnScreen(),
              lookup.identity(of: origin.element) == origin.window else { return false }
        switch lookup.readBoolean(origin.element, kAXMinimizedAttribute) {
        case .value(false), .unavailable(.unsupported), .unavailable(.noValue): return current()
        default: return false
        }
    }

    /// Check immediately before each activation write. Already-focused returns need no dialog IPC.
    static func focusForReturn(readDialog: @escaping () -> Bool?,
                               focus: (_ dialogAllowsWrite: () -> Bool) -> Bool) -> CloseFocusResult {
        var denial: CloseFocusResult?
        let focused = focus {
            switch readDialog() {
            case true: denial = .prompt
            case nil: denial = .unconfirmed
            case false: return true
            }
            return false
        }
        return denial ?? (focused ? .restored : .restoreFailed)
    }

    func restore(_ origin: Origin, beforeFirstWrite: () -> Bool = { true },
                 permitsWrite: @escaping @Sendable () -> Bool,
                 while permitted: () -> Bool) -> CloseFocusResult {
        guard permitted(), canRestore(origin) else { observationDetail = "restore.originOrPermission"; return .restoreFailed }
        let pointer = PointerWindow(target: origin.window, until: deadline, canContinue: current)
        var firstWriteDenied = false
        let result = Self.focusForReturn(readDialog: { self.activeDialog(includingTarget: true) }) { dialogAllowsWrite in
            pointer.focus(while: { current() && permitted() }, permitsActivation: {
                guard canRestore(origin), dialogAllowsWrite() else { return false }
                if returnWrites == 0 && !beforeFirstWrite() {
                    firstWriteDenied = true
                    return false
                }
                return permitted()
            }, permitsWrite: permitsWrite, willWrite: { _ in returnWrites += 1 })
        }
        if firstWriteDenied { return .unconfirmed }
        guard result == .restored else {
            if result == .restoreFailed { observationDetail = "restore.focusAfter\(returnWrites)Writes" }
            return result
        }
        // The AX responder can settle before NSWorkspace publishes its matching frontmost app.
        // Recheck both on the remaining deadline; never repeat the activation to produce agreement.
        while current() && permitted() {
            if foregroundPID() == origin.foreground,
               let surface = keyboardSurface(), CFEqual(surface.element, origin.element),
               lookup.identity(of: surface.element) == origin.window,
               foregroundPID() == origin.foreground {
                return current() && permitted() ? .restored : .restoreFailed
            }
            lookup.waitForFocusPoll()
        }
        observationDetail = "restore.exactOriginReadback"
        return .restoreFailed
    }

    func targetSnapshot() -> TargetSnapshot {
        let element: AXUIElement?
        if let focused = keyboardSurface(), lookup.identity(of: focused.element) == target {
            // A key panel may be absent from AXWindows. Retain its own AX surface, never its parent.
            element = focused.element
        } else {
            element = lookup.surface(in: AXUIElementCreateApplication(target.pid), matching: target,
                                     requireCompleteInventory: true)?.element
        }
        let visible = visibleDocumentWindowIDs()
        let tabs = element.flatMap { tabState(in: $0) }
        let nativePair = element.flatMap { window in tabs.flatMap { nativeTabPair(in: window, tabs: $0) } }
        return TargetSnapshot(window: target, application: NSRunningApplication(processIdentifier: target.pid),
                              element: element, wasOnScreen: target.isOnScreen(), tabs: tabs,
                              visibleWindows: visible, nativePair: nativePair, observedWindows: observedWindows(visible: visible))
    }

    /// An AX notification may arrive with a temporarily unresponsive window. Freeze the raw
    /// AX references after the close evidence so this optional observer aid never delays it.
    private func observedWindows(visible: Set<CGWindowID>?) -> [AXUIElement: Window] {
        guard let visible, current(),
              case .value(let windows) = lookup.elements(AXUIElementCreateApplication(target.pid), kAXWindowsAttribute)
        else { return [:] }
        var result: [AXUIElement: Window] = [:]
        var ids = Set<CGWindowID>()
        for element in windows {
            guard current() else { break }
            guard lookup.owner(of: element) == target.pid, case .value(kAXWindowRole) = lookup.readRole(element),
                  case .value(let number) = lookup.readWindowNumber(of: element), visible.contains(number) else { continue }
            guard ids.insert(number).inserted, result[element] == nil else { return [:] }
            result[element] = Window(id: number, pid: target.pid)
        }
        return result
    }

    /// Native tabbing can replace the WindowServer ID. A same-process window becoming key
    /// is insufficient: require the actual surviving tab objects or their previously known AX window.
    func tabSuccessor(since snapshot: TargetSnapshot) -> Window? {
        guard let tabs = snapshot.tabs, tabs.tabs.count > 1,
              let application = snapshot.application, !application.isTerminated,
              NSRunningApplication(processIdentifier: target.pid)?.isEqual(application) == true,
              let focused = keyboardSurface(), focused.kind == .window,
              let window = lookup.identity(of: focused.element), window.pid == target.pid,
              window != target else { return nil }
        // This check also runs on a later gesture. A re-shown old window ends the proof
        // even if the target application still exposes some of the same tab objects.
        let presence = targetPresence()
        guard presence == .offscreen || presence == .destroyed else { return nil }
        if let remaining = tabState(in: focused.element) {
            return remaining.closedSelectedTab(from: tabs, allowReplacedGroup: true) && current() ? window : nil
        }
        guard tabs.tabs.count == 2, hasNoNativeTabGroup(in: focused.element) else { return nil }
        if let pair = snapshot.nativePair, presence == .destroyed, pair.candidates.contains(window.id),
           case .value(kAXStandardWindowSubrole) = lookup.readString(focused.element, kAXSubroleAttribute),
           case .value(let title) = lookup.readString(focused.element, kAXTitleAttribute),
           let inventory = nativeWindowInventory(), pair.matches(survivor: window.id, title: title, after: inventory),
           keyboardPermitsReturn(from: window), current() { return window }
        return nil
    }

    private func nativeTabPair(in window: AXUIElement, tabs: CloseWindowTabs<AXUIElement>) -> NativeWindowTabPair? {
        guard tabs.tabs.count == 2, case .value(kAXStandardWindowSubrole) = lookup.readString(window, kAXSubroleAttribute),
              case .value(kAXTabGroupRole) = lookup.readRole(tabs.group),
              case .value(let parent) = lookup.readElement(tabs.group, kAXParentAttribute), CFEqual(parent, window),
              case .value(let selected) = lookup.readElement(tabs.group, kAXValueAttribute), CFEqual(selected, tabs.selected),
              let other = tabs.tabs.first(where: { !CFEqual($0, selected) }) else { return nil }
        for tab in [selected, other] {
            guard lookup.owner(of: tab) == target.pid, case .value(kAXRadioButtonRole) = lookup.readRole(tab),
                  case .value("AXTabButton") = lookup.readString(tab, kAXSubroleAttribute),
                  case .value(let tabWindow) = lookup.readElement(tab, kAXWindowAttribute), CFEqual(tabWindow, window)
            else { return nil }
        }
        guard case .value(let windowTitle) = lookup.readString(window, kAXTitleAttribute),
              case .value(let selectedTitle) = lookup.readString(selected, kAXTitleAttribute),
              case .value(let otherTitle) = lookup.readString(other, kAXTitleAttribute),
              let inventory = nativeWindowInventory(), current() else { return nil }
        return NativeWindowTabPair(target: target.id, windowTitle: windowTitle, selectedTitle: selectedTitle,
            otherTitle: otherTitle, before: inventory,
            allowFinderFrameTransfer: NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier == "com.apple.finder")
    }

    private func nativeWindowInventory() -> NativeWindowTabPair.Inventory? {
        guard current(), let records = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [NSDictionary],
              !records.isEmpty, case .value(let windows) = lookup.elements(AXUIElementCreateApplication(target.pid), kAXWindowsAttribute)
        else { return nil }
        var list = [NativeWindowTabPair.Record]()
        for record in records {
            guard let owner = record[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            guard owner == target.pid else { continue }
            guard let layer = record[kCGWindowLayer as String] as? Int else { return nil }
            guard layer == 0 else { continue }
            guard let id = record[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = record[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), !frame.isNull, !frame.isInfinite else { return nil }
            guard let visible = Window.visibility(in: record) else { return nil }
            list.append(.init(id: id, frame: frame, visible: visible))
        }
        var ax = Set<CGWindowID>()
        for window in windows {
            if isFinderDesktop(window) { continue }
            guard lookup.owner(of: window) == target.pid, case .value(let number) = lookup.readWindowNumber(of: window),
                  ax.insert(number).inserted else { return nil }
        }
        return current() ? .init(windows: list, ax: ax) : nil
    }

    private func hasNoNativeTabGroup(in window: AXUIElement) -> Bool {
        switch lookup.elements(window, kAXTabsAttribute) {
        case .value(let tabs) where !tabs.isEmpty: return false
        case .value, .unavailable(.unsupported), .unavailable(.noValue): break
        case .unavailable: return false
        }
        guard case .value(let children) = lookup.elements(window, kAXChildrenAttribute) else { return false }
        for child in children {
            guard case .value(let role) = lookup.readRole(child), role != kAXTabGroupRole else { return false }
        }
        return current()
    }

    private func visibleDocumentWindowIDs() -> Set<CGWindowID>? {
        guard current(), let records = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
            as? [NSDictionary], !records.isEmpty else { return nil }
        var ids = Set<CGWindowID>()
        for record in records {
            guard let owner = record[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            guard owner == target.pid else { continue }
            guard let layer = record[kCGWindowLayer as String] as? Int,
                  let number = record[kCGWindowNumber as String] as? CGWindowID else { return nil }
            if layer == 0 { ids.insert(number) }
        }
        return current() ? ids : nil
    }

    /// A retained backing window is not evidence of closing by itself. Require the original
    /// window to have left the app's AX window inventory as well, with no indication of minimization.
    private func retiredFromAccessibility(_ original: AXUIElement) -> Bool {
        let app = AXUIElementCreateApplication(target.pid)
        guard case .value(let windows) = lookup.elements(app, kAXWindowsAttribute),
              !windows.contains(original) else { return false }
        for window in windows {
            guard lookup.owner(of: window) == target.pid, case .value(let role) = lookup.readRole(window) else { return false }
            if role == kAXScrollAreaRole && isFinderDesktop(window) { continue }
            guard WindowSurfaceKind(role: role) != nil, case .value(let number) = lookup.readWindowNumber(of: window),
                  number != target.id
            else { return false }
        }
        switch lookup.readBoolean(original, kAXMinimizedAttribute) {
        case .value(false), .unavailable(.axError(AXError.invalidUIElement.rawValue)): return current()
        default: return false
        }
    }

    func effect(since snapshot: TargetSnapshot, allowRetainedExit: Bool = false) -> Effect {
        observationDetail = "effect.invalidSnapshot"
        guard current(), snapshot.window == target, snapshot.wasOnScreen,
              let application = snapshot.application, !application.isTerminated, !application.isHidden,
              NSRunningApplication(processIdentifier: target.pid)?.isEqual(application) == true else { return .unavailable }
        if targetOwnsKeyboardSheet() { return .dialog }
        // If another window has become key while CG still lists the target, include that target.
        // A withdrawing target may still deliver its queued action or present a save sheet.
        switch activeDialog(includingTarget: true) {
        case true: return .dialog
        case false: break
        default:
            if !observationDetail.hasPrefix("desktop.") { observationDetail = dialogFailure?.description ?? "dialog.unknown" }
            return .unavailable
        }
        let presence = targetPresence()
        guard current() else { observationDetail = "presence.deadline"; return .unavailable }
        guard let original = snapshot.element else { observationDetail = "snapshot.noAXWindow"; return .unavailable }
        observationDetail = "presence.\(presence)"
        switch presence {
        case .visible:
            guard lookup.identity(of: original) == target else { return .unavailable }
            if let previous = snapshot.tabs, previous.tabs.count > 1,
               let now = tabState(in: original), now.closedSelectedTab(from: previous), current() { return .tabChanged }
            return current() ? .unchanged : .unavailable
        case .destroyed, .offscreen:
            if tabSuccessor(since: snapshot) != nil { return .tabChanged }
            if let denial = presence.exitDenial(allowRetained: allowRetainedExit, retiredFromAX: retiredFromAccessibility(original),
                visibleBefore: snapshot.visibleWindows, visibleAfter: visibleDocumentWindowIDs(),
                hadMultipleTabs: (snapshot.tabs?.tabs.count ?? 0) > 1, keyless: hasNoKeyWindow()) {
                observationDetail = "\(denial.rawValue).tabs\(snapshot.tabs?.tabs.count ?? 0).native\(snapshot.nativePair != nil).\(observationDetail)"
                return .unavailable
            }
            observationDetail = "exit.\(presence)"
            return current() ? .closed : .unavailable
        case .unknown: return .unavailable
        }
    }

    func targetPresence() -> CloseWindowPresence {
        guard current() else { return .unknown }
        return CloseWindowPresence.read(target,
            records: CGWindowListCopyWindowInfo(.optionIncludingWindow, target.id) as? [NSDictionary],
            all: { self.current() ? CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [NSDictionary] : nil })
    }

    private func hasDialog(in app: AXUIElement, includingTarget: Bool) -> Bool? {
        let windows: [AXUIElement]
        switch lookup.readElement(app, kAXFocusedWindowAttribute) {
        case .value(let focused):
            // Finder may publish its desktop as focused while independently listing a dialog.
            if case .value(let role) = lookup.readRole(focused), WindowSurfaceKind(role: role) == nil {
                guard let all = dialogValue(lookup.elements(app, kAXWindowsAttribute), "AXWindows") else { return nil }
                let desktops = all.filter(isFinderDesktop)
                guard desktops.count == 1, isDesktopResponder(focused, desktop: desktops[0]) else {
                    dialogFailure = .unrecognizedSurface
                    return nil
                }
                windows = all
            } else { windows = [focused] }
        case .unavailable(.noValue):
            guard let all = dialogValue(lookup.elements(app, kAXWindowsAttribute), "AXWindows") else { return nil }
            windows = all
        case .unavailable(let reason):
            dialogFailure = .attribute(kAXFocusedWindowAttribute, reason)
            return nil
        }
        return Self.hasDialog(in: windows, state: dialogState(of:), additionalTarget: {
            includingTarget ? self.visibleDialogTarget(in: app, among: windows) : .value(nil)
        })
    }

    /// Selecting the origin can change AXFocusedWindow before a sheet appears on the close target.
    /// Check both surfaces, reading each only once per write.
    static func hasDialog<Element: Equatable>(in windows: [Element], state: (Element) -> Bool?,
                                              additionalTarget: () -> WindowRead<Element?>) -> Bool? {
        var complete = true
        for window in windows {
            switch state(window) {
            case true: return true
            case nil: complete = false
            case false: break
            }
        }
        switch additionalTarget() {
        case .value(let target?) where !windows.contains(target):
            switch state(target) {
            case true: return true
            case nil: return nil
            case false: break
            }
        case .value: break
        case .unavailable: return nil
        }
        return complete ? false : nil
    }

    private func visibleDialogTarget(in app: AXUIElement, among windows: [AXUIElement]) -> WindowRead<AXUIElement?> {
        if let dialogTarget, lookup.identity(of: dialogTarget) == target { return .value(dialogTarget) }
        if let matched = windows.first(where: { lookup.match($0, to: target, requiringNumber: true, geometryMatches: { false }) != nil }) {
            dialogTarget = matched
            return .value(matched)
        }
        switch targetPresence() {
        case .offscreen, .destroyed: return .value(nil)
        case .unknown:
            dialogFailure = .unknownPresence
            return .unavailable(.invalidValue)
        case .visible:
            guard let surface = lookup.surface(in: app, matching: target, requireCompleteInventory: true) else {
                // A failed inventory read is not evidence that an AX window was withdrawn.
                let absent: Bool
                if case .value(let list) = lookup.elements(app, kAXWindowsAttribute) {
                    absent = list.allSatisfy { item in
                        if isFinderDesktop(item) { return true }
                        guard lookup.owner(of: item) == target.pid,
                              case .value(let number) = lookup.readWindowNumber(of: item) else { return false }
                        return number != target.id
                    }
                } else { absent = false }
                dialogFailure = absent && current() ? .visibleWithoutAXMatch : .incompleteAXMatch
                return .unavailable(.noValue)
            }
            dialogTarget = surface.element
            return .value(surface.element)
        }
    }

    private func dialogState(of window: AXUIElement) -> Bool? {
        guard let role = dialogValue(lookup.readRole(window), "AXRole") else { return nil }
        if role == kAXSheetRole { return true }
        if role == kAXScrollAreaRole && isFinderDesktop(window) { return false }
        guard role == kAXWindowRole else { dialogFailure = .unexpectedRole(role); return nil }
        let modal = lookup.readBoolean(window, kAXModalAttribute)
        if case .value(true) = modal { return true }
        guard let subrole = dialogValue(lookup.readString(window, kAXSubroleAttribute), "AXSubrole") else { return nil }
        if subrole == kAXDialogSubrole || subrole == kAXSystemDialogSubrole { return true }
        guard let children = dialogValue(lookup.elements(window, kAXChildrenAttribute), "AXChildren") else { return nil }
        for child in children {
            guard let childRole = dialogValue(lookup.readRole(child), "AXChildRole") else { return nil }
            if childRole == kAXSheetRole { return true }
        }
        guard dialogValue(modal, "AXModal") == false else { return nil }
        return false
    }

    private func tabState(in window: AXUIElement) -> CloseWindowTabs<AXUIElement>? {
        switch lookup.elements(window, kAXTabsAttribute) {
        case .value(let list) where !list.isEmpty: return selectedTabs(in: window, tabs: list)
        case .value, .unavailable(.unsupported), .unavailable(.noValue): break
        case .unavailable: return nil
        }

        guard case .value(let children) = lookup.elements(window, kAXChildrenAttribute) else { return nil }
        var groups: [AXUIElement] = []
        var toolbars: [AXUIElement] = []
        for child in children {
            guard case .value(let role) = lookup.readRole(child) else { return nil }
            if role == kAXTabGroupRole { groups.append(child) }
            if role == kAXToolbarRole { toolbars.append(child) }
        }
        guard groups.count <= 1 else { return nil }
        if let group = groups.first {
            switch lookup.elements(group, kAXTabsAttribute) {
            case .value(let list) where !list.isEmpty: return selectedTabs(in: group, tabs: list)
            case .value, .unavailable(.unsupported), .unavailable(.noValue): break
            case .unavailable: return nil
            }
        }

        guard toolbars.count == 1, let toolbar = toolbars.first else { return nil }
        return CloseToolbarTabs.read(toolbar: toolbar, children: {
            guard case .value(let list) = self.lookup.elements($0, kAXChildrenAttribute) else { return nil }
            return list
        }, role: {
            guard case .value(let role) = self.lookup.readRole($0) else { return nil }
            return role
        }, subrole: {
            guard case .value(let subrole) = self.lookup.readString($0, kAXSubroleAttribute) else { return nil }
            return subrole
        }, belongsToWindow: { tab in
            guard case .value(let owner) = self.lookup.readElement(tab, kAXWindowAttribute) else { return false }
            return CFEqual(owner, window)
        }, selection: radioValue)
    }

    private func selectedTabs(in group: AXUIElement, tabs: [AXUIElement]) -> CloseWindowTabs<AXUIElement>? {
        guard !tabs.isEmpty, Set(tabs).count == tabs.count else { return nil }
        let selected: AXUIElement
        switch lookup.elements(group, kAXSelectedChildrenAttribute) {
        case .value(let children):
            guard children.count == 1, let item = children.first, tabs.contains(item) else { return nil }
            selected = item
        case .unavailable(.unsupported), .unavailable(.noValue):
            if case .value(let value) = lookup.readElement(group, kAXValueAttribute), tabs.contains(value) {
                selected = value
            } else {
                var matches: [AXUIElement] = []
                for tab in tabs {
                    guard let isSelected = tabIsSelected(tab) else { return nil }
                    if isSelected { matches.append(tab) }
                }
                guard matches.count == 1, let item = matches.first else { return nil }
                selected = item
            }
        case .unavailable: return nil
        }
        return current() ? CloseWindowTabs(group: group, tabs: tabs, selected: selected) : nil
    }

    private func tabIsSelected(_ tab: AXUIElement) -> Bool? {
        switch lookup.readBoolean(tab, kAXSelectedAttribute) {
        case .value(let selected): return selected
        case .unavailable(.noValue), .unavailable(.unsupported):
            // AppKit tab controls can report their selection as a radio button value.
            guard case .value(kAXRadioButtonRole) = lookup.readRole(tab) else { return nil }
            return radioValue(tab)
        case .unavailable: return nil
        }
    }

    private func radioValue(_ tab: AXUIElement) -> Bool? {
        guard case .value(let value) = lookup.readAttribute(tab, kAXValueAttribute),
              CFGetTypeID(value) == CFNumberGetTypeID() || CFGetTypeID(value) == CFBooleanGetTypeID(),
              let flag = value as? NSNumber, flag == 0 || flag == 1 else { return nil }
        return flag.boolValue
    }
}

/// Same optional, read-only keyboard-owner query exercised in build 38. Without it an absent
/// system responder cannot prove that the menu-bar owner is also the keyboard owner.
private enum CloseKeyboardOwner {
    private typealias ReadFocus = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32
    private typealias ReadPID = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<pid_t>) -> Int32
    private static let functions: (ReadFocus, ReadPID)? = {
        guard let image = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(image) }
        guard let focus = dlsym(image, "SLPSGetKeyFocusProcess"), let pid = dlsym(image, "GetProcessPID") else { return nil }
        return (unsafeBitCast(focus, to: ReadFocus.self), unsafeBitCast(pid, to: ReadPID.self))
    }()

    static func read() -> pid_t? {
        guard let (focus, resolvePID) = functions else { return nil }
        var serial: UInt64 = 0
        var connection = (UInt64(0), UInt64(0))
        var pid: pid_t = 0
        guard focus(&serial, &connection) == 0, serial != 0, resolvePID(&serial, &pid) == 0, pid > 0 else { return nil }
        return pid
    }
}
