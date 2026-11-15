import AppKit
import ApplicationServices

/// The particular window hit by the pointer. Looking up an app's main window instead would send
/// tab shortcuts to the wrong window whenever the pointer rests over a different one.
struct PointerWindow {
    let pid: pid_t
    private let app: AXUIElement
    private let window: AXUIElement

    init?(at point: CGPoint, excluding bundleIDs: Set<String>) {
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
        guard AXUIElementGetPid(window, &ownerPID) == .success, ownerPID > 0,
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

    private var isFocused: Bool {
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
