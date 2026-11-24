import AppKit
import ApplicationServices
import Darwin
import os

/// A stalled system query can finish on its own queue. Its caller only waits through the action budget.
func captureBeforeDeadline<Value: Sendable>(on queue: DispatchQueue, until deadline: DispatchTime,
                                            read: @escaping @Sendable () -> Value?) -> @Sendable () -> Value? {
    let result = OSAllocatedUnfairLock<Value?>(initialState: nil)
    let done = DispatchGroup()
    queue.async(group: done) {
        guard DispatchTime.now() < deadline else { return }
        let value = read()
        result.withLock { $0 = value }
    }
    return {
        guard done.wait(timeout: deadline) == .success, DispatchTime.now() < deadline else { return nil }
        return result.withLock { $0 }
    }
}

/// At gesture time remember the WindowServer windows covering the point, in front-to-back order.
/// A transparent or click-through overlay can cover the point without receiving the mouse event.
struct PendingWindowShortcut: Sendable {
    struct Window: Equatable, Sendable {
        let id: CGWindowID
        let pid: pid_t
    }

    let windows: [Window]
    let deadline: DispatchTime
    let intendedWindow: CGWindowID

    /// The stack up to the interactive window must still match the gesture-time stack.
    /// Changes behind the target don't affect it.
    func perform<Prepared>(currentWindows: @autoclosure () -> [Window], hitWindow: () -> CGWindowID?,
                           focus: (Window) -> Prepared?, isFocused: (Prepared) -> Bool,
                           post: (Prepared) -> Bool) -> Bool {
        guard DispatchTime.now() < deadline, hitWindow() == intendedWindow,
              let index = windows.firstIndex(where: { $0.id == intendedWindow }),
              Self.sameStack(windows, currentWindows(), through: index),
              let prepared = focus(windows[index]), isFocused(prepared), hitWindow() == intendedWindow,
              DispatchTime.now() < deadline else { return false }
        return post(prepared)
    }

    static func sameStack(_ original: [Window], _ current: [Window], through index: Int?) -> Bool {
        guard let index else { return original == current }
        return current.prefix(index + 1).elementsEqual(original[...index])
    }

    static func windows(at point: CGPoint) -> [Window]? {
        // IDs, owners and bounds are public metadata. No pixels, titles or screen capture.
        guard let records = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                as? [NSDictionary] else { return nil }
        return records.compactMap { record in
            guard let bounds = record[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(point),
                  let id = record[kCGWindowNumber as String] as? CGWindowID,
                  let pid = record[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            return Window(id: id, pid: pid)
        }
    }

    /// Schedule the hit immediately. Each worker wait shares the gesture deadline, even if
    /// the main thread is busy; an expired block never performs a late hit test.
    static func captureHit(at point: CGPoint, until deadline: DispatchTime) -> @Sendable () -> CGWindowID? {
        captureOnMain(until: deadline) { interactiveWindow(at: point) }
    }

    static func captureOnMain<Value: Sendable>(until deadline: DispatchTime,
                                               read: @escaping @MainActor @Sendable () -> Value?)
        -> @Sendable () -> Value? {
        captureBeforeDeadline(on: .main, until: deadline) {
            MainActor.assumeIsolated { read() }
        }
    }

    @MainActor static func interactiveWindow(at point: CGPoint) -> CGWindowID? {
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
                        accepting: @escaping @MainActor @Sendable (Self) -> Bool = { _ in true }) -> @Sendable () -> Self? {
        PendingWindowShortcut.captureOnMain(until: deadline) {
            let foreground = NSWorkspace.shared.frontmostApplication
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
    static func identifies(_ target: PendingWindowShortcut.Window, ownerPID: pid_t, windowNumber: CGWindowID?,
                           geometryMatches: () -> Bool) -> Bool {
        guard ownerPID == target.pid else { return false }
        if let windowNumber { return windowNumber == target.id }
        return geometryMatches()
    }

    static func uniqueAXWindow<T>(for target: PendingWindowShortcut.Window, in windows: [Self],
                                  canContinue: () -> Bool, axWindows: () -> [T]?,
                                  frameOf: (T) -> CGRect?) -> T? {
        guard canContinue() else { return nil }
        var targetFrame: CGRect?
        for record in windows where record.window == target {
            guard targetFrame == nil, usable(record.frame) else { return nil }
            targetFrame = record.frame
        }
        guard let targetFrame,
              !windows.contains(where: {
                  $0.window.pid == target.pid && $0.window.id != target.id && $0.frame == targetFrame
              }),
              canContinue(), let candidates = axWindows() else { return nil }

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
private final class WindowLookup {
    let deadline: DispatchTime
    private static let messageLimit = WindowSystemQuery.messageLimit
    private var batchImplemented = true
    // Optional HIServices export. An unavailable getter never weakens the public geometry proof.
    private typealias GetWindowNumber = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindowNumber: GetWindowNumber? = {
        guard let image = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(image) }
        guard let symbol = dlsym(image, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindowNumber.self)
    }()

    func identifies(_ window: AXUIElement, as target: PendingWindowShortcut.Window, geometryMatches: () -> Bool) -> Bool {
        var owner: pid_t = 0
        guard prepare(window), AXUIElementGetPid(window, &owner) == .success else { return false }
        var number = kCGNullWindowID
        let hasNumber = Self.getWindowNumber?(window, &number) == .success && number != kCGNullWindowID
        return isCurrent && WindowGeometry.identifies(target, ownerPID: owner, windowNumber: hasNumber ? number : nil,
                                                      geometryMatches: geometryMatches)
    }

    init(until deadline: DispatchTime) {
        self.deadline = deadline
    }

    func limited(to limit: DispatchTime) -> WindowLookup {
        let short = WindowLookup(until: min(deadline, limit))
        short.batchImplemented = batchImplemented
        return short
    }

    var isCurrent: Bool { DispatchTime.now() < deadline }

    private var remainingSeconds: Double {
        let now = DispatchTime.now().uptimeNanoseconds
        let end = deadline.uptimeNanoseconds
        return end > now ? Double(end - now) / 1_000_000_000 : 0
    }

    func hit(at point: CGPoint, result: inout AXUIElement?) -> AXError {
        let read: WindowRead<AXError> = systemQuery { system in
            .value(AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &result))
        }
        if case .value(let error) = read { return error }
        return .cannotComplete
    }

    private func systemQuery<Value>(_ read: (AXUIElement) -> WindowRead<Value>) -> WindowRead<Value> {
        let system = AXUIElementCreateSystemWide()
        return WindowSystemQuery.read(remainingSeconds: remainingSeconds,
            setTimeout: { AXUIElementSetMessagingTimeout(system, $0) == .success },
            isCurrent: { self.isCurrent }, read: { read(system) })
    }

    func systemFocusedElement() -> WindowRead<AXUIElement> {
        systemQuery { readElement($0, kAXFocusedUIElementAttribute) }
    }

    func prepare(_ element: AXUIElement) -> Bool {
        let remaining = Float(remainingSeconds)
        guard remaining > 0 else { return false }
        if remaining >= Self.messageLimit { return true }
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
        .init(role: readRole, elementAttribute: readElement, sameElement: { CFEqual($0, $1) },
              canContinue: { self.isCurrent })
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

    func uniqueWindow(in app: AXUIElement, matching target: PendingWindowShortcut.Window) -> AXUIElement? {
        guard isCurrent, let records = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID)
            as? [NSDictionary] else { return nil }
        // Include offscreen siblings: a hidden window may occupy the same frame.
        var owned: [WindowGeometry] = []
        for record in records where record[kCGWindowOwnerPID as String] as? pid_t == target.pid {
            guard let bounds = record[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  let id = record[kCGWindowNumber as String] as? CGWindowID else { return nil }
            owned.append(WindowGeometry(window: .init(id: id, pid: target.pid), frame: frame))
        }
        return WindowGeometry.uniqueAXWindow(for: target, in: owned, canContinue: { isCurrent },
                                             axWindows: { attribute(app, kAXWindowsAttribute) as? [AXUIElement] },
                                             frameOf: frame)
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
}

/// The particular window hit by the pointer. Looking up an app's main window instead would send
/// tab shortcuts to the wrong window whenever the pointer rests over a different one.
struct PointerWindow {
    let pid: pid_t
    private let app: AXUIElement
    private let targetSurface: WindowSurface<AXUIElement>
    private let target: PendingWindowShortcut.Window
    private let lookup: WindowLookup

    enum LookupError: Error { case unavailable, excludedApplication, identityMismatch }

    init(at point: CGPoint, target: PendingWindowShortcut.Window, excluding bundleIDs: Set<String>,
          until deadline: DispatchTime) throws(LookupError) {
        guard DispatchTime.now() < deadline, target.pid > 0,
              let bundleID = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier else { throw .unavailable }
        guard !bundleIDs.contains(bundleID) else { throw .excludedApplication }
        pid = target.pid
        self.target = target
        app = AXUIElementCreateApplication(target.pid)
        lookup = WindowLookup(until: deadline)
        var hit: AXUIElement?
        let geometryAlreadyMatched: Bool
        switch lookup.hit(at: point, result: &hit) {
        case .success:
            guard let hit, case .value(let surface) = lookup.surfaceResolver.surface(containing: hit)
            else { throw .unavailable }
            targetSurface = surface
            geometryAlreadyMatched = false
        case .notImplemented:
            // Some apps expose their windows but do not implement lookup by pointer position.
            guard let match = lookup.uniqueWindow(in: app, matching: target),
                  case .value(let surface) = lookup.surfaceResolver.surface(containing: match),
                  CFEqual(surface.element, match) else { throw .unavailable }
            targetSurface = surface
            geometryAlreadyMatched = true
        default:
            throw .unavailable
        }
        guard lookup.identifies(targetSurface.element, as: target, geometryMatches: { geometryAlreadyMatched || geometryMatchesTarget })
        else { throw .identityMismatch }
    }

    /// A system-proved key surface does not need application activation. Otherwise try to
    /// focus the original target, then require the same proof before any shortcut is sent.
    func focus(while isCurrent: () -> Bool, permitsRaise: () -> Bool, permitsInput: () -> Bool) -> Bool {
        WindowFocus.ensure(isCurrent: { lookup.isCurrent && isCurrent() },
            readFocus: { focusResult(using: lookup) }, activate: {
                guard permitsRaise(), stillMatchesTarget, let window = containingWindow,
                      lookup.prepare(window), permitsInput() else { return false }
                AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
                guard lookup.prepare(app), permitsInput() else { return false }
                AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                guard lookup.prepare(window), permitsInput() else { return false }
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                return true
            }, wait: lookup.waitForFocusPoll)
    }

    var verificationFailure: GestureOutcome? {
        guard stillMatchesTarget else { return .targetChanged }
        return hasFocus ? nil : .focusFailed
    }

    var hasFocus: Bool {
        hasFocus(using: lookup)
    }

    func hasFocus(until deadline: DispatchTime) -> Bool {
        hasFocus(using: lookup.limited(to: deadline))
    }

    private func hasFocus(using reader: WindowLookup) -> Bool {
        focusResult(using: reader) == .matched
    }

    private func focusResult(using reader: WindowLookup) -> WindowFocusResult {
        WindowFocus.evaluate(target: targetSurface, systemFocus: reader.systemFocusedElement,
                             resolver: reader.surfaceResolver, legacyFocus: {
            switch reader.readAttribute(app, kAXFrontmostAttribute) {
            case .value(let value):
                guard let frontmost = value as? Bool else { return .unavailable(.invalidValue) }
                guard frontmost else { return .different }
            case .unavailable(let reason): return .unavailable(reason)
            }
            switch reader.readElement(app, kAXFocusedWindowAttribute) {
            case .value(let focused): return CFEqual(focused, targetSurface.element) ? .matched : .different
            case .unavailable(let reason): return .unavailable(reason)
            }
        }, noValueFocus: {
            WindowNoValueFocus(frontmost: { reader.readBoolean(app, kAXFrontmostAttribute) },
                focusedElement: { reader.readElement(app, kAXFocusedUIElementAttribute) },
                focusedWindow: { reader.readElement(app, kAXFocusedWindowAttribute) },
                subrole: { reader.readString(targetSurface.element, kAXSubroleAttribute) },
                modal: { reader.readBoolean(targetSurface.element, kAXModalAttribute) },
                minimized: { reader.readBoolean(targetSurface.element, kAXMinimizedAttribute) })
                .evaluate(target: targetSurface.element, sameElement: { CFEqual($0, $1) },
                          canContinue: { reader.isCurrent })
        })
    }

    /// A sheet may need its ordinary containing window raised. This is only an activation
    /// target: keyboard focus must still resolve to the original sheet itself.
    private var containingWindow: AXUIElement? {
        if targetSurface.kind == .window { return targetSurface.element }
        guard case .value(let window) = lookup.readElement(targetSurface.element, kAXWindowAttribute),
              case .value(kAXWindowRole) = lookup.readRole(window), lookup.owner(of: window) == pid else { return nil }
        return window
    }

    private var stillMatchesTarget: Bool {
        lookup.identifies(targetSurface.element, as: target) { geometryMatchesTarget }
    }

    private var geometryMatchesTarget: Bool {
        guard let match = lookup.uniqueWindow(in: app, matching: target) else { return false }
        return CFEqual(match, targetSurface.element)
    }
}
