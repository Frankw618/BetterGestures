import AppKit
import ApplicationServices
import Darwin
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
    struct Window: Equatable, Sendable {
        let id: CGWindowID
        let pid: pid_t

        // A closed panel can keep its AX element after it has been ordered off screen.
        // Query only the captured window by ID.
        func isOnScreen(info: (CGWindowID) -> [NSDictionary]? = {
            CGWindowListCopyWindowInfo(.optionIncludingWindow, $0) as? [NSDictionary]
        }) -> Bool {
            guard let record = info(id)?.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == id })
            else { return false }
            return record[kCGWindowOwnerPID as String] as? pid_t == pid && record[kCGWindowIsOnscreen as String] as? Bool == true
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
                              hit: @escaping @MainActor @Sendable (CGPoint) -> CGWindowID? = interactiveWindow(at:),
                              info: @escaping @Sendable (CGWindowListOption, CGWindowID) -> [NSDictionary]? = windowInfo)
        -> @Sendable () -> Result<Window, CaptureFailure>? {
        captureOnMain(until: deadline, while: isCurrent) {
            verifiedTarget(at: point, original: original, hit: hit(point),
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
        guard let record = records.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == hit }),
              let visible = record[kCGWindowIsOnscreen as String] else { return .failure(.changed) }
        guard CFGetTypeID(visible as CFTypeRef) == CFBooleanGetTypeID() else {
            guard canContinue() else { return .failure(.unavailable) }
            return reconcile(info(.optionOnScreenOnly, kCGNullWindowID))
        }
        return (visible as! Bool) ? result : .failure(.changed)
    }

    static func sameStack(_ original: [Window], _ current: [Window], through index: Int?) -> Bool {
        guard let index else { return original == current }
        return current.prefix(index + 1).elementsEqual(original[...index])
    }

    static func windows(at point: CGPoint) -> [Window]? {
        windowInfo(.optionOnScreenOnly, kCGNullWindowID).map { windows(at: point, in: $0) }
    }

    private static func windowInfo(_ options: CGWindowListOption, _ relativeTo: CGWindowID) -> [NSDictionary]? {
        CGWindowListCopyWindowInfo(options, relativeTo) as? [NSDictionary]
    }

    private static func windows(at point: CGPoint, in records: [NSDictionary]) -> [Window] {
        // IDs, owners and bounds are public metadata. No pixels, titles or screen capture.
        records.compactMap { record in
            guard let bounds = record[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(point),
                  let id = record[kCGWindowNumber as String] as? CGWindowID,
                  let pid = record[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            return Window(id: id, pid: pid)
        }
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

/// A background window is a legitimate mouse target. Remember its identity separately from the
/// foreground app, which receives the global Command transitions.
struct PointerClickTarget: Equatable, Sendable {
    let window: CGWindowID?
    let foregroundPID: pid_t?
    let foregroundBundleID: String?

    static func capture(at point: CGPoint, until deadline: DispatchTime,
                        while isCurrent: @escaping @Sendable () -> Bool = { true },
                        accepting: @escaping @MainActor @Sendable (Self) -> Bool = { _ in true }) -> @Sendable () -> Self? {
        PendingWindowShortcut.captureOnMain(until: deadline, while: isCurrent) {
            let foreground = NSWorkspace.shared.frontmostApplication
            guard DispatchTime.now() < deadline, isCurrent() else { return nil }
            let target = Self(window: PendingWindowShortcut.interactiveWindow(at: point),
                              foregroundPID: foreground?.processIdentifier, foregroundBundleID: foreground?.bundleIdentifier)
            return accepting(target) ? target : nil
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

    /// A reported CG window number is authoritative, including a conflicting number for a sibling.
    static func match(_ target: PendingWindowShortcut.Window, ownerPID: pid_t, windowNumber: CGWindowID?, requiringNumber: Bool = false,
                      geometryMatches: () -> Bool) -> WindowIdentityMatch? {
        guard ownerPID == target.pid else { return nil }
        if let windowNumber { return windowNumber == target.id ? .numbered : nil }
        return !requiringNumber && geometryMatches() ? .uniqueGeometry : nil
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
                                 canContinue: () -> Bool, geometry: () -> [Self]?,
                                 axSurfaces: () -> Surfaces<Element>?, frameOf: (Element) -> CGRect?,
                                 validate: (Element) -> WindowSurface<Element>?) -> WindowSurface<Element>? {
        guard canContinue() else { return nil }
        if requiringUniqueGeometry {
            guard let records = geometry(), uniqueFrame(for: target, in: records) != nil else { return nil }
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

/// A single gesture's AX reads and focus changes share its original dispatch deadline.
final class WindowLookup {
    let deadline: DispatchTime
    let canContinue: @Sendable () -> Bool
    private var batchImplemented = true
    // Optional HIServices export. An unavailable getter never weakens the public geometry proof.
    private typealias GetWindowNumber = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindowNumber: GetWindowNumber? = {
        guard let image = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(image) }
        guard let symbol = dlsym(image, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindowNumber.self)
    }()

    func match(_ window: AXUIElement, to target: PendingWindowShortcut.Window, requiringNumber: Bool = false,
               geometryMatches: () -> Bool) -> WindowIdentityMatch? {
        guard let owner = owner(of: window), owner == target.pid else { return nil }
        let number = windowNumber(of: window)
        guard isCurrent else { return nil }
        return WindowGeometry.match(target, ownerPID: owner, windowNumber: number, requiringNumber: requiringNumber,
                                    geometryMatches: geometryMatches)
    }

    private func windowNumber(of element: AXUIElement) -> CGWindowID? {
        var number = kCGNullWindowID
        guard prepare(element), Self.getWindowNumber?(element, &number) == .success,
              number != kCGNullWindowID else { return nil }
        return number
    }

    init(until deadline: DispatchTime, canContinue: @escaping @Sendable () -> Bool) {
        self.deadline = deadline
        self.canContinue = canContinue
    }

    var isCurrent: Bool { canContinue() }

    private var remainingSeconds: Double {
        let now = DispatchTime.now().uptimeNanoseconds
        let end = deadline.uptimeNanoseconds
        return end > now ? Double(end - now) / 1_000_000_000 : 0
    }

    func systemFocusedElement() -> WindowRead<AXUIElement> {
        ShortcutRoutingPlatform.recordFocus()
        let system = AXUIElementCreateSystemWide()
        return WindowSystemQuery.read(remainingSeconds: remainingSeconds,
            setTimeout: { AXUIElementSetMessagingTimeout(system, $0) == .success },
            isCurrent: { self.isCurrent }, read: { readElement(system, kAXFocusedUIElementAttribute) })
    }

    func prepare(_ element: AXUIElement) -> Bool {
        guard isCurrent else { return false }
        let remaining = Float(remainingSeconds)
        guard remaining > 0 else { return false }
        if remaining >= WindowSystemQuery.messageLimit { return true }
        return AXUIElementSetMessagingTimeout(element, remaining) == .success
    }

    func waitForFocusPoll() {
        Thread.sleep(forTimeInterval: min(0.015, remainingSeconds))
    }

    func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        if case .value(let value) = readAttribute(element, name) { return value }
        return nil
    }

    func readAttribute(_ element: AXUIElement, _ name: String) -> WindowRead<CFTypeRef> {
        guard isCurrent else { return .unavailable(.timedOut) }
        guard prepare(element) else { return .unavailable(.axError(AXError.cannotComplete.rawValue)) }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        guard isCurrent else { return .unavailable(.timedOut) }
        return .attribute(error: error, value: value)
    }

    func readElement(_ element: AXUIElement, _ name: String) -> WindowRead<AXUIElement> {
        switch readAttribute(element, name) {
        case .value(let value):
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return .unavailable(.invalidValue) }
            return .value(value as! AXUIElement)
        case .unavailable(let reason): return .unavailable(reason)
        }
    }

    func elements(_ element: AXUIElement, _ name: String) -> WindowRead<[AXUIElement]> {
        switch readAttribute(element, name) {
        case .value(let value):
            guard CFGetTypeID(value) == CFArrayGetTypeID(), let children = value as? [AnyObject],
                  children.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }) else {
                return .unavailable(.invalidValue)
            }
            return .value(children.map { $0 as! AXUIElement })
        case .unavailable(let reason): return .unavailable(reason)
        }
    }

    func readRole(_ element: AXUIElement) -> WindowRead<String> {
        readString(element, kAXRoleAttribute)
    }

    func readString(_ element: AXUIElement, _ name: String) -> WindowRead<String> {
        readAttribute(element, name).string
    }

    func readBoolean(_ element: AXUIElement, _ name: String) -> WindowRead<Bool> {
        readAttribute(element, name).boolean
    }

    var surfaceResolver: WindowSurfaceResolver<AXUIElement> {
        .init(role: readRole, elementAttribute: readElement, hasDirectChild: { window, child in
            switch self.readAttribute(window, kAXChildrenAttribute) {
            case .value(let value):
                guard CFGetTypeID(value) == CFArrayGetTypeID(), let children = value as? [AnyObject],
                      children.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }) else {
                    return .unavailable(.invalidValue)
                }
                return .value(children.contains { CFEqual($0, child) })
            case .unavailable(let reason): return .unavailable(reason)
            }
        }, canContinue: { self.isCurrent })
    }

    func owner(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard prepare(element), AXUIElementGetPid(element, &pid) == .success, isCurrent else { return nil }
        return pid
    }

    /// Some AX servers implement only the individual reads, or omit a value in a batch.
    func pair<Result>(_ element: AXUIElement, _ first: String, _ second: String,
                      decode: (CFTypeRef, CFTypeRef) -> Result?) -> Result? {
        if batchImplemented {
            guard prepare(element) else { return nil }
            var raw: CFArray?
            let error = AXUIElementCopyMultipleAttributeValues(element, [first, second] as CFArray, [], &raw)
            switch error {
            case .success:
                if let values = raw as? [AnyObject], values.count == 2,
                   let result = decode(values[0], values[1]) { return result }
            case .notImplemented:
                batchImplemented = false
            case .attributeUnsupported, .noValue, .illegalArgument, .failure:
                break
            default:
                return nil
            }
        }
        guard let a = attribute(element, first), let b = attribute(element, second) else { return nil }
        return decode(a, b)
    }

    /// AXWindows may omit an attached sheet or drawer. Look only at window surfaces and
    /// their attached surfaces. Controls inside the document do not select the recipient.
    func surface(in app: AXUIElement, matching target: PendingWindowShortcut.Window,
                 requiringUniqueGeometry: Bool = false, requireCompleteInventory: Bool = false) -> WindowSurface<AXUIElement>? {
        WindowGeometry.surface(for: target, requiringUniqueGeometry: requiringUniqueGeometry,
            canContinue: { isCurrent }, geometry: { ownedGeometry(for: target.pid) },
            axSurfaces: { surfaces(in: app, target: target, requiringUniqueGeometry: requiringUniqueGeometry,
                                   requireCompleteInventory: requireCompleteInventory) },
            frameOf: frame, validate: { element in
                guard self.match(element, to: target, geometryMatches: { true }) != nil,
                      case .value(let role) = self.readRole(element),
                      let kind = WindowSurfaceKind(role: role) else { return nil }
                return WindowSurface(element: element, kind: kind)
            })
    }

    private func surfaces(in app: AXUIElement, target: PendingWindowShortcut.Window,
                          requiringUniqueGeometry: Bool, requireCompleteInventory: Bool) -> WindowGeometry.Surfaces<AXUIElement>? {
        ShortcutRoutingPlatform.recordWindowListRead()
        guard case .value(let windows) = elements(app, kAXWindowsAttribute) else { return nil }
        func numberedSurface(_ element: AXUIElement) -> WindowSurface<AXUIElement>? {
            guard windowNumber(of: element) == target.id, owner(of: element) == target.pid,
                  case .value(let role) = readRole(element), let kind = WindowSurfaceKind(role: role) else { return nil }
            return .init(element: element, kind: kind)
        }
        if !requiringUniqueGeometry {
            for window in windows {
                guard isCurrent else { return nil }
                if let match = numberedSurface(window) { return .numbered(match) }
            }
        }
        var candidates = windows
        for window in windows {
            guard isCurrent else { return nil }
            let children: [AXUIElement]
            switch elements(window, kAXChildrenAttribute) {
            case .value(let value): children = value
            case .unavailable: if requireCompleteInventory { return nil }; children = []
            }
            for child in children {
                guard isCurrent else { return nil }
                guard case .value(let role) = readRole(child) else {
                    if requireCompleteInventory { return nil }
                    continue
                }
                guard let kind = WindowSurfaceKind(role: role),
                      kind == .sheet || kind == .drawer else { continue }
                if !requiringUniqueGeometry, let match = numberedSurface(child) { return .numbered(match) }
                if !candidates.contains(where: { CFEqual($0, child) }) { candidates.append(child) }
            }
        }
        return .candidates(candidates)
    }

    private func ownedGeometry(for pid: pid_t) -> [WindowGeometry]? {
        guard isCurrent, let records = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID)
            as? [NSDictionary] else { return nil }
        // Include offscreen siblings: a hidden window may occupy the same frame.
        var owned: [WindowGeometry] = []
        for record in records where record[kCGWindowOwnerPID as String] as? pid_t == pid {
            guard let bounds = record[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  let id = record[kCGWindowNumber as String] as? CGWindowID else { return nil }
            owned.append(WindowGeometry(window: .init(id: id, pid: pid), frame: frame))
        }
        return owned
    }

    private func frame(_ window: AXUIElement) -> CGRect? {
        pair(window, kAXPositionAttribute, kAXSizeAttribute) { position, size in
            guard CFGetTypeID(position) == AXValueGetTypeID(),
                  CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero
            var extent = CGSize.zero
            guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
            return CGRect(origin: origin, size: extent)
        }
    }

    /// Inverse of the pointer hit lookup, for a surface obtained from the keyboard focus.
    /// With no AX window number, prove a unique match in both complete owner inventories.
    func identity(of surface: AXUIElement) -> PendingWindowShortcut.Window? {
        guard let pid = owner(of: surface), pid > 0 else { return nil }
        if let number = windowNumber(of: surface) {
            let window = PendingWindowShortcut.Window(id: number, pid: pid)
            return isCurrent && window.isOnScreen() ? window : nil
        }
        guard let bounds = frame(surface), let records = ownedGeometry(for: pid) else { return nil }
        let matches = records.filter { $0.frame == bounds }
        guard matches.count == 1, let window = matches.first?.window, window.isOnScreen(),
              let verified = self.surface(in: AXUIElementCreateApplication(pid), matching: window,
                                          requiringUniqueGeometry: true, requireCompleteInventory: true),
              CFEqual(verified.element, surface), isCurrent else { return nil }
        return window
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

    func focus(while isCurrent: () -> Bool, permitsActivation: () -> Bool) -> Bool {
        focus(while: isCurrent, permitsActivation: permitsActivation, willActivate: {})
    }

    func focus(while isCurrent: () -> Bool, permitsActivation: () -> Bool, willActivate: () -> Void) -> Bool {
        WindowFocus.ensure(isCurrent: isCurrent, readFocus: focusResult, activate: {
            guard let surface = lookup.surface(in: app, matching: target), let window = containingWindow(for: surface),
                  lookup.prepare(window), target.isOnScreen(), permitsActivation() else { return false }
            willActivate()
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            guard lookup.prepare(app), permitsActivation() else { return false }
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            guard lookup.prepare(window), permitsActivation() else { return false }
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            guard lookup.isCurrent else { return false }
            geometryProof.activationAttempted(on: surface.element)
            return true
        }, wait: lookup.waitForFocusPoll)
    }

    private func targetMatch(_ element: AXUIElement, requiringNumber: Bool = false) -> WindowIdentityMatch? {
        lookup.match(element, to: target, requiringNumber: requiringNumber) {
            geometryProof.matches(element) { lookup.surface(in: app, matching: target, requiringUniqueGeometry: true)?.element }
        }
    }

    func isFocused() -> Bool { focusResult() == .matched }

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
