import AppKit
import ApplicationServices
import os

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
        let result = OSAllocatedUnfairLock<Value?>(initialState: nil)
        let done = DispatchGroup()
        DispatchQueue.main.async(group: done) {
            guard DispatchTime.now() < deadline else { return }
            let value = read()
            result.withLock { $0 = value }
        }
        return {
            guard done.wait(timeout: deadline) == .success, DispatchTime.now() < deadline else { return nil }
            return result.withLock { $0 }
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

    static func capture(at point: CGPoint, until deadline: DispatchTime) -> @Sendable () -> Self? {
        PendingWindowShortcut.captureOnMain(until: deadline) {
            let foreground = NSWorkspace.shared.frontmostApplication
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
    private static let messageLimit: Float = 0.15
    private var batchImplemented = true

    init(until deadline: DispatchTime) {
        self.deadline = deadline
    }

    var isCurrent: Bool { DispatchTime.now() < deadline }

    private var remainingSeconds: Double {
        let now = DispatchTime.now().uptimeNanoseconds
        let end = deadline.uptimeNanoseconds
        return end > now ? Double(end - now) / 1_000_000_000 : 0
    }

    func hit(at point: CGPoint, result: inout AXUIElement?) -> AXError {
        let timeout = min(Self.messageLimit, Float(remainingSeconds))
        guard timeout > 0 else { return .cannotComplete }
        let system = AXUIElementCreateSystemWide()
        guard AXUIElementSetMessagingTimeout(system, timeout) == .success else { return .cannotComplete }
        // A system-wide element changes our process default. Restore the normal limit after a short-budget hit.
        defer {
            if timeout < Self.messageLimit { AXUIElementSetMessagingTimeout(system, Self.messageLimit) }
        }
        return AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &result)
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
        guard prepare(element) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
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
    private let window: AXUIElement
    private let geometryTarget: PendingWindowShortcut.Window?
    private let lookup: WindowLookup

    init?(at point: CGPoint, target: PendingWindowShortcut.Window, excluding bundleIDs: Set<String>,
          until deadline: DispatchTime) {
        guard DispatchTime.now() < deadline, target.pid > 0,
              let owner = NSRunningApplication(processIdentifier: target.pid),
              let bundleID = owner.bundleIdentifier, !bundleIDs.contains(bundleID) else { return nil }
        pid = target.pid
        app = AXUIElementCreateApplication(target.pid)
        lookup = WindowLookup(until: deadline)
        var hit: AXUIElement?
        switch lookup.hit(at: point, result: &hit) {
        case .success:
            guard let hit else { return nil }
            if lookup.attribute(hit, kAXRoleAttribute) as? String == kAXWindowRole {
                window = hit
            } else {
                guard let enclosing = lookup.elementAttribute(hit, kAXWindowAttribute) else { return nil }
                window = enclosing
            }
            geometryTarget = nil
        case .notImplemented:
            // Some apps expose their windows but do not implement lookup by pointer position.
            guard let match = lookup.uniqueWindow(in: app, matching: target) else { return nil }
            window = match
            geometryTarget = target
        default:
            return nil
        }
        var ownerPID: pid_t = 0
        guard lookup.isCurrent, AXUIElementGetPid(window, &ownerPID) == .success, ownerPID == target.pid else { return nil }
    }

    /// Wait for the exact AX window in the frontmost app before sending a focused shortcut.
    func focus() -> Bool {
        if hasFocus { return true }
        guard stillMatchesTarget, lookup.prepare(window) else { return false }
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        guard lookup.prepare(app) else { return false }
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        guard lookup.prepare(window) else { return false }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        while lookup.isCurrent {
            if hasFocus { return true }
            lookup.waitForFocusPoll()
        }
        return false
    }

    var isFocused: Bool {
        stillMatchesTarget && hasFocus
    }

    var hasFocus: Bool {
        lookup.pair(app, kAXFrontmostAttribute, kAXFocusedWindowAttribute) { frontmost, focused in
            guard let frontmost = frontmost as? Bool else { return nil }
            if !frontmost { return false }
            guard CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
            return CFEqual(focused, window)
        } ?? false
    }

    private var stillMatchesTarget: Bool {
        guard let geometryTarget else { return true }
        guard let match = lookup.uniqueWindow(in: app, matching: geometryTarget) else { return false }
        return CFEqual(match, window)
    }
}
