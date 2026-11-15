import AppKit

/// An optically simplified version of the app icon's three swipe paths.
@MainActor
enum MenuBarIcon {
    static let enabled = make(enabled: true)
    static let disabled = make(enabled: false)

    static func make(enabled: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 16), flipped: false) { _ in
            NSColor.black.withAlphaComponent(enabled ? 1 : 0.45).setStroke()
            let paths = NSBezierPath()
            paths.lineWidth = 1.9
            paths.lineCapStyle = .round

            // At menu bar size a single Bézier per finger keeps the gaps open.
            for start in [NSPoint(x: 2, y: 8.4), NSPoint(x: 5.1, y: 5), NSPoint(x: 8.2, y: 1.6)] {
                paths.move(to: start)
                paths.curve(to: NSPoint(x: start.x + 11.8, y: start.y + 6),
                            controlPoint1: NSPoint(x: start.x + 5.7, y: start.y),
                            controlPoint2: NSPoint(x: start.x + 6.1, y: start.y + 6))
            }
            paths.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = enabled
            ? String(localized: "BetterGestures (etkin)")
            : String(localized: "BetterGestures (kapalı)")
        return image
    }
}
