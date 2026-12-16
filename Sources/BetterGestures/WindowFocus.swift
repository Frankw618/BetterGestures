import ApplicationServices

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
        let initialRole: String
        switch read({ role(element) }) {
        case .value(let role):
            initialRole = role
            if let kind = WindowSurfaceKind(role: role) {
                return .value(.init(element: element, kind: kind))
            }
        case .unavailable(let reason): return .unavailable(reason)
        }
        let reportedGroup: Element?
        switch read({ elementAttribute(element, kAXTopLevelUIElementAttribute) }) {
        case .value(let top):
            switch read({ role(top) }) {
            case .value(let role):
                if let kind = WindowSurfaceKind(role: role) { return .value(.init(element: top, kind: kind)) }
                guard role == kAXGroupRole, !isGroupBoundary(initialRole) else { return .unavailable(.invalidValue) }
                reportedGroup = top
            case .unavailable(let reason): return .unavailable(reason)
            }
        case .unavailable(.unsupported), .unavailable(.noValue): reportedGroup = nil
        case .unavailable(let reason): return .unavailable(reason)
        }

        // AXWindow skips past sheets and drawers. Follow AXParent to the nearest surface.
        var node = element
        var ancestors = [element]
        for _ in 0..<32 {
            switch read({ elementAttribute(node, kAXParentAttribute) }) {
            case .value(let parent):
                guard !ancestors.contains(parent) else { return .unavailable(.invalidValue) }
                switch read({ role(parent) }) {
                case .value(let role):
                    if let kind = WindowSurfaceKind(role: role) {
                        // A fullscreen toolbar may report an intermediate group as its top level.
                        // Prove that exact group belongs to this responder before reaching its surface.
                        if let reportedGroup, !ancestors.contains(reportedGroup) { return .unavailable(.invalidValue) }
                        return .value(.init(element: parent, kind: kind))
                    }
                    if reportedGroup != nil && isGroupBoundary(role) {
                        return .unavailable(.invalidValue)
                    }
                case .unavailable(let reason): return .unavailable(reason)
                }
                ancestors.append(parent)
                node = parent
            case .unavailable(let reason) where reportedGroup == nil && (reason == .unsupported || reason == .noValue):
                // Some apps expose only the reverse edge of this relationship.
                switch read({ elementAttribute(element, kAXWindowAttribute) }) {
                case .value(let window): return checkedWindow(window, directChild: node)
                case .unavailable(let reason): return .unavailable(reason)
                }
            case .unavailable(let reason): return .unavailable(reason)
            }
        }
        return .unavailable(.invalidValue)
    }

    private func isGroupBoundary(_ role: String) -> Bool {
        switch role {
        case kAXApplicationRole, kAXSystemWideRole, kAXMenuRole, kAXMenuBarRole, kAXPopoverRole, kAXHelpTagRole: true
        default: false
        }
    }

    private func checkedWindow(_ element: Element, directChild: Element) -> WindowRead<WindowSurface<Element>> {
        switch read({ role(element) }) {
        case .value(let role):
            guard role == kAXWindowRole else { return .unavailable(.invalidValue) }
            switch read({ hasDirectChild(element, directChild) }) {
            case .value(true): return .value(.init(element: element, kind: .window))
            case .value(false): return .unavailable(.invalidValue)
            case .unavailable(let reason): return .unavailable(reason)
            }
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
    static func ensure(isCurrent: () -> Bool, initiallyDifferent: Bool = false, readFocus: () -> WindowFocusResult,
                       activate: () -> Bool, beforeRetry: (WindowFocusResult) -> Bool = { _ in true },
                       wait: () -> Void) -> Bool {
        var attemptedActivation = false
        while isCurrent() {
            let result = initiallyDifferent && !attemptedActivation ? .different : readFocus()
            switch result {
            case .matched: return isCurrent()
            case .targetUnavailable, .unavailable(.timedOut),
                 .unavailable(.axError(AXError.apiDisabled.rawValue)): return false
            case .different, .unavailable: break
            }
            guard isCurrent() else { return false }
            if attemptedActivation {
                guard beforeRetry(result) else { return false }
                wait()
            } else {
                guard activate() else { return false }
                attemptedActivation = true
            }
        }
        return false
    }
}
