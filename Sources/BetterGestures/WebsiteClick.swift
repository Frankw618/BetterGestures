import AppKit
import WindowFocusKit

/// An exception for mapped Command-click gestures only. Never observe browsing
/// outside a gesture or keep a URL beyond the final target check.
enum WebsiteClick {
    enum Observation: Equatable, Sendable {
        case ordinary
        case page(URL)
        case unavailable(knownPage: URL? = nil)
        case targetChanged
    }

    static func usesMiddleButton(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
        let domain = host.hasSuffix(".") ? String(host.dropLast()) : host
        return domain == "bilibili.com" || domain.hasSuffix(".bilibili.com")
    }

    /// An absent top-level URL can still be a confirmed toolbar hit. Conversely
    /// an AX error while testing a known video page cannot authorize a left click.
    static func classify<Element>(url: URL?, hit: () -> WebAreaSearch.Hit<Element>) -> Observation {
        if let url, !usesMiddleButton(url) { return .page(url) }
        switch hit() {
        case .browserControl: return .ordinary
        case .webArea: return url.map(Observation.page) ?? .unavailable()
        case .unavailable: return .unavailable(knownPage: url)
        }
    }

    /// Use the AppKit hit window, including a background browser. Neither the
    /// menu-bar owner nor the link destination identifies the current document.
    static func page(at point: CGPoint, window: WindowIdentity, check: DispatchCheck) -> Observation {
        guard check.current() else { return .targetChanged }
        if window.pid == getpid() { return .ordinary }
        guard window.pid > 0, let app = NSRunningApplication(processIdentifier: window.pid),
              !app.isTerminated else { return .targetChanged }
        guard let bundle = app.bundleIdentifier else { return .unavailable() }
        guard let browser = BrowserApplication(rawValue: bundle) else { return .ordinary }
        let deadline = min(check.deadline, .now() + .milliseconds(120))
        let lookup = WindowLookup(until: deadline, canContinue: check.current)
        let owner = AXUIElementCreateApplication(window.pid)
        guard lookup.prepare(owner) else { return .unavailable() }
        var raw: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(owner, Float(point.x), Float(point.y), &raw)
        guard AccessibilityRevocations.shared.observe(status, current: lookup.isCurrent) == .success,
              let hit = raw, lookup.isCurrent,
              case .value(let surface) = lookup.readElement(hit, kAXWindowAttribute),
              let pid = lookup.owner(of: surface) else { return .unavailable() }
        guard pid == window.pid else { return .targetChanged }
        let number = lookup.readWindowNumber(of: surface)
        if case .value(let id) = number, id != window.id { return .targetChanged }
        guard lookup.isCurrent,
              WindowGeometry.match(window, ownerPID: pid, windowNumber: number, geometryMatches: {
                  lookup.surface(in: owner, matching: window, requiringUniqueGeometry: true)?.element == surface
              }) != nil else { return .unavailable() }

        let url = browser.selectedURL(in: surface, timeout: 0.09, isCurrent: { lookup.isCurrent })
        let result = classify(url: url) {
            WebAreaSearch.hit(hit, isCurrent: { lookup.isCurrent }, role: lookup.readRole,
                              parent: { lookup.readElement($0, kAXParentAttribute) })
        }
        guard !app.isTerminated, check.current() else { return .targetChanged }
        return lookup.isCurrent ? result : .unavailable(knownPage: url)
    }
}
