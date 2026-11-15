import AppKit

/// An optically simplified version of the app icon's trackpad and three touch points.
@MainActor
enum MenuBarIcon {
    static let enabled = make(enabled: true)
    static let disabled = make(enabled: false)

    static func make(enabled: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 16), flipped: false) { _ in
            let ink = NSColor.black.withAlphaComponent(enabled ? 1 : 0.45)
            let frame = NSRect(x: 1.5, y: 1.5, width: 19, height: 13)
            let outline = NSBezierPath(roundedRect: frame, xRadius: 2.2, yRadius: 2.2)
            outline.lineWidth = 1.2
            ink.setStroke()
            outline.stroke()

            ink.setFill()
            for dot in [NSRect(x: 4.7, y: 4.2, width: 4.4, height: 4.4),
                        NSRect(x: 9.8, y: 7.1, width: 3.5, height: 3.5),
                        NSRect(x: 14.2, y: 6.0, width: 2.7, height: 2.7)] {
                NSBezierPath(ovalIn: dot).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = enabled
            ? String(localized: "BetterGestures (etkin)")
            : String(localized: "BetterGestures (kapalı)")
        return image
    }
}
