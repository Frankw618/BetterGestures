import Foundation
import GestureCore

/// avoid the clash with swiftui's `Gesture` protocol: in this module `Gesture` is always a trackpad gesture.
typealias Gesture = GestureCore.Gesture

/// ui name, description and grouping of gestures.
extension Gesture {
    /// full name, for places outside its group (live view, menu bar).
    var title: String {
        switch self {
        case .threeFingerTap: "3-finger tap"
        case .fourFingerTap: "4-finger tap"
        case .fiveFingerTap: "5-finger tap"
        case .threeFingerHold: "3-finger hold"
        case .fourFingerHold: "4-finger hold"
        case .fiveFingerHold: "5-finger hold"
        case .tipTapLeft: "TipTap left"
        case .tipTapRight: "TipTap right"
        case .twoAnchorTipTapLeft: "TipTap left · 2 resting"
        case .twoAnchorTipTapRight: "TipTap right · 2 resting"
        case .threeAnchorTipTapLeft: "TipTap left · 3 resting"
        case .threeAnchorTipTapRight: "TipTap right · 3 resting"
        case .threeFingerClick: "3-finger click"
        case .fourFingerClick: "4-finger click"
        case .fiveFingerClick: "5-finger click"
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
        switch self {
        case .tipTapLeft: "With one finger resting, tap briefly to its left"
        case .tipTapRight: "With one finger resting, tap briefly to its right"
        case .twoAnchorTipTapLeft: "With two fingers resting, tap to their left"
        case .twoAnchorTipTapRight: "With two fingers resting, tap to their right"
        case .threeAnchorTipTapLeft: "With three fingers resting, tap to their left"
        case .threeAnchorTipTapRight: "With three fingers resting, tap to their right"
        default: nil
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
