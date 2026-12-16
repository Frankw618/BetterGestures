import AppKit
import ApplicationServices
import Synchronization
import os

/// A ready task wakes immediately. Only an outstanding task needs a periodic generation
/// check, since cancellation can originate outside the queue that owns its DispatchGroup.
func waitForAction(_ group: DispatchGroup, until deadline: DispatchTime, while isCurrent: () -> Bool) -> GestureOutcome? {
    var ready = false
    while true {
        let now = DispatchTime.now()
        if now >= deadline { return .timedOut }
        if !isCurrent() { return .cancelled }
        if ready { return nil }
        ready = group.wait(timeout: min(deadline, now + .milliseconds(15))) == .success
    }
}

/// A stalled system query can finish on its own queue. Its caller only waits through the action budget.
func captureBeforeDeadline<Value: Sendable>(on queue: DispatchQueue, until deadline: DispatchTime,
                                            while isCurrent: @escaping @Sendable () -> Bool = { true },
                                            read: @escaping @Sendable () -> Value?) -> @Sendable () -> Value? {
    let result = OSAllocatedUnfairLock<Value?>(initialState: nil)
    let done = DispatchGroup()
    queue.async(group: done) {
        guard DispatchTime.now() < deadline, isCurrent() else { return }
        let value = read()
        result.withLock { $0 = value }
    }
    return {
        guard waitForAction(done, until: deadline, while: isCurrent) == nil else { return nil }
        return result.withLock { $0 }
    }
}

/// At gesture time remember the WindowServer windows covering the point, in front-to-back order.
/// A transparent or click-through overlay can cover the point without receiving the mouse event.
struct PendingWindowShortcut: Sendable {
    struct Window: Hashable, Sendable {
        let id: CGWindowID
        let pid: pid_t

        // A closed panel can keep its AX element after it has been ordered off screen.
        // Query only the captured window by ID.
        func isOnScreen(info: (CGWindowID) -> [NSDictionary]? = {
            CGWindowListCopyWindowInfo(.optionIncludingWindow, $0) as? [NSDictionary]
        }, onUnlisted: () -> Void = {}) -> Bool {
            guard let records = info(id) else { return false }
            // A newly shown AX window can precede its WindowServer record. Neither
            // an offscreen record nor a conflicting reply is an empty listing.
            if records.isEmpty { onUnlisted(); return false }
            guard records.count == 1, let record = records.first else { return false }
            return verifiedVisibility(in: record) == true
        }

        func verifiedVisibility(in record: NSDictionary) -> Bool? {
            guard listedWindow(record) == self else { return nil }
            return Self.visibility(in: record)
        }

        /// Quartz omits this key for offscreen windows. Numeric values cannot prove visibility.
        static func visibility(in record: NSDictionary) -> Bool? {
            guard let raw = record[kCGWindowIsOnscreen as String] else { return false }
            guard CFGetTypeID(raw as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
            return (raw as! Bool)
        }
    }

    enum CaptureFailure: Error { case unavailable, changed }

    /// Reconcile the callback's stack with the single AppKit mouse hit, both at the original
    /// coordinate. A preceding queued close may have exposed a new window before AppKit ran.
    static func frozenTarget(original: [Window], hit: CGWindowID?, current: @autoclosure () -> [Window]?)
        -> Result<Window, CaptureFailure> {
        guard let hit, let current = current() else { return .failure(.unavailable) }
        guard let index = original.firstIndex(where: { $0.id == hit }),
              sameStack(original, current, through: index) else { return .failure(.changed) }
        return .success(original[index])
    }

    static func captureTarget(at point: CGPoint, original: [Window], until deadline: DispatchTime,
                              while isCurrent: @escaping @Sendable () -> Bool = { true },
                              trace: RouteTrace? = nil,
                              hit: @escaping @MainActor @Sendable (CGPoint) -> CGWindowID? = interactiveWindow(at:),
                              info: @escaping @Sendable (CGWindowListOption, CGWindowID) -> [NSDictionary]? = windowInfo)
        -> @Sendable () -> Result<Window, CaptureFailure>? {
        captureOnMain(until: deadline, while: isCurrent) {
            trace?.mark("hit.begin")
            let window = hit(point)
            trace?.mark(window == nil ? "hit.none" : "hit.end")
            return verifiedTarget(at: point, original: original, hit: window,
                           canContinue: { DispatchTime.now() < deadline && isCurrent() }, info: info)
        }
    }

    static func verifiedTarget(at point: CGPoint, original: [Window], hit: CGWindowID?,
                               canContinue: () -> Bool = { true },
                               info: (CGWindowListOption, CGWindowID) -> [NSDictionary]?) -> Result<Window, CaptureFailure> {
        guard let hit, canContinue() else { return .failure(.unavailable) }
        func reconcile(_ records: [NSDictionary]?) -> Result<Window, CaptureFailure> {
            guard canContinue() else { return .failure(.unavailable) }
            return frozenTarget(original: original, hit: hit, current: records.map { windows(at: point, in: $0) })
        }
        // Windows behind the AppKit hit cannot affect the prefix captured at gesture time.
        guard let records = info([.optionOnScreenAboveWindow, .optionIncludingWindow], hit) else {
            guard canContinue() else { return .failure(.unavailable) }
            return reconcile(info(.optionOnScreenOnly, kCGNullWindowID))
        }
        let result = reconcile(records)
        guard case .success = result else { return result }
        // Including a relative window can also return an offscreen window. Core Graphics
        // documents an absent kCGWindowIsOnscreen as offscreen. A malformed value has no
        // visibility meaning; only then use the old on-screen inventory after a matching prefix.
        guard let record = records.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == hit }) else { return .failure(.changed) }
        guard let visible = Window.visibility(in: record) else {
            guard canContinue() else { return .failure(.unavailable) }
            return reconcile(info(.optionOnScreenOnly, kCGNullWindowID))
        }
        return visible ? result : .failure(.changed)
    }

    static func sameStack(_ original: [Window], _ current: [Window], through index: Int?,
                          toolbarHit: CGWindowID? = nil) -> Bool {
        guard let index else { return original == current }
        guard current.prefix(index + 1).elementsEqual(original[...index]) else { return false }
        // Windows below the hit are irrelevant unless another record claims
        // the very same number. That would make the recipient ambiguous.
        let hit = original[index].id
        func duplicate(_ window: Window) -> Bool { window.id == hit || window.id == toolbarHit }
        return !original.dropFirst(index + 1).contains(where: duplicate)
            && !current.dropFirst(index + 1).contains(where: duplicate)
    }

    static func windows(at point: CGPoint) -> [Window]? {
        windowInfo(.optionOnScreenOnly, kCGNullWindowID).map { windows(at: point, in: $0) }
    }

    /// A detached toolbar and its host must both have existed when the gesture was recognized.
    /// The host's content bounds need not cover the toolbar (for example in full screen).
    struct Inventory: Sendable {
        let point: CGPoint
        private(set) var covering: [Window] = []
        private(set) var visible = Set<Window>()

        init?(at point: CGPoint, records: [NSDictionary]) {
            self.point = point
            for record in records {
                guard let window = listedWindow(record) else { continue }
                visible.insert(window)
                if covers(point, record: record) { covering.append(window) }
            }
            guard !covering.isEmpty else { return nil }
        }

        static func read(at point: CGPoint, trace: RouteTrace? = nil) -> Self? {
            guard let records = windowInfo(.optionOnScreenOnly, kCGNullWindowID) else {
                trace?.mark("inventory.failed")
                return nil
            }
            guard let inventory = Self(at: point, records: records) else {
                trace?.mark("inventory.empty")
                return nil
            }
            return inventory
        }

        func matchesHint(_ hint: Window, hit: Window, at livePoint: CGPoint) -> Bool {
            point == livePoint && hit == hint && covering.contains(hit)
        }
    }

    private static func windowInfo(_ options: CGWindowListOption, _ relativeTo: CGWindowID) -> [NSDictionary]? {
        CGWindowListCopyWindowInfo(options, relativeTo) as? [NSDictionary]
    }

    static func windows(at point: CGPoint, in records: [NSDictionary]) -> [Window] {
        records.compactMap { covers(point, record: $0) ? listedWindow($0) : nil }
    }

    private static func listedWindow(_ record: NSDictionary) -> Window? {
        guard let id = record[kCGWindowNumber as String] as? CGWindowID,
              let pid = record[kCGWindowOwnerPID as String] as? pid_t else { return nil }
        return Window(id: id, pid: pid)
    }

    private static func covers(_ point: CGPoint, record: NSDictionary) -> Bool {
        WindowGeometry.frame(in: record)?.contains(point) == true
    }

    static func captureOnMain<Value: Sendable>(until deadline: DispatchTime,
                                               while isCurrent: @escaping @Sendable () -> Bool = { true },
                                               read: @escaping @MainActor @Sendable () -> Value?)
        -> @Sendable () -> Value? {
        captureBeforeDeadline(on: .main, until: deadline, while: isCurrent) {
            MainActor.assumeIsolated { read() }
        }
    }

    @MainActor static func interactiveWindow(at point: CGPoint) -> CGWindowID? {
        ShortcutRoutingPlatform.recordHit()
        // Quartz and AX are top-left based; AppKit's global origin is at the bottom-left
        // of the primary display. This conversion also works on displays above or to its left.
        let screenPoint = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).maxY - point.y)
        let number = NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0)
        return number > 0 ? CGWindowID(exactly: number) : nil
    }
}

/// An auxiliary toolbar can have its own WindowServer number while its AX controls
/// are children of a different, numbered document window. Keep both identities and
/// the original stack; a newly exposed window cannot take over a queued gesture.
struct ToolbarWindowBinding: Sendable {
    typealias Window = PendingWindowShortcut.Window
    static let log = Logger(subsystem: "dev.ozberk.BetterGestures", category: "toolbar-routing")
    let host: Window
    private let hit: Window
    private let point: CGPoint
    private let original: [Window]

    static func capture(hit: Window, at point: CGPoint, original: [Window], until deadline: DispatchTime,
                        while isCurrent: @escaping @Sendable () -> Bool) -> Self? {
        guard original.contains(hit), hit.pid > 0, isCurrent(), DispatchTime.now() < deadline else { return nil }
        let lookup = WindowLookup(until: deadline, canContinue: isCurrent)
        guard let host = lookup.toolbarHost(at: point, for: hit),
              let binding = Self(hit: hit, host: host, point: point, original: original),
              binding.matchesStack(PendingWindowShortcut.windows(at: point)), isCurrent(),
              DispatchTime.now() < deadline else { return nil }
        return binding
    }

    init?(hit: Window, host: Window, point: CGPoint, original: [Window]) {
        guard hit.pid == host.pid, hit != host, let hitIndex = original.firstIndex(of: hit) else { return nil }
        // A detached toolbar can extend beyond its document's frame.
        let hostIndex = original.firstIndex(of: host)
        if let hostIndex, hostIndex <= hitIndex { return nil }
        guard Self.unambiguous(hit, in: original), Self.unambiguous(host, in: original) else { return nil }
        self.hit = hit
        self.host = host
        self.point = point
        self.original = Array(original[...(hostIndex ?? hitIndex)])
    }

    /// An absent host can be detached. If its number occurs, it must
    /// identify exactly one window with the expected owner.
    private static func unambiguous(_ expected: Window, in stack: [Window]) -> Bool {
        var found = false
        for window in stack where window.id == expected.id {
            guard !found, window == expected else { return false }
            found = true
        }
        return true
    }

    func matchesStack(_ current: [Window]?) -> Bool {
        guard let current, original.last != hit || Self.unambiguous(host, in: current) else { return false }
        return PendingWindowShortcut.sameStack(original, current, through: original.indices.last, toolbarHit: hit.id)
    }

    func allowsFocus(key: Window?, originalKey: Window?, unchanged: Bool, requireHost: Bool) -> Bool {
        if key == host { return true }
        guard !requireHost, key == originalKey else { return false }
        // An app without a key window can still be the source of a gesture.
        return key != nil || unchanged
    }

    func stillBound(hitNumber: CGWindowID?, readHost: () -> Window?, readStack: () -> [Window]?) -> Bool {
        let reason: String
        if hitNumber != hit.id { reason = "pointerHitChanged" }
        else if readHost() != host { reason = "hostUnconfirmed" }
        else if !matchesStack(readStack()) { reason = "windowStackChanged" }
        else { return true }
        Self.log.notice("refused toolbar pid=\(hit.pid) hit=\(hit.id) host=\(host.id) stage=\(reason, privacy: .public)")
        return false
    }

    func isCurrent(until deadline: DispatchTime, while isCurrent: @escaping @Sendable () -> Bool) -> Bool {
        let request = MainWindowRequest(deadline: deadline, isCurrent: isCurrent)
        guard let number = request.onMain({ PendingWindowShortcut.interactiveWindow(at: point) }) else { return false }
        let lookup = WindowLookup(until: deadline, canContinue: isCurrent)
        return stillBound(hitNumber: number, readHost: { lookup.toolbarHost(at: point, for: hit) },
                          readStack: { PendingWindowShortcut.windows(at: point) }) && isCurrent() && DispatchTime.now() < deadline
    }
}

/// Starting with the actual AX hit, walk only its parent edges. A toolbar in a
/// webpage, sheet, popover or standalone panel cannot identify another window.
struct ToolbarHostResolver<Element: Equatable> {
    typealias Window = PendingWindowShortcut.Window
    let owner: (Element) -> pid_t?
    let role: (Element) -> WindowRead<String>
    let number: (Element) -> WindowRead<CGWindowID>
    let parent: (Element) -> WindowRead<Element>
    let topLevel: (Element) -> WindowRead<Element>
    let children: (Element) -> WindowRead<[Element]>
    let isDocumentWindow: (Element) -> Bool
    let excludesDirectSurface: () -> Bool
    let canContinue: () -> Bool

    func host(containing element: Element, for hit: Window, via declaredGroup: Element? = nil) -> Window? {
        var visited = [Element]()
        var numbers = Set<CGWindowID>()
        var sawToolbar = false
        var node = element
        for _ in 0..<32 {
            guard canContinue(), !visited.contains(node), owner(node) == hit.pid,
                  case .value(let role) = role(node) else { return nil }
            let id = number(node)
            switch role {
            case kAXWindowRole:
                guard declaredGroup.map(visited.contains) != false,
                      numbers.contains(hit.id), case .value(let host) = id,
                      host != hit.id, numbers.isSubset(of: [hit.id, host]),
                      isDocumentWindow(node), canContinue() else { return nil }
                if sawToolbar {
                    switch topLevel(element) {
                    case .value(let top):
                        if top != node {
                            guard visited.contains(top), case .value(kAXGroupRole) = self.role(top),
                                  declaredGroup == nil || declaredGroup == top else { return nil }
                        }
                    case .unavailable(.noValue), .unavailable(.unsupported): break
                    case .unavailable: return nil
                    }
                } else {
                    guard let declaredGroup, let index = visited.firstIndex(of: declaredGroup),
                          declaresToolbar(for: element, group: declaredGroup, hit: hit),
                          stillConnected(Array(visited[index...]) + [node]) else { return nil }
                }
                guard canContinue(), excludesDirectSurface(), canContinue() else { return nil }
                return Window(id: host, pid: hit.pid)
            case kAXToolbarRole: sawToolbar = true
            case kAXSheetRole, kAXDrawerRole, kAXPopoverRole, kAXMenuRole, kAXMenuBarRole, kAXHelpTagRole,
                 kAXApplicationRole, "AXWebArea":
                return nil
            default: break
            }
            switch id {
            case .value(let number): numbers.insert(number)
            case .unavailable(.noValue), .unavailable(.unsupported): break
            case .unavailable: return nil
            }
            visited.append(node)
            guard canContinue(), case .value(let next) = parent(node) else { return nil }
            node = next
        }
        return nil
    }

    // A native tab strip may sit alongside the toolbar. Only inspect direct
    // children of its own declared AXWindow/AXTopLevelUIElement container.
    private func declaresToolbar(for element: Element, group: Element, hit: Window) -> Bool {
        guard canContinue(), case .value(group) = topLevel(element), case .value(hit.id) = number(group),
              case .value(let items) = children(group) else { return false }
        for child in items.prefix(32) {
            guard canContinue() else { return false }
            if case .value(kAXToolbarRole) = role(child), owner(child) == hit.pid,
               case .value(hit.id) = number(child), case .value(group) = parent(child) { return true }
        }
        return false
    }

    private func stillConnected(_ path: [Element]) -> Bool {
        for (child, expected) in zip(path, path.dropFirst()) {
            guard canContinue(), case .value(expected) = parent(child) else { return false }
        }
        return canContinue()
    }
}

/// A background window is a legitimate mouse target. Track its identity separately from
/// the foreground application used to validate the queued action.
struct PointerClickTarget: Equatable, Sendable {
    let window: CGWindowID?
    let foregroundPID: pid_t?
    let foregroundBundleID: String?

    static func capture(at point: CGPoint, until deadline: DispatchTime,
                        while isCurrent: @escaping @Sendable () -> Bool = { true }) -> @Sendable () -> Self? {
        PendingWindowShortcut.captureOnMain(until: deadline, while: isCurrent) {
            let foreground = NSWorkspace.shared.frontmostApplication
            guard DispatchTime.now() < deadline, isCurrent() else { return nil }
            return Self(window: PendingWindowShortcut.interactiveWindow(at: point),
                        foregroundPID: foreground?.processIdentifier, foregroundBundleID: foreground?.bundleIdentifier)
        }
    }

    /// The AppKit hit may have completed after a window disappeared. Check it against the stack
    /// sampled at gesture time. For unlisted/system surfaces compare the entire available stack.
    func matchesStack(_ original: [PendingWindowShortcut.Window], _ current: [PendingWindowShortcut.Window]?) -> Bool {
        guard let current else { return false }
        let index = original.firstIndex { $0.id == window }
        return PendingWindowShortcut.sameStack(original, current, through: index)
    }
}

/// AX and WindowServer both express window frames in global, top-left screen coordinates.
struct WindowGeometry {
    let window: PendingWindowShortcut.Window
    let frame: CGRect

    static func frame(in record: NSDictionary) -> CGRect? {
        guard let bounds = record[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    /// A reported CG window number is authoritative, including a conflicting number for a sibling.
    static func match(_ target: PendingWindowShortcut.Window, ownerPID: pid_t, windowNumber: WindowRead<CGWindowID>,
                      requiringNumber: Bool = false,
                      geometryMatches: () -> Bool) -> WindowIdentityMatch? {
        guard ownerPID == target.pid else { return nil }
        if case .value(let number) = windowNumber { return number == target.id ? .numbered : nil }
        return !requiringNumber && windowNumber.permitsGeometry && geometryMatches() ? .uniqueGeometry : nil
    }

    private static func uniqueFrame(for target: PendingWindowShortcut.Window, in windows: [Self]) -> CGRect? {
        var targetFrame: CGRect?
        for record in windows where record.window == target {
            guard targetFrame == nil, usable(record.frame) else { return nil }
            targetFrame = record.frame
        }
        guard let targetFrame,
              !windows.contains(where: {
                  $0.window.pid == target.pid && $0.window.id != target.id && $0.frame == targetFrame
              }) else { return nil }
        return targetFrame
    }

    enum Surfaces<Element> {
        case numbered(WindowSurface<Element>)
        case candidates([Element])
    }

    /// Only unnumbered lookups need the initial CG check. Enumerating AX windows and their
    /// children may take time; validate the frame again before matching the candidate frames.
    static func surface<Element>(for target: PendingWindowShortcut.Window, requiringUniqueGeometry: Bool,
                                 initialGeometry: [Self]? = nil,
                                 canContinue: () -> Bool, geometry: () -> [Self]?,
                                 axSurfaces: () -> Surfaces<Element>?, frameOf: (Element) -> CGRect?,
                                 validate: (Element) -> WindowSurface<Element>?) -> WindowSurface<Element>? {
        guard canContinue() else { return nil }
        if requiringUniqueGeometry {
            guard let records = initialGeometry ?? geometry(), uniqueFrame(for: target, in: records) != nil else { return nil }
        }
        guard canContinue(), let surfaces = axSurfaces(), canContinue() else { return nil }
        switch surfaces {
        case .numbered(let surface):
            return requiringUniqueGeometry ? nil : surface
        case .candidates(let candidates):
            guard let records = geometry(), let frame = uniqueFrame(for: target, in: records),
                  let match = uniqueAXWindow(in: candidates, matching: frame, canContinue: canContinue, frameOf: frameOf),
                  let surface = validate(match), canContinue() else { return nil }
            return surface
        }
    }

    private static func uniqueAXWindow<T>(in candidates: [T], matching targetFrame: CGRect,
                                          canContinue: () -> Bool, frameOf: (T) -> CGRect?) -> T? {
        var match: T?
        for candidate in candidates {
            guard canContinue(), let frame = frameOf(candidate), usable(frame) else { return nil }
            if frame == targetFrame {
                guard match == nil else { return nil }
                match = candidate
            }
        }
        return canContinue() ? match : nil
    }

    private static func usable(_ frame: CGRect) -> Bool {
        frame.origin.x.isFinite && frame.origin.y.isFinite &&
        frame.size.width.isFinite && frame.size.height.isFinite &&
        frame.size.width > 0 && frame.size.height > 0 && !frame.isInfinite
    }
}

/// A pending main-thread operation must expire with its originating action.
/// A caller already on main never dispatches back to itself.
struct MainWindowRequest: Sendable {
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

    enum Activation {
        case unavailable, alreadyKey
        case makeKey(@MainActor () -> Void)
    }

    /// The main actor can start ordering a window just as the waiting coordinator
    /// times out. Only the first side to close the gate can start or retire the
    /// write. Report a committed write on the caller's queue even on timeout.
    func activate(reportWrite: () -> Void, prepare: @escaping @MainActor @Sendable () -> Activation) -> Bool {
        let closed = Atomic(false)
        let result: Bool? = onMain {
            switch prepare() {
            case .unavailable: return false
            case .alreadyKey: return true
            case .makeKey(let write):
                guard self.current(), !closed.exchange(true, ordering: .acquiringAndReleasing) else { return false }
                write()
                return true
            }
        }
        if closed.exchange(true, ordering: .acquiringAndReleasing) { reportWrite() }
        return result == true
    }
}

/// AX calls into our own process can synchronously invoke AppKit on the caller's
/// thread. Use the captured window number directly on the main actor instead.
struct LocalWindowFocus: Sendable {
    let id: CGWindowID
    let request: MainWindowRequest

    @MainActor private func window() -> NSWindow? {
        guard request.current(), let window = NSApp?.window(withWindowNumber: Int(id)),
              window.isVisible, !window.isMiniaturized else { return nil }
        return window
    }

    func result() -> WindowFocusResult {
        request.onMain {
            guard let window = self.window() else { return .targetUnavailable }
            return window.isKeyWindow ? .matched : .different
        } ?? .unavailable(.timedOut)
    }

    func activate(since input: CloseWindowEnvironment.InputStamp,
                  permitsWrite: @escaping @Sendable () -> Bool, reportWrite: () -> Void) -> Bool {
        request.activate(reportWrite: reportWrite) {
            guard let window = self.window(), permitsWrite(), CloseWindowEnvironment.inputStamp() == input,
                  self.request.current() else { return .unavailable }
            if window.isKeyWindow { return .alreadyKey }
            return .makeKey {
                window.makeKeyAndOrderFront(nil)
                if !NSApp.isActive, window.isVisible, permitsWrite(),
                   CloseWindowEnvironment.inputStamp() == input, self.request.current() {
                    NSApp.activate()
                }
            }
        }
    }
}

/// All routing uses the one window captured by AppKit. A key window usually needs only
/// the system focused element's top-level surface and its WindowServer identity.
final class PointerWindow {
    private let target: PendingWindowShortcut.Window
    private let app: AXUIElement
    private let lookup: WindowLookup
    private var geometryProof = WindowGeometryProof<AXUIElement>.unread

    init(target: PendingWindowShortcut.Window, until deadline: DispatchTime, canContinue: @escaping @Sendable () -> Bool) {
        self.target = target
        app = AXUIElementCreateApplication(target.pid)
        lookup = WindowLookup(until: deadline, canContinue: canContinue)
    }

    enum ActivationWrite: CaseIterable {
        case makeMain, makeFrontmost, raise

        static func perform(permits: (Self) -> Bool, prepare: (Self) -> Bool = { _ in true },
                            permitsWrite: () -> Bool = { true }, write: (Self) -> AXError) -> Bool {
            for step in allCases {
                guard permits(step), prepare(step), permitsWrite() else { return false }
                // A panel can lack AXMain and still receive the shortcut. Only
                // a stale object or a revoked grant ends the sequence here.
                switch write(step) {
                case .invalidUIElement, .apiDisabled: return false
                default: break
                }
            }
            return true
        }
    }

    /// Recheck the live number and owner, even when the original hit still
    /// covers the pointer. A changed or unnumbered element is never reused.
    private func activationSurface(_ prepared: AXUIElement?) -> WindowSurface<AXUIElement>? {
        if let prepared, lookup.owner(of: prepared) == target.pid,
           case .value(target.id) = lookup.readWindowNumber(of: prepared),
           case .value(kAXWindowRole) = lookup.readRole(prepared), lookup.isCurrent {
            return WindowSurface(element: prepared, kind: .window)
        }
        return lookup.surface(in: app, matching: target)
    }

    func focus(while isCurrent: () -> Bool, forceAppActivation: Bool = false,
               preparedWindow: AXUIElement? = nil, permitsActivation: () -> Bool,
               permitsWrite: @escaping @Sendable () -> Bool = { true },
               beforeRetry: (WindowFocusResult) -> Bool = { _ in true },
               willWrite: (ActivationWrite) -> Void = { _ in },
               missingSurface: () -> Void = {}) -> Bool {
        if target.pid == getpid() {
            // Keep coordinator callbacks on their original queue. Only AppKit
            // access moves to main. Never fall back to the worker's AX writes.
            let local = localFocus
            return WindowFocus.ensure(isCurrent: isCurrent, readFocus: local.result, activate: {
                let input = CloseWindowEnvironment.inputStamp()
                guard permitsActivation(), isCurrent(), lookup.isCurrent else { return false }
                return local.activate(since: input, permitsWrite: permitsWrite) { willWrite(.makeMain) }
            }, beforeRetry: { !Thread.isMainThread && beforeRetry($0) }, wait: lookup.waitForFocusPoll)
        }
        return WindowFocus.ensure(isCurrent: isCurrent, initiallyDifferent: forceAppActivation,
                           readFocus: focusResult, activate: {
            guard let surface = activationSurface(preparedWindow) else { missingSurface(); return false }
            guard let window = containingWindow(for: surface) else { return false }
            let activated = ActivationWrite.perform(permits: { step in
                lookup.isCurrent && (step != .makeMain || target.isOnScreen()) && permitsActivation()
            }, prepare: { step in
                // Permission checks can wait for AX or AppKit. Use the budget left after them.
                lookup.prepare(step == .makeFrontmost ? app : window)
            }, permitsWrite: { permitsWrite() && lookup.isCurrent }, write: { step in
                willWrite(step)
                let status: AXError = switch step {
                case .makeMain:
                    AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
                case .makeFrontmost:
                    AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                case .raise:
                    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                }
                return AccessibilityRevocations.shared.observe(status, current: lookup.isCurrent)
            })
            guard activated, lookup.isCurrent else { return false }
            geometryProof.activationAttempted(on: surface.element)
            return true
        }, beforeRetry: beforeRetry, wait: lookup.waitForFocusPoll)
    }

    private func targetMatch(_ element: AXUIElement, requiringNumber: Bool = false) -> WindowIdentityMatch? {
        lookup.match(element, to: target, requiringNumber: requiringNumber) {
            geometryProof.matches(element) { lookup.surface(in: app, matching: target, requiringUniqueGeometry: true)?.element }
        }
    }

    private var localFocus: LocalWindowFocus {
        LocalWindowFocus(id: target.id, request: .init(deadline: lookup.deadline, isCurrent: lookup.canContinue))
    }

    func isFocused() -> Bool {
        if target.pid == getpid() { return localFocus.result() == .matched }
        return focusResult() == .matched
    }

    private func focusResult() -> WindowFocusResult {
        WindowFocus.evaluate(matches: { targetMatch($0.element) != nil }, systemFocus: lookup.systemFocusedElement,
                             resolver: lookup.surfaceResolver, applicationFocus: { [app, lookup] absence in
            let focus = WindowApplicationFocus(frontmost: { lookup.readBoolean(app, kAXFrontmostAttribute) },
                focusedElement: { lookup.readElement(app, kAXFocusedUIElementAttribute) },
                focusedWindow: { lookup.readElement(app, kAXFocusedWindowAttribute) },
                role: lookup.readRole,
                subrole: { lookup.readString($0, kAXSubroleAttribute) },
                modal: { lookup.readBoolean($0, kAXModalAttribute) },
                minimized: { lookup.readBoolean($0, kAXMinimizedAttribute) })
            return focus.evaluate(absence: absence, targetMatch: targetMatch, isOnScreen: { self.target.isOnScreen() },
                                  sameElement: { CFEqual($0, $1) }, canContinue: { lookup.isCurrent })
        })
    }

    // A sheet or drawer may need its host raised. Only the captured surface can match the
    // subsequent keyboard-focus read.
    private func containingWindow(for surface: WindowSurface<AXUIElement>) -> AXUIElement? {
        if surface.kind == .window { return surface.element }
        guard case .value(let window) = lookup.readElement(surface.element, kAXWindowAttribute),
              case .value(kAXWindowRole) = lookup.readRole(window),
              lookup.owner(of: window) == target.pid else { return nil }
        return window
    }
}
