import ApplicationServices

/// Keep absent focus, unsupported APIs and failed reads distinct so each proof has a narrow entry.
enum WindowReadFailure: Error, Equatable {
    case unsupported, noValue, timedOut, invalidValue
    case axError(Int32)

    init(_ error: AXError) {
        switch error {
        case .attributeUnsupported, .notImplemented: self = .unsupported
        case .noValue: self = .noValue
        default: self = .axError(error.rawValue)
        }
    }
}

enum WindowRead<Value> {
    case value(Value)
    case unavailable(WindowReadFailure)
}

extension WindowRead where Value == CFTypeRef {
    static func attribute(error: AXError, value: CFTypeRef?) -> Self {
        guard error == .success else { return .unavailable(.init(error)) }
        guard let value else { return .unavailable(.invalidValue) }
        return .value(value)
    }

    var boolean: WindowRead<Bool> {
        switch self {
        case .value(let value):
            guard CFGetTypeID(value) == CFBooleanGetTypeID() else { return .unavailable(.invalidValue) }
            let boolean = value as! CFBoolean
            return .value(CFBooleanGetValue(boolean))
        case .unavailable(let reason): return .unavailable(reason)
        }
    }

    var string: WindowRead<String> {
        switch self {
        case .value(let value):
            guard CFGetTypeID(value) == CFStringGetTypeID() else { return .unavailable(.invalidValue) }
            return .value(value as! String)
        case .unavailable(let reason): return .unavailable(reason)
        }
    }
}

enum WindowSurfaceKind {
    case window, sheet, drawer

    init?(role: String) {
        switch role {
        case kAXWindowRole: self = .window
        case kAXSheetRole: self = .sheet
        case kAXDrawerRole: self = .drawer
        default: return nil
        }
    }
}

struct WindowSurface<Element> {
    let element: Element
    let kind: WindowSurfaceKind
}

/// Resolve keyboard focus to its own surface. In particular, a
/// sheet's AXWindow is its mother window, so it must never override a resolved sheet.
struct WindowSurfaceResolver<Element: Equatable> {
    let role: (Element) -> WindowRead<String>
    let elementAttribute: (Element, String) -> WindowRead<Element>
    let hasDirectChild: (Element, Element) -> WindowRead<Bool>
    let canContinue: () -> Bool

    private func read<Value>(_ operation: () -> WindowRead<Value>) -> WindowRead<Value> {
        guard canContinue() else { return .unavailable(.timedOut) }
        let result = operation()
        return canContinue() ? result : .unavailable(.timedOut)
    }

    func surface(containing element: Element) -> WindowRead<WindowSurface<Element>> {
        switch read({ role(element) }) {
        case .value(let role):
            if let kind = WindowSurfaceKind(role: role) {
                return .value(.init(element: element, kind: kind))
            }
        case .unavailable(let reason): return .unavailable(reason)
        }
        switch read({ elementAttribute(element, kAXTopLevelUIElementAttribute) }) {
        case .value(let top): return checkedSurface(top)
        case .unavailable(.unsupported), .unavailable(.noValue): break
        case .unavailable(let reason): return .unavailable(reason)
        }
        // AXWindow skips past sheets and drawers. Follow AXParent to the nearest surface.
        var node = element
        var visited = [element]
        for _ in 0..<32 {
            switch read({ elementAttribute(node, kAXParentAttribute) }) {
            case .value(let parent):
                guard !visited.contains(parent) else { return .unavailable(.invalidValue) }
                switch read({ role(parent) }) {
                case .value(let role):
                    if let kind = WindowSurfaceKind(role: role) {
                        return .value(.init(element: parent, kind: kind))
                    }
                case .unavailable(let reason): return .unavailable(reason)
                }
                visited.append(parent)
                node = parent
            case .unavailable(.unsupported), .unavailable(.noValue):
                // Some apps expose only the reverse edge of this relationship.
                switch read({ elementAttribute(element, kAXWindowAttribute) }) {
                case .value(let window): return checkedSurface(window, directChild: node)
                case .unavailable(let reason): return .unavailable(reason)
                }
            case .unavailable(let reason): return .unavailable(reason)
            }
        }
        return .unavailable(.invalidValue)
    }

    private func checkedSurface(_ element: Element, directChild: Element? = nil) -> WindowRead<WindowSurface<Element>> {
        switch read({ role(element) }) {
        case .value(let role):
            guard let kind = WindowSurfaceKind(role: role) else { return .unavailable(.invalidValue) }
            if let directChild {
                guard kind == .window else { return .unavailable(.invalidValue) }
                switch read({ hasDirectChild(element, directChild) }) {
                case .value(true): break
                case .value(false): return .unavailable(.invalidValue)
                case .unavailable(let reason): return .unavailable(reason)
                }
            }
            return .value(.init(element: element, kind: kind))
        case .unavailable(let reason): return .unavailable(reason)
        }
    }
}

enum WindowFocusResult: Equatable {
    case matched, different, targetUnavailable
    case unavailable(WindowReadFailure)
}

enum WindowIdentityMatch {
    case numbered, uniqueGeometry
}

enum WindowGeometryProof<Element: Equatable> {
    case unread, missed, retryWhenFocused(Element), exhausted, confirmed(Element)

    mutating func activationAttempted(on element: Element) {
        if case .missed = self { self = .retryWhenFocused(element) }
    }

    mutating func matches(_ element: Element, resolve: () -> Element?) -> Bool {
        switch self {
        case .confirmed(let original): return original == element
        case .missed, .exhausted: return false
        case .retryWhenFocused(let activated):
            // An old sibling (or the sheet's mother) may still have focus while AX settles.
            guard element == activated else { return false }
            self = .exhausted
        case .unread: self = .missed
        }
        guard let original = resolve() else { return false }
        if case .exhausted = self, original != element { return false }
        self = .confirmed(original)
        return original == element
    }
}

/// A window number can prove the identity of a panel or a sheet even if the application
/// does not enumerate it. Geometry alone retains the ordinary-window compatibility checks.
struct WindowApplicationFocus<Element> {
    let frontmost: () -> WindowRead<Bool>
    let focusedElement: () -> WindowRead<Element>
    let focusedWindow: () -> WindowRead<Element>
    let role: (Element) -> WindowRead<String>
    let subrole: (Element) -> WindowRead<String>
    let modal: (Element) -> WindowRead<Bool>
    let minimized: (Element) -> WindowRead<Bool>

    func evaluate(absence: WindowReadFailure, targetMatch: (Element, _ requiringNumber: Bool) -> WindowIdentityMatch?,
                  isOnScreen: () -> Bool,
                  sameElement: (Element, Element) -> Bool, canContinue: () -> Bool) -> WindowFocusResult {
        func checked<Value>(_ operation: () -> WindowRead<Value>) -> WindowRead<Value> {
            guard canContinue() else { return .unavailable(.timedOut) }
            let result = operation()
            return canContinue() ? result : .unavailable(.timedOut)
        }
        func require<Value>(_ operation: () -> WindowRead<Value>, matches: (Value) -> Bool) -> WindowFocusResult? {
            switch checked(operation) {
            case .value(let value):
                let matched = matches(value)
                guard canContinue() else { return .unavailable(.timedOut) }
                return matched ? nil : .different
            case .unavailable(let reason): return .unavailable(reason)
            }
        }
        func visibilityFailure() -> WindowFocusResult? {
            switch checked({ .value(isOnScreen()) }) {
            case .value(true): return nil
            case .value(false): return .targetUnavailable
            case .unavailable(let reason): return .unavailable(reason)
            }
        }

        guard absence == .unsupported || absence == .noValue else { return .unavailable(absence) }
        if let failure = require(frontmost, matches: { $0 }) { return failure }
        if absence == .noValue {
            switch checked(focusedElement) {
            case .unavailable(.noValue): break
            case .value: return .different
            case .unavailable(let reason): return .unavailable(reason)
            }
        }
        let keyWindow: Element
        switch checked(focusedWindow) {
        case .value(let window): keyWindow = window
        case .unavailable(let reason): return .unavailable(reason)
        }
        let identity = targetMatch(keyWindow, false)
        guard canContinue() else { return .unavailable(.timedOut) }
        guard let identity else { return .different }
        let numberedNoValue = absence == .noValue && identity == .numbered
        if let failure = require({ role(keyWindow) }, matches: {
            $0 == kAXWindowRole || (numberedNoValue && $0 == kAXSheetRole)
        }) { return failure }
        if absence == .unsupported { return .matched }
        if numberedNoValue {
            switch checked({ minimized(keyWindow) }) {
            case .value(true): return .targetUnavailable
            case .value(false), .unavailable(.unsupported), .unavailable(.noValue): break
            case .unavailable(let reason): return .unavailable(reason)
            }
            if let failure = visibilityFailure() { return failure }
        } else {
            if let failure = require({ subrole(keyWindow) }, matches: { $0 == kAXStandardWindowSubrole }) { return failure }
            if let failure = require({ modal(keyWindow) }, matches: { !$0 }) { return failure }
            if let failure = require({ minimized(keyWindow) }, matches: { !$0 }) { return failure }
        }
        if let failure = require(focusedWindow, matches: {
            sameElement($0, keyWindow) && (!numberedNoValue || targetMatch($0, true) == .numbered)
        }) { return failure }
        if let failure = require(frontmost, matches: { $0 }) { return failure }
        // AX may keep returning the same window after it was ordered offscreen during the rereads.
        if numberedNoValue, let failure = visibilityFailure() { return failure }
        return canContinue() ? .matched : .unavailable(.timedOut)
    }
}

enum WindowFocus {
    static func evaluate<Element>(matches: (WindowSurface<Element>) -> Bool, systemFocus: () -> WindowRead<Element>,
                                  resolver: WindowSurfaceResolver<Element>,
                                  applicationFocus: (WindowReadFailure) -> WindowFocusResult) -> WindowFocusResult {
        guard resolver.canContinue() else { return .unavailable(.timedOut) }
        let read = systemFocus()
        guard resolver.canContinue() else { return .unavailable(.timedOut) }
        switch read {
        case .value(let focused):
            switch resolver.surface(containing: focused) {
            case .value(let surface):
                return matches(surface) ? .matched : .different
            case .unavailable(let reason): return .unavailable(reason)
            }
        case .unavailable(let reason) where reason == .unsupported || reason == .noValue:
            let result = applicationFocus(reason)
            return resolver.canContinue() ? result : .unavailable(.timedOut)
        case .unavailable(let reason): return .unavailable(reason)
        }
    }

    /// Existing focus takes the fast path, including a key nonactivating panel. Activation is
    /// only an attempt; its success never replaces a fresh proof of the exact target surface.
    static func ensure(isCurrent: () -> Bool, readFocus: () -> WindowFocusResult,
                       activate: () -> Bool, wait: () -> Void) -> Bool {
        var attemptedActivation = false
        while isCurrent() {
            switch readFocus() {
            case .matched: return isCurrent()
            case .targetUnavailable: return false
            case .different, .unavailable: break
            }
            guard isCurrent() else { return false }
            if attemptedActivation {
                wait()
            } else {
                guard activate() else { return false }
                attemptedActivation = true
            }
        }
        return false
    }
}

enum WindowSystemQuery {
    static let messageLimit: Float = 0.15

    /// Setting the timeout on a system-wide AX element changes the process default. Restore
    /// the regular bound even on a failed/late read, especially after a short remaining gesture deadline.
    static func read<Value>(remainingSeconds: Double, setTimeout: (Float) -> Bool,
                            isCurrent: () -> Bool, read: () -> WindowRead<Value>) -> WindowRead<Value> {
        let timeout = min(messageLimit, Float(remainingSeconds))
        guard timeout > 0, isCurrent() else { return .unavailable(.timedOut) }
        guard setTimeout(timeout) else { return .unavailable(.axError(AXError.cannotComplete.rawValue)) }
        // A nested attribute read may shorten the system element's timeout as the remaining
        // budget crosses 150 ms. Always restore, even if this scope started at the normal limit.
        defer { _ = setTimeout(messageLimit) }
        let result = read()
        return isCurrent() ? result : .unavailable(.timedOut)
    }
}
