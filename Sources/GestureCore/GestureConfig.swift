import Foundation

/// gestures we can recognize. raw values are the keys in the config file.
public enum Gesture: String, Sendable, CaseIterable, Codable, Identifiable {
    case threeFingerTap
    case fourFingerTap
    case fiveFingerTap
    case threeFingerDoubleTap
    case fourFingerDoubleTap
    case fiveFingerDoubleTap
    case threeFingerHold
    case fourFingerHold
    case fiveFingerHold
    /// one finger rests, one finger taps.
    case tipTapRight
    case tipTapLeft
    /// two fingers rest, one finger taps.
    case twoAnchorTipTapRight
    case twoAnchorTipTapLeft
    /// one finger rests, two fingers tap together.
    case twoFingerTipTapRight
    case twoFingerTipTapLeft
    case threeFingerSwipeLeft
    case threeFingerSwipeRight
    case threeFingerSwipeUp
    case threeFingerSwipeDown
    case fourFingerSwipeLeft
    case fourFingerSwipeRight
    case fourFingerSwipeUp
    case fourFingerSwipeDown
    case fiveFingerSwipeLeft
    case fiveFingerSwipeRight
    case fiveFingerSwipeUp
    case fiveFingerSwipeDown
    /// press the trackpad down (a physical click) while the fingers are on it.
    case threeFingerClick
    case fourFingerClick
    case fiveFingerClick

    public var id: String { rawValue }

    public enum SwipeDirection: CaseIterable, Hashable, Sendable { case left, right, up, down }
    public enum TipTapLayout: CaseIterable, Hashable, Sendable { case oneAnchor, twoAnchors, twoTappers }
    public enum Kind: Hashable, Sendable {
        case tap(Int), doubleTap(Int), hold(Int), click(Int), swipe(Int, SwipeDirection)
        case tipTap(TipTapLayout, right: Bool)
    }

    /// The config identifier stays stable; recognition and presentation share its meaning.
    public var kind: Kind {
        switch self {
        case .threeFingerTap: .tap(3)
        case .fourFingerTap: .tap(4)
        case .fiveFingerTap: .tap(5)
        case .threeFingerDoubleTap: .doubleTap(3)
        case .fourFingerDoubleTap: .doubleTap(4)
        case .fiveFingerDoubleTap: .doubleTap(5)
        case .threeFingerHold: .hold(3)
        case .fourFingerHold: .hold(4)
        case .fiveFingerHold: .hold(5)
        case .threeFingerClick: .click(3)
        case .fourFingerClick: .click(4)
        case .fiveFingerClick: .click(5)
        case .threeFingerSwipeLeft: .swipe(3, .left)
        case .threeFingerSwipeRight: .swipe(3, .right)
        case .threeFingerSwipeUp: .swipe(3, .up)
        case .threeFingerSwipeDown: .swipe(3, .down)
        case .fourFingerSwipeLeft: .swipe(4, .left)
        case .fourFingerSwipeRight: .swipe(4, .right)
        case .fourFingerSwipeUp: .swipe(4, .up)
        case .fourFingerSwipeDown: .swipe(4, .down)
        case .fiveFingerSwipeLeft: .swipe(5, .left)
        case .fiveFingerSwipeRight: .swipe(5, .right)
        case .fiveFingerSwipeUp: .swipe(5, .up)
        case .fiveFingerSwipeDown: .swipe(5, .down)
        case .tipTapLeft: .tipTap(.oneAnchor, right: false)
        case .tipTapRight: .tipTap(.oneAnchor, right: true)
        case .twoAnchorTipTapLeft: .tipTap(.twoAnchors, right: false)
        case .twoAnchorTipTapRight: .tipTap(.twoAnchors, right: true)
        case .twoFingerTipTapLeft: .tipTap(.twoTappers, right: false)
        case .twoFingerTipTapRight: .tipTap(.twoTappers, right: true)
        }
    }

    private static let byKind = Dictionary(allCases.map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })

    public static func matching(_ kind: Kind) -> Gesture? { byKind[kind] }
    public static let doubleTaps = allCases.compactMap(\.doubleTap)

    var doubleTap: Gesture? {
        guard case .tap(let fingers) = kind else { return nil }
        return Self.matching(.doubleTap(fingers))
    }
}

public enum GestureAction: Equatable, Sendable {
    case shortcut(KeyShortcut)
    case focusedShortcut(KeyShortcut)
    case commandClick

    public init(parsing text: String) throws(KeyShortcut.ParseError) {
        let parts = text.split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let tokens = parts.map { $0.lowercased() }
        if tokens == ["cmd", "click"] {
            self = .commandClick
        } else if tokens.first == "focus" {
            self = .focusedShortcut(try KeyShortcut(parsing: parts.dropFirst().joined(separator: "+")))
        } else {
            self = .shortcut(try KeyShortcut(parsing: text))
        }
    }

    public var text: String {
        switch self {
        case .shortcut(let shortcut): shortcut.text
        case .focusedShortcut(let shortcut): "focus+" + shortcut.text
        case .commandClick: "cmd+click"
        }
    }
}

/// contents of ~/.config/better-gestures/config.json.
public struct GestureConfig: Sendable, Equatable, Codable {
    /// gesture name → action text (e.g. "cmd+shift+]" or "focus+cmd+w").
    public var gestures: [String: String]
    public var excludedBundleIDs: Set<String>
    /// recognition thresholds; defaults are used if missing from the file or incomplete.
    public var tuning: RecognizerTuning

    public init(gestures: [String: String], excludedBundleIDs: Set<String> = [],
                tuning: RecognizerTuning = RecognizerTuning()) {
        self.gestures = gestures
        self.excludedBundleIDs = excludedBundleIDs
        self.tuning = tuning
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gestures = try c.decode([String: String].self, forKey: .gestures)
        excludedBundleIDs = try c.decodeIfPresent(Set<String>.self, forKey: .excludedBundleIDs) ?? []
        tuning = try c.decodeIfPresent(RecognizerTuning.self, forKey: .tuning) ?? RecognizerTuning()
    }

    /// unmapped gestures are still recognized and show up in the debug log as "no mapping".
    public static let `default` = GestureConfig(gestures: [
        Gesture.threeFingerTap.rawValue: "cmd+click",
        Gesture.twoAnchorTipTapLeft.rawValue: "focus+cmd+w",
        Gesture.twoAnchorTipTapRight.rawValue: "focus+cmd+t",
    ], excludedBundleIDs: ["com.example.ExcludedApp"])

    public struct Resolved: Sendable, Equatable {
        public var bindings: [Gesture: GestureAction]
        /// entries that couldn't be read; turned into text by the ui layer.
        public var warnings: [Warning]
    }

    public enum Warning: Sendable, Equatable, Hashable {
        case unknownGesture(String)
        case invalidShortcut(gesture: String, KeyShortcut.ParseError)
    }

    /// validates the texts and turns them into shortcuts; bad entries are skipped and returned as warnings.
    public func resolve() -> Resolved {
        var bindings: [Gesture: GestureAction] = [:]
        var warnings: [Warning] = []
        for (name, text) in gestures.sorted(by: { $0.key < $1.key }) {
            guard let gesture = Gesture(rawValue: name) else {
                warnings.append(.unknownGesture(name))
                continue
            }
            do {
                bindings[gesture] = try GestureAction(parsing: text)
            } catch {
                warnings.append(.invalidShortcut(gesture: name, error))
            }
        }
        return Resolved(bindings: bindings, warnings: warnings)
    }
}
