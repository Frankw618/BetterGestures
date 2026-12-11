import Foundation
import GestureCore

/// avoid the clash with swiftui's `Gesture` protocol: in this module `Gesture` is always a trackpad gesture.
typealias Gesture = GestureCore.Gesture

/// ui name, description and grouping of gestures.
extension Gesture {
    /// full name, for places outside its group (live view, menu bar).
    var title: String {
        switch self {
        case .threeFingerTap: String(localized: "3 parmak dokunma")
        case .fourFingerTap: String(localized: "4 parmak dokunma")
        case .fiveFingerTap: String(localized: "5 parmak dokunma")
        case .threeFingerHold: String(localized: "3 parmak basılı tut")
        case .fourFingerHold: String(localized: "4 parmak basılı tut")
        case .fiveFingerHold: String(localized: "5 parmak basılı tut")
        case .tipTapLeft: String(localized: "TipTap sol")
        case .tipTapRight: String(localized: "TipTap sağ")
        case .twoAnchorTipTapLeft: String(localized: "TipTap sol · 2 sabit")
        case .twoAnchorTipTapRight: String(localized: "TipTap sağ · 2 sabit")
        case .threeAnchorTipTapLeft: String(localized: "TipTap sol · 3 sabit")
        case .threeAnchorTipTapRight: String(localized: "TipTap sağ · 3 sabit")
        case .threeFingerClick: String(localized: "3 parmak tıklama")
        case .fourFingerClick: String(localized: "4 parmak tıklama")
        case .fiveFingerClick: String(localized: "5 parmak tıklama")
        }
    }

    /// name inside its group, where the group's title says the rest.
    var rowTitle: String {
        switch kind {
        case .tap(let fingers), .hold(let fingers), .click(let fingers):
            String(localized: "\(fingers) parmak")
        case .tipTap: title
        }
    }

    /// only where the name isn't enough; other rows are explained by their group's footer.
    var subtitle: String? {
        switch self {
        case .tipTapLeft: String(localized: "Bir parmak dururken soluna kısa dokun")
        case .tipTapRight: String(localized: "Bir parmak dururken sağına kısa dokun")
        case .twoAnchorTipTapLeft: String(localized: "İki parmak dururken soluna dokun")
        case .twoAnchorTipTapRight: String(localized: "İki parmak dururken sağına dokun")
        case .threeAnchorTipTapLeft: String(localized: "Üç parmak dururken soluna dokun")
        case .threeAnchorTipTapRight: String(localized: "Üç parmak dururken sağına dokun")
        default: nil
        }
    }
}

enum GestureGroup: CaseIterable, Identifiable {
    case taps, holds, clicks, tipTap

    var id: Self { self }

    var title: String {
        switch self {
        case .taps: String(localized: "Tek dokunuş")
        case .holds: String(localized: "Basılı tutma")
        case .clicks: String(localized: "Tıklama")
        case .tipTap: String(localized: "TipTap")
        }
    }

    var footer: String {
        switch self {
        case .taps: String(localized: "Parmakları kıpırdatmadan kısa süre değdirip kaldırın.")
        case .holds: String(localized: "Parmakları kıpırdatmadan bir an bekletin. Kaldırmadan tetiklenir.")
        case .clicks: String(localized: "Parmaklar dururken trackpad'e bastırıp tıklayın. Eşlenmiş tıklama jesti tetiklendiğinde tıklamanın kendisi uygulamaya gitmez. Eşlenmemişse tıklama normal çalışır.")
        case .tipTap: String(localized: "Sabit parmaklar kalkmadan art arda dokunabilirsiniz.")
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
