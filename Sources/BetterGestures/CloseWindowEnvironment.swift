import AppKit
import ApplicationServices
import Darwin

/// Live focus and dialog reads for this gesture. Only a return within the same application
/// needs a pre-dispatch snapshot of the target window and its selected tab.
final class CloseWindowEnvironment {
    typealias Window = PendingWindowShortcut.Window

    struct Origin: @unchecked Sendable {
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
            CGEventSource.counterForEventType(.hidSystemState, eventType: type)
        }
        return InputStamp(leftDown: count(.leftMouseDown), rightDown: count(.rightMouseDown),
                          otherDown: count(.otherMouseDown), keyDown: count(.keyDown))
    }

    private let target: Window
    private let lookup: WindowLookup
    private let deadline: DispatchTime
    private let current: @Sendable () -> Bool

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

    private func keyboardSurface() -> WindowSurface<AXUIElement>? {
        switch lookup.systemFocusedElement() {
        case .value(let responder):
            guard case .value(let surface) = lookup.surfaceResolver.surface(containing: responder) else { return nil }
            return surface
        case .unavailable(.unsupported), .unavailable(.noValue):
            // A nonactivating panel can own the keyboard while a different application owns the menu bar.
            guard let pid = CloseKeyboardOwner.read(), pid == foregroundPID(),
                  case .value(let element) = lookup.readElement(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
                  let window = lookup.identity(of: element), window.pid == pid,
                  PointerWindow(target: window, until: deadline, canContinue: current).isFocused(),
                  CloseKeyboardOwner.read() == pid,
                  case .value(let surface) = lookup.surfaceResolver.surface(containing: element) else { return nil }
            return surface
        case .unavailable: return nil
        }
    }

    func focusedWindow() -> Window? {
        guard let surface = keyboardSurface() else { return nil }
        return lookup.identity(of: surface.element)
    }

    /// Distinguish a foreground app with no key window left from a failed/unsupported focus read.
    /// A nonactivating panel can own physical input despite another application's empty AXWindows.
    func hasNoKeyWindow() -> Bool {
        let app = AXUIElementCreateApplication(target.pid)
        guard current(), foregroundPID() == target.pid, CloseKeyboardOwner.read() == target.pid,
              case .value(true) = lookup.readBoolean(app, kAXFrontmostAttribute),
              case .unavailable(.noValue) = lookup.readElement(app, kAXFocusedWindowAttribute),
              case .value(let windows) = lookup.elements(app, kAXWindowsAttribute) else { return false }
        for window in windows {
            guard case .value(true) = lookup.readBoolean(window, kAXMinimizedAttribute) else { return false }
        }
        switch lookup.systemFocusedElement() {
        case .unavailable(.noValue): break
        case .value(let element):
            guard case .value(kAXApplicationRole) = lookup.readRole(element), lookup.owner(of: element) == target.pid
            else { return false }
        case .unavailable: return false
        }
        guard case .unavailable(.noValue) = lookup.readElement(app, kAXFocusedWindowAttribute) else { return false }
        return current() && CloseKeyboardOwner.read() == target.pid && foregroundPID() == target.pid
    }

    func activeDialog() -> Bool? {
        guard current() else { return nil }
        let app = AXUIElementCreateApplication(target.pid)
        let result = hasDialog(in: app)
        return current() ? result : nil
    }

    func captureOrigin() -> Origin? {
        guard current(), let foreground = foregroundPID(),
              let surface = keyboardSurface(), let window = lookup.identity(of: surface.element),
              let app = NSRunningApplication(processIdentifier: window.pid), !app.isTerminated,
              foregroundPID() == foreground, current() else { return nil }
        return Origin(window: window, application: app, element: surface.element, foreground: foreground)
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

    func restore(_ origin: Origin, while permitted: () -> Bool) -> Bool {
        guard permitted(), canRestore(origin) else { return false }
        let pointer = PointerWindow(target: origin.window, until: deadline, canContinue: current)
        guard pointer.focus(while: { current() && permitted() }, permitsActivation: { canRestore(origin) && permitted() })
        else { return false }
        // The AX responder can settle before NSWorkspace publishes its matching frontmost app.
        // Recheck both on the remaining deadline; never repeat the activation to produce agreement.
        while current() && permitted() {
            if foregroundPID() == origin.foreground,
               let surface = keyboardSurface(), CFEqual(surface.element, origin.element),
               lookup.identity(of: surface.element) == origin.window,
               foregroundPID() == origin.foreground {
                return current() && permitted()
            }
            lookup.waitForFocusPoll()
        }
        return false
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
        return TargetSnapshot(window: target, application: NSRunningApplication(processIdentifier: target.pid),
                              element: element, wasOnScreen: target.isOnScreen(), tabs: element.flatMap { tabState(in: $0) })
    }

    /// Used only to decide when the original window can safely become key in this same process.
    func effect(since snapshot: TargetSnapshot) -> Effect {
        guard current(), snapshot.window == target, snapshot.wasOnScreen,
              let application = snapshot.application, !application.isTerminated,
              NSRunningApplication(processIdentifier: target.pid)?.isEqual(application) == true else { return .unavailable }
        switch activeDialog() {
        case true: return .dialog
        case false: break
        default: return .unavailable
        }
        let presence = CloseWindowPresence.read(target,
            records: CGWindowListCopyWindowInfo(.optionIncludingWindow, target.id) as? [NSDictionary],
            all: { CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [NSDictionary] })
        guard current() else { return .unavailable }
        if presence == .destroyed { return .closed }
        guard presence == .visible, let original = snapshot.element,
              lookup.identity(of: original) == target, current() else { return .unavailable }
        if let previous = snapshot.tabs, let now = tabState(in: original), now.closedSelectedTab(from: previous), current() {
            return .tabChanged
        }
        return current() ? .unchanged : .unavailable
    }

    /// Look for an active modal window or an attached sheet even if AXFocusedWindow reports its parent.
    private func hasDialog(in app: AXUIElement) -> Bool? {
        let window: AXUIElement
        switch lookup.readElement(app, kAXFocusedWindowAttribute) {
        case .value(let focused): window = focused
        case .unavailable(.noValue):
            guard case .value(let windows) = lookup.elements(app, kAXWindowsAttribute) else { return nil }
            if windows.isEmpty { return false }
            for window in windows {
                guard let dialog = dialogState(of: window) else { return nil }
                if dialog { return true }
            }
            return false
        case .unavailable: return nil
        }
        return dialogState(of: window)
    }

    private func dialogState(of window: AXUIElement) -> Bool? {
        guard case .value(let role) = lookup.readRole(window) else { return nil }
        if role == kAXSheetRole { return true }
        guard role == kAXWindowRole else { return nil }
        let modal = lookup.readBoolean(window, kAXModalAttribute)
        if case .value(true) = modal { return true }
        guard case .value(let subrole) = lookup.readString(window, kAXSubroleAttribute) else { return nil }
        if subrole == kAXDialogSubrole || subrole == kAXSystemDialogSubrole { return true }
        guard case .value(let children) = lookup.elements(window, kAXChildrenAttribute) else { return nil }
        for child in children {
            guard case .value(let childRole) = lookup.readRole(child) else { return nil }
            if childRole == kAXSheetRole { return true }
        }
        guard case .value(false) = modal else { return nil }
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

enum CloseWindowPresence {
    case unknown, visible, offscreen, destroyed

    static func read(_ target: PendingWindowShortcut.Window, records: [NSDictionary]?, all: () -> [NSDictionary]?) -> Self {
        guard let records else { return .unknown }
        if records.isEmpty {
            // Recheck the complete WindowServer inventory, including windows outside this Space.
            // No session, malformed records, and an empty inventory do not prove absence.
            guard let all = all(), !all.isEmpty,
                  all.allSatisfy({ $0[kCGWindowNumber as String] as? CGWindowID != nil }) else { return .unknown }
            let matches = all.filter { $0[kCGWindowNumber as String] as? CGWindowID == target.id }
            if matches.isEmpty { return .destroyed }
            // A retained offscreen window may be absent from the exact query but present in the
            // complete inventory. A conflicting visible record or recycled ID is inconclusive.
            guard matches.count == 1, let record = matches.first else { return .unknown }
            return visibility(of: record, for: target) == .offscreen ? .offscreen : .unknown
        }
        guard records.count == 1, let record = records.first else { return .unknown }
        return visibility(of: record, for: target)
    }

    private static func visibility(of record: NSDictionary, for target: PendingWindowShortcut.Window) -> Self {
        guard record[kCGWindowOwnerPID as String] as? pid_t == target.pid,
              record[kCGWindowNumber as String] as? CGWindowID == target.id else { return .unknown }
        // Core Graphics omits the visibility key for an offscreen window.
        guard let visible = record[kCGWindowIsOnscreen as String] else { return .offscreen }
        guard CFGetTypeID(visible as CFTypeRef) == CFBooleanGetTypeID() else { return .unknown }
        return (visible as! Bool) ? .visible : .offscreen
    }

}

struct CloseWindowTabs<Element: Hashable> {
    let group: Element
    let tabs: [Element]
    let selected: Element

    func closedSelectedTab(from previous: Self) -> Bool {
        let survivors = Set(tabs)
        return group == previous.group && previous.tabs.count == tabs.count + 1 &&
            Set(previous.tabs).count == previous.tabs.count && survivors.count == tabs.count &&
            previous.tabs.contains(previous.selected) && !survivors.contains(previous.selected) &&
            survivors.contains(selected) && survivors == Set(previous.tabs).subtracting([previous.selected])
    }
}

/// A toolbar-hosted tab strip can expose no AXTabs. Follow only the observed chrome
/// hierarchy; never descend into a document, sidebar or the contents of a tab button.
enum CloseToolbarTabs {
    static func read<Element: Hashable>(toolbar: Element, children: (Element) -> [Element]?,
                                        role: (Element) -> String?, subrole: (Element) -> String?,
                                        belongsToWindow: (Element) -> Bool, selection: (Element) -> Bool?) -> CloseWindowTabs<Element>? {
        guard let items = children(toolbar) else { return nil }
        var strip: Element?
        for item in items {
            guard let itemRole = role(item) else { return nil }
            guard itemRole == kAXGroupRole else { continue }
            guard let contents = children(item) else { return nil }
            for child in contents {
                guard let childRole = role(child) else { return nil }
                guard childRole == "AXOpaqueProviderGroup" else { continue }
                guard let kind = subrole(child) else { return nil }
                guard kind == "AXOpaqueProviderList" else { continue }
                guard strip == nil else { return nil }
                strip = child
            }
        }
        guard let strip, let tabs = children(strip), !tabs.isEmpty, Set(tabs).count == tabs.count else { return nil }
        var selected: Element?
        for tab in tabs {
            guard role(tab) == kAXRadioButtonRole, subrole(tab) == "AXTabButton",
                  belongsToWindow(tab), let active = selection(tab) else { return nil }
            if active {
                guard selected == nil else { return nil }
                selected = tab
            }
        }
        guard let selected else { return nil }
        return CloseWindowTabs(group: strip, tabs: tabs, selected: selected)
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
