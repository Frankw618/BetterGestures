import AppKit
import ApplicationServices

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
                           focus: (Window) -> Prepared?, post: (Prepared) -> Bool) -> Bool {
        guard DispatchTime.now() < deadline, hitWindow() == intendedWindow,
              let index = windows.firstIndex(where: { $0.id == intendedWindow }),
              currentWindows().prefix(index + 1).elementsEqual(windows[...index]),
              let prepared = focus(windows[index]), hitWindow() == intendedWindow,
              DispatchTime.now() < deadline else { return false }
        return post(prepared)
    }

    static func windows(at point: CGPoint) -> [Window] {
        // IDs, owners and bounds are public metadata. No pixels, titles or screen capture.
        guard let records = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        return records.compactMap { record in
            guard let bounds = record[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(point),
                  let id = record[kCGWindowNumber as String] as? CGWindowID,
                  let pid = record[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            return Window(id: id, pid: pid)
        }
    }

    /// Called only from the action worker; the touch callback never waits on the main thread.
    static func hitWindow(at point: CGPoint) -> CGWindowID? {
        DispatchQueue.main.sync { interactiveWindow(at: point) }
    }

    @MainActor static func interactiveWindow(at point: CGPoint) -> CGWindowID? {
        // Quartz and AX are top-left based; AppKit's global origin is at the bottom-left
        // of the primary display. This conversion also works on displays above or to its left.
        let screenPoint = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).maxY - point.y)
        let number = NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0)
        return number > 0 ? CGWindowID(exactly: number) : nil
    }
}

/// The particular window hit by the pointer. Looking up an app's main window instead would send
/// tab shortcuts to the wrong window whenever the pointer rests over a different one.
struct PointerWindow {
    let pid: pid_t
    private let app: AXUIElement
    private let window: AXUIElement

    init?(at point: CGPoint, owner expectedPID: pid_t, excluding bundleIDs: Set<String>) {
        let system = AXUIElementCreateSystemWide()
        // A system-wide timeout bounds AX messaging from this process, including the initial hit test.
        AXUIElementSetMessagingTimeout(system, 0.15)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let hit else { return nil }

        if Self.attribute(hit, kAXRoleAttribute) as? String == kAXWindowRole {
            window = hit
        } else {
            guard let owner = Self.elementAttribute(hit, kAXWindowAttribute) else { return nil }
            window = owner
        }
        var ownerPID: pid_t = 0
        guard AXUIElementGetPid(window, &ownerPID) == .success, ownerPID == expectedPID, ownerPID > 0,
              let owner = NSRunningApplication(processIdentifier: ownerPID),
              let bundleID = owner.bundleIdentifier, !bundleIDs.contains(bundleID) else { return nil }
        pid = ownerPID
        app = AXUIElementCreateApplication(ownerPID)
    }

    /// Activation and window raising can complete asynchronously. Only the exact AX focused
    /// window in the frontmost app qualifies. Unsupported apps, modal windows and vanished
    /// windows can therefore decline the gesture without a shortcut going to the previous focus.
    func focus(until deadline: DispatchTime) -> Bool {
        guard DispatchTime.now() < deadline else { return false }
        if isFocused { return true }
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        repeat {
            if isFocused { return true }
            // This runs on the shortcut worker, never in the touch callback or on the main thread.
            Thread.sleep(forTimeInterval: 0.015)
        } while DispatchTime.now() < deadline
        return false
    }

    var isFocused: Bool {
        guard Self.attribute(app, kAXFrontmostAttribute) as? Bool == true,
              let focused = Self.elementAttribute(app, kAXFocusedWindowAttribute) else { return false }
        return CFEqual(focused, window)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}
