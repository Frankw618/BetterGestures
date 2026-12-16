import Foundation
import GestureCore
import Synchronization

/// The two app preferences survive changes to the gestures assigned in macOS.
struct OverviewFocusPreferences: Equatable, Sendable {
    private static let exposeKey = "focusOnAppExpose"
    private static let missionKey = "focusOnMissionControl"

    var appExpose: Bool
    var missionControl: Bool

    init(defaults: UserDefaults) {
        appExpose = defaults.bool(forKey: Self.exposeKey)
        missionControl = defaults.bool(forKey: Self.missionKey)
    }

    func saveChanges(from previous: Self, to defaults: UserDefaults) {
        if appExpose != previous.appExpose { defaults.set(appExpose, forKey: Self.exposeKey) }
        if missionControl != previous.missionControl { defaults.set(missionControl, forKey: Self.missionKey) }
    }

    func bindings(read: (String, String) -> Int? = Self.preference) -> OverviewBindings {
        guard appExpose || missionControl else { return .init() }
        // Up and down share the vertical swipe setting, but Dock can turn either one off.
        let down = appExpose && read("com.apple.dock", "showAppExposeGestureEnabled") == 1
        // The Trackpad pane defaults Mission Control to on and App Exposé to off.
        let up = missionControl && (read("com.apple.dock", "showMissionControlGestureEnabled") ?? 1) == 1
        guard down || up else { return .init() }
        func fingers(_ domain: String) -> OverviewBindings.Fingers {
            .init(three: read(domain, "TrackpadThreeFingerVertSwipeGesture") == 2 &&
                         read(domain, "TrackpadThreeFingerDrag") != 1,
                  four: read(domain, "TrackpadFourFingerVertSwipeGesture") == 2)
        }
        return .init(appExpose: down, missionControl: up,
                     builtIn: fingers("com.apple.AppleMultitouchTrackpad"),
                     external: fingers("com.apple.driver.AppleBluetoothMultitouch.trackpad"))
    }

    private static func preference(_ domain: String, _ key: String) -> Int? {
        if let value = CFPreferencesCopyAppValue(key as CFString, domain as CFString) {
            return (value as? NSNumber)?.intValue
        }
        // macOS also stores these under the current host. An explicit zero
        // from the device's own domain must take precedence over this fallback.
        let hostKey: String
        switch key {
        case "TrackpadThreeFingerVertSwipeGesture": hostKey = "com.apple.trackpad.threeFingerVertSwipeGesture"
        case "TrackpadFourFingerVertSwipeGesture": hostKey = "com.apple.trackpad.fourFingerVertSwipeGesture"
        case "TrackpadThreeFingerDrag": hostKey = "com.apple.trackpad.threeFingerDragGesture"
        default: return nil
        }
        return (CFPreferencesCopyValue(hostKey as CFString, kCFPreferencesAnyApplication,
                                     kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? NSNumber)?.intValue
    }
}

struct OverviewBindings: Equatable, Sendable {
    struct Fingers: Equatable, Sendable {
        var three = false
        var four = false

        func accepts(_ count: Int) -> Bool {
            switch count {
            case 3: three
            case 4, 5: four
            default: false
            }
        }
    }

    var appExpose = false
    var missionControl = false
    var builtIn = Fingers()
    var external = Fingers()

    var enabled: Bool { appExpose || missionControl }

    func permits(_ swipe: OverviewSwipe) -> Bool {
        guard (swipe.builtIn ? builtIn : external).accepts(swipe.fingers) else { return false }
        switch swipe.destination {
        case .appExpose: return appExpose
        case .missionControl: return missionControl
        case .onContact: return appExpose && missionControl && (4...5).contains(swipe.fingers)
        }
    }
}

struct OverviewSwipe: Equatable, Sendable {
    enum Destination: Sendable { case appExpose, missionControl, onContact }
    let destination: Destination
    let fingers: Int
    let builtIn: Bool
}

/// One continuous touch can enter only one overview, even if a fifth finger joins
/// or the user reverses direction to cancel. Only the short entry attempt is revocable.
struct OverviewSwipeTracker {
    final class Entry: Sendable {
        let swipe: OverviewSwipe
        private let cancelled = Atomic(false)
        init(_ swipe: OverviewSwipe) { self.swipe = swipe }
        var isCurrent: Bool { !cancelled.load(ordering: .acquiring) }
        func cancel() { cancelled.store(true, ordering: .releasing) }
    }

    private var origin: TouchFrame?
    private var decided = false
    private var entry: Entry?

    /// A fourth/fifth finger joining may reset the motion baseline, but it
    /// does not start a second preparation for the same contact sequence.
    var awaitingDirection: Bool { origin != nil }
    var interrupted: Bool { decided && entry == nil }

    mutating func blockUntilLift() {
        entry?.cancel()
        entry = nil
        decided = true
        origin = nil
    }

    // Fingers can already be moving when the last one lands. Do not lose
    // that frame waiting for displacement relative to a new origin.
    private static func velocityDirection(_ points: [TouchPoint]) -> Bool? {
        var vertical = 0.0, sideways = 0.0, lowest = 0.0, highest = 0.0
        var up = 0, down = 0
        for point in points {
            guard point.x.isFinite, point.y.isFinite, point.vx.isFinite, point.vy.isFinite else { return nil }
            vertical += point.vy
            sideways += abs(point.vx)
            lowest = min(lowest, point.vy)
            highest = max(highest, point.vy)
            if abs(point.vy) > max(0.12, abs(point.vx) * 1.5) {
                if point.vy > 0 { up += 1 } else { down += 1 }
            }
        }
        let rising = vertical > 0
        guard (rising ? up : down) >= 3, (rising ? -lowest : highest) <= 0.1,
              abs(vertical) > sideways * 2.1,
              max(highest, -lowest) < abs(vertical) / Double(points.count) * 2.25 else { return nil }
        return rising
    }

    private mutating func enter(_ frame: TouchFrame, upward: Bool, bindings: OverviewBindings) -> Entry? {
        let swipe = OverviewSwipe(destination: upward ? .missionControl : .appExpose,
                                  fingers: frame.pressedIDs.count, builtIn: frame.builtIn)
        guard bindings.permits(swipe) else { return nil }
        decided = true
        origin = nil
        let attempt = Entry(swipe)
        entry = attempt
        return attempt
    }

    mutating func process(_ frame: TouchFrame, previous: TouchFrame?, bindings: OverviewBindings,
                          blocked: Bool, allowEarly: Bool = false) -> Entry? {
        let points = frame.pressedTouches
        if points.isEmpty {
            entry?.cancel()
            self = .init()
            return nil
        }
        if blocked || frame.hasUncertainPalm || !frame.timestamp.isFinite ||
            points.count != frame.pressedIDs.count {
            blockUntilLift()
            return nil
        }
        if let previous, !previous.pressedTouches.isEmpty,
           frame.timestamp < previous.timestamp || (frame.frameID > 0 && previous.frameID > 0 &&
                                                   frame.frameID - 1 != previous.frameID) {
            blockUntilLift()
            return nil
        }
        guard !decided else { return nil }
        let fingers = frame.builtIn ? bindings.builtIn : bindings.external
        guard fingers.accepts(points.count) else {
            // Ignore staggered landings. Losing fingers from a candidate cannot
            // start another swipe on the way back up.
            if origin != nil || points.count > 5 { blockUntilLift() }
            return nil
        }
        let quick = allowEarly && points.count >= 4
        guard let start = origin, start.pressedIDs == frame.pressedIDs else {
            if let origin, !origin.pressedIDs.isStrictSubset(of: frame.pressedIDs) {
                blockUntilLift()
                return nil
            }
            origin = frame
            if quick, let upward = Self.velocityDirection(points) {
                return enter(frame, upward: upward, bindings: bindings)
            }
            return nil
        }

        var vertical = 0.0, sideways = 0.0
        var lowest = Double.infinity, highest = -Double.infinity
        var up = 0, down = 0
        var earlyUp = 0, earlyDown = 0
        for point in points {
            guard let initial = start.pressedTouches.first(where: { $0.id == point.id }) else { return nil }
            let dx = abs(point.x - initial.x), dy = point.y - initial.y
            vertical += dy
            sideways += dx
            lowest = min(lowest, dy)
            highest = max(highest, dy)
            if abs(dy) > max(0.0012, dx * 1.25) {
                if dy > 0 { earlyUp += 1 } else { earlyDown += 1 }
            }
            if abs(dy) > max(0.0024, dx * 0.88) {
                if dy > 0 { up += 1 } else { down += 1 }
            }
        }

        // Never reinterpret the return from a pinch or a Space swipe.
        let count = Double(points.count)
        let distance = abs(vertical) / count
        if (sideways / count >= 0.012 && sideways >= abs(vertical)) || highest - lowest > 0.045 {
            blockUntilLift()
            return nil
        }
        let upward = vertical > 0
        let least = upward ? lowest : -highest
        let furthest = upward ? highest : -lowest
        if quick, distance < 0.0025, sideways / count < 0.003,
           let rising = Self.velocityDirection(points), (rising ? lowest : -highest) >= -0.0015 {
            return enter(frame, upward: rising, bindings: bindings)
        }
        guard furthest < distance * 2.55 else { return nil }
        // A trailing fingertip often lands with a small opposite displacement,
        // particularly on downward swipes. Require three separate vertical
        // movements and no material reversal before taking the early path.
        let early = quick && distance >= 0.0015 &&
            abs(vertical) > sideways * 2.1 && least >= -0.0015 && furthest < distance * 2.25 &&
            (upward ? earlyUp : earlyDown) >= 3
        let normal = distance >= 0.009 && abs(vertical) > sideways * 1.9 && least > 0 &&
            (upward ? up : down) >= max(3, points.count - 1)
        guard normal || early else { return nil }
        let attempt = enter(frame, upward: upward, bindings: bindings)
        if normal && attempt == nil { blockUntilLift() }
        return attempt
    }
}
