import ApplicationServices

/// Keep absence, unsupported APIs and failed reads distinct: only an explicitly unsupported
/// system focus API permits the older application-level proof.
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

/// The same precedence is used for a pointer hit and a focused control. In particular, a
/// sheet's AXWindow is its mother window, so it must never override a resolved sheet.
struct WindowSurfaceResolver<Element> {
    let role: (Element) -> WindowRead<String>
    let elementAttribute: (Element, String) -> WindowRead<Element>
    let sameElement: (Element, Element) -> Bool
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

enum WindowFocus {
    static func evaluate<Element>(target: WindowSurface<Element>, systemFocus: () -> WindowRead<Element>,
                                  resolver: WindowSurfaceResolver<Element>,
                                  legacyFocus: () -> WindowFocusResult) -> WindowFocusResult {
        guard resolver.canContinue() else { return .unavailable(.timedOut) }
        let read = systemFocus()
        guard resolver.canContinue() else { return .unavailable(.timedOut) }
        switch read {
        case .value(let focused):
            switch resolver.surface(containing: focused) {
            case .value(let surface):
                return resolver.sameElement(surface.element, target.element) ? .matched : .different
            case .unavailable(let reason): return .unavailable(reason)
            }
        case .unavailable(.unsupported) where target.kind == .window:
            let result = legacyFocus()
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
    /// the regular bound even on a failed/late read, especially after the final 35 ms check.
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
