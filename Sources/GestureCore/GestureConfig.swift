import Foundation

/// gestures we can recognize. raw values are the keys in the config file.
public enum Gesture: String, Sendable, CaseIterable, Codable, Identifiable {
    case threeFingerTap
    case fourFingerTap
    case fiveFingerTap
    case threeFingerHold
    case fourFingerHold
    case fiveFingerHold
    /// one finger rests, one finger taps.
    case tipTapRight
    case tipTapLeft
    /// two fingers rest, one finger taps.
    case twoAnchorTipTapRight
    case twoAnchorTipTapLeft
    /// three fingers rest, one finger taps.
    case threeAnchorTipTapRight
    case threeAnchorTipTapLeft
    /// press the trackpad down (a physical click) while the fingers are on it.
    case threeFingerClick
    case fourFingerClick
    case fiveFingerClick

    public var id: String { rawValue }

    public static let threeAnchorTipTaps: Set<Gesture> = [.threeAnchorTipTapLeft, .threeAnchorTipTapRight]
    static let holds: Set<Gesture> = Set(allCases.filter { if case .hold = $0.kind { true } else { false } })

    public enum TipTapLayout: CaseIterable, Hashable, Sendable { case oneAnchor, twoAnchors, threeAnchors }
    public enum Kind: Hashable, Sendable {
        case tap(Int), hold(Int), click(Int)
        case tipTap(TipTapLayout, right: Bool)
    }

    /// The config identifier stays stable; recognition and presentation share its meaning.
    public var kind: Kind {
        switch self {
        case .threeFingerTap: .tap(3)
        case .fourFingerTap: .tap(4)
        case .fiveFingerTap: .tap(5)
        case .threeFingerHold: .hold(3)
        case .fourFingerHold: .hold(4)
        case .fiveFingerHold: .hold(5)
        case .threeFingerClick: .click(3)
        case .fourFingerClick: .click(4)
        case .fiveFingerClick: .click(5)
        case .tipTapLeft: .tipTap(.oneAnchor, right: false)
        case .tipTapRight: .tipTap(.oneAnchor, right: true)
        case .twoAnchorTipTapLeft: .tipTap(.twoAnchors, right: false)
        case .twoAnchorTipTapRight: .tipTap(.twoAnchors, right: true)
        case .threeAnchorTipTapLeft: .tipTap(.threeAnchors, right: false)
        case .threeAnchorTipTapRight: .tipTap(.threeAnchors, right: true)
        }
    }

    private static let byKind = Dictionary(allCases.map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })

    public static func matching(_ kind: Kind) -> Gesture? { byKind[kind] }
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

    /// Posting and the single asynchronous completion must agree on this exact chord.
    public var isPointerClose: Bool {
        guard case .focusedShortcut(let key) = self else { return false }
        return key.sameKeys(as: .commandW)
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
        self.gestures = gestures.filter { !Self.retiredGestures.contains($0.key) }
        self.excludedBundleIDs = excludedBundleIDs
        self.tuning = tuning
    }

    // Only prune these exact retired identifiers. Preserve unknown and future mappings.
    private static let retiredGestures = Set(["three", "four", "five"].flatMap { fingers in
        ["Left", "Right", "Up", "Down"].map { fingers + "FingerSwipe" + $0 }
    }).union(["threeFingerDoubleTap", "fourFingerDoubleTap", "fiveFingerDoubleTap",
              "twoFingerTipTapLeft", "twoFingerTipTapRight"])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gestures = try c.decode([String: String].self, forKey: .gestures).filter { !Self.retiredGestures.contains($0.key) }
        excludedBundleIDs = try c.decodeIfPresent(Set<String>.self, forKey: .excludedBundleIDs) ?? []
        tuning = try c.decodeIfPresent(RecognizerTuning.self, forKey: .tuning) ?? RecognizerTuning()
    }

    /// New configurations start with the three personal bindings.
    public static let `default` = GestureConfig(gestures: [
        Gesture.threeFingerTap.rawValue: "cmd+click",
        Gesture.twoAnchorTipTapLeft.rawValue: "focus+cmd+w",
        Gesture.twoAnchorTipTapRight.rawValue: "focus+cmd+t",
    ], excludedBundleIDs: ["com.example.ExcludedApp"])

    public struct Resolved: Sendable, Equatable {
        /// All editable, valid assignments, including any paused by a conflict.
        public let configuredBindings: [Gesture: GestureAction]
        /// Only these bindings may reach the recognizer and sender.
        public let bindings: [Gesture: GestureAction]
        public let inactiveBindings: Set<Gesture>
        /// entries that couldn't be read; turned into text by the ui layer.
        public var warnings: [Warning]
    }

    public enum Warning: Sendable, Equatable, Hashable {
        case unknownGesture(String)
        case invalidShortcut(gesture: String, KeyShortcut.ParseError)
        case threeAnchorTipTapsPaused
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
        var inactive = Set<Gesture>()
        if bindings[.threeFingerHold] != nil {
            for gesture in Gesture.threeAnchorTipTaps where bindings[gesture] != nil {
                inactive.insert(gesture)
            }
        }
        var active = bindings
        for gesture in inactive { active.removeValue(forKey: gesture) }
        if !inactive.isEmpty { warnings.append(.threeAnchorTipTapsPaused) }
        return Resolved(configuredBindings: bindings, bindings: active, inactiveBindings: inactive, warnings: warnings)
    }
}
