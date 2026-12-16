import Foundation
import GestureCore

/// avoid the clash with swiftui's `Gesture` protocol: in this module `Gesture` is always a trackpad gesture.
typealias Gesture = GestureCore.Gesture

/// ui name, description and grouping of gestures.
extension Gesture {
    /// full name, for places outside its group (live view, menu bar).
    var title: String {
        switch kind {
        case .tap(let count): return "\(count)-finger tap"
        case .hold(let count): return "\(count)-finger hold"
        case .click(let count): return "\(count)-finger click"
        case .tipTap(let layout, let right):
            let name = right ? "TipTap right" : "TipTap left"
            switch layout {
            case .oneAnchor: return name
            case .twoAnchors: return name + " · 2 resting"
            case .threeAnchors: return name + " · 3 resting"
            }
        }
    }

    /// name inside its group, where the group's title says the rest.
    var rowTitle: String {
        switch kind {
        case .tap(let fingers), .hold(let fingers), .click(let fingers):
            "\(fingers) fingers"
        case .tipTap: title
        }
    }

    /// only where the name isn't enough; other rows are explained by their group's footer.
    var subtitle: String? {
        guard case .tipTap(let layout, let right) = kind else { return nil }
        let side = right ? "right" : "left"
        switch layout {
        case .oneAnchor: return "With one finger resting, tap briefly to its " + side
        case .twoAnchors: return "With two fingers resting, tap to their " + side
        case .threeAnchors: return "With three fingers resting, tap to their " + side
        }
    }
}

enum GestureGroup: CaseIterable, Identifiable {
    case taps, holds, clicks, tipTap

    var id: Self { self }

    var title: String {
        switch self {
        case .taps: "Single tap"
        case .holds: "Hold"
        case .clicks: "Clicks"
        case .tipTap: "TipTap"
        }
    }

    var footer: String {
        switch self {
        case .taps: "Touch the fingers down briefly without moving them, then lift."
        case .holds: "Rest the fingers without moving them for a moment. Triggers without lifting."
        case .clicks: "Press the trackpad down to click while the fingers rest on it. When a mapped click gesture triggers, the click itself isn’t passed to the app. Unmapped clicks work normally."
        case .tipTap: "You can tap repeatedly as long as the resting fingers stay down."
        }
    }

    var gestures: [Gesture] {
        let kinds: [Gesture.Kind]
        switch self {
        case .taps: kinds = (3...5).map(Gesture.Kind.tap)
        case .holds: kinds = (3...5).map(Gesture.Kind.hold)
        case .clicks: kinds = (3...5).map(Gesture.Kind.click)
        case .tipTap: kinds = Gesture.TipTapLayout.allCases.flatMap { [.tipTap($0, right: false), .tipTap($0, right: true)] }
        }
        return kinds.compactMap(Gesture.matching)
    }
}
