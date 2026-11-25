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
struct WindowSurfaceResolver<Element> {
    let role: (Element) -> WindowRead<String>
    let elementAttribute: (Element, String) -> WindowRead<Element>
    let canContinue: () -> Bool

    func surface(containing element: Element) -> WindowRead<WindowSurface<Element>> {
        guard canContinue() else { return .unavailable(.timedOut) }
        switch role(element) {
        case .value(let role):
            if let kind = WindowSurfaceKind(role: role) {
                return canContinue() ? .value(.init(element: element, kind: kind)) : .unavailable(.timedOut)
            }
        case .unavailable(let reason): return .unavailable(reason)
        }
        guard canContinue() else { return .unavailable(.timedOut) }
        switch elementAttribute(element, kAXTopLevelUIElementAttribute) {
        case .value(let top): return checkedSurface(top)
        case .unavailable(.unsupported), .unavailable(.noValue): break
        case .unavailable(let reason): return .unavailable(reason)
        }
        guard canContinue() else { return .unavailable(.timedOut) }
        switch elementAttribute(element, kAXWindowAttribute) {
        case .value(let window): return checkedSurface(window, mustBeWindow: true)
        case .unavailable(let reason): return .unavailable(reason)
        }
    }

    private func checkedSurface(_ element: Element, mustBeWindow: Bool = false) -> WindowRead<WindowSurface<Element>> {
        guard canContinue() else { return .unavailable(.timedOut) }
        let read = role(element)
        guard canContinue() else { return .unavailable(.timedOut) }
        switch read {
        case .value(let role):
            guard let kind = WindowSurfaceKind(role: role), !mustBeWindow || kind == .window else {
                return .unavailable(.invalidValue)
            }
            return .value(.init(element: element, kind: kind))
        case .unavailable(let reason): return .unavailable(reason)
        }
    }
}

enum WindowFocusResult: Equatable {
    case matched, different
    case unavailable(WindowReadFailure)
}

/// The application's key window can identify the frozen target even when the server does
/// not enumerate its windows. Explicit noValue requires the additional ordinary-window proof.
struct WindowApplicationFocus<Element> {
    let frontmost: () -> WindowRead<Bool>
    let focusedElement: () -> WindowRead<Element>
    let focusedWindow: () -> WindowRead<Element>
    let role: (Element) -> WindowRead<String>
    let subrole: (Element) -> WindowRead<String>
    let modal: (Element) -> WindowRead<Bool>
    let minimized: (Element) -> WindowRead<Bool>

    func evaluate(absence: WindowReadFailure, matchesTarget: (Element) -> Bool,
                  sameElement: (Element, Element) -> Bool, canContinue: () -> Bool) -> WindowFocusResult {
        func checked<Value>(_ operation: () -> WindowRead<Value>) -> WindowRead<Value> {
            guard canContinue() else { return .unavailable(.timedOut) }
            let result = operation()
            return canContinue() ? result : .unavailable(.timedOut)
        }
        func require<Value>(_ operation: () -> WindowRead<Value>, matches: (Value) -> Bool) -> WindowFocusResult? {
            switch checked(operation) {
            case .value(let value): return matches(value) ? nil : .different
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
        let matches = matchesTarget(keyWindow)
        guard canContinue() else { return .unavailable(.timedOut) }
        guard matches else { return .different }
        if let failure = require({ role(keyWindow) }, matches: { $0 == kAXWindowRole }) { return failure }
        if absence == .unsupported { return .matched }
        if let failure = require({ subrole(keyWindow) }, matches: { $0 == kAXStandardWindowSubrole }) { return failure }
        if let failure = require({ modal(keyWindow) }, matches: { !$0 }) { return failure }
        if let failure = require({ minimized(keyWindow) }, matches: { !$0 }) { return failure }
        if let failure = require(focusedWindow, matches: { sameElement($0, keyWindow) }) { return failure }
        if let failure = require(frontmost, matches: { $0 }) { return failure }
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
        guard isCurrent() else { return false }
        if readFocus() == .matched { return isCurrent() }
        guard isCurrent(), activate() else { return false }
        while isCurrent() {
            if readFocus() == .matched { return isCurrent() }
            guard isCurrent() else { return false }
            wait()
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
