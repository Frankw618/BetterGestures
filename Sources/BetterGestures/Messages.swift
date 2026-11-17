import Foundation
import GestureCore

extension GestureOutcome {
    var label: String {
        switch self {
        case .pending: String(localized: "Sırada")
        case .sent: String(localized: "Gönderildi")
        case .preview: String(localized: "Ayarlar önizlemesi")
        case .disabled: String(localized: "Jestler kapalı")
        case .unmapped: String(localized: "eşleme yok")
        case .timedOut: String(localized: "Süre doldu")
        case .cancelled: String(localized: "İptal edildi")
        case .permissionDenied: String(localized: "Erişilebilirlik izni yok")
        case .targetChanged: String(localized: "Hedef değişti")
        case .targetUnavailable: String(localized: "Hedef doğrulanamadı")
        case .focusFailed: String(localized: "Pencere odaklanamadı")
        case .eventCreationFailed: String(localized: "Giriş olayı oluşturulamadı")
        case .excludedApplication: String(localized: "Uygulama hariç tutuldu")
        case .rejected(let reason): reason.text
        }
    }
}

enum GestureMeasurement {
    private static func number(_ value: Double, decimals: Int) -> String {
        // Hand-edited settings can exceed the slider range by many orders of magnitude.
        if abs(value) >= 1_000_000 || (value != 0 && abs(value) < 0.5 * pow(10.0, -Double(decimals))) {
            return value.formatted(.number.notation(.scientific).precision(.significantDigits(1...4)))
        }
        return value.formatted(.number.precision(.fractionLength(decimals)))
    }

    static func duration(_ seconds: Double) -> String {
        let milliseconds = seconds * 1000
        if !milliseconds.isFinite { return number(seconds, decimals: 0) + " s" }
        if abs(milliseconds) >= 1_000_000 || (milliseconds != 0 && abs(milliseconds) < 0.5) {
            return number(milliseconds, decimals: 0) + " ms"
        }
        return milliseconds.formatted(.number.grouping(.never).precision(.fractionLength(0))) + " ms"
    }

    static func distance(_ value: Double) -> String {
        if abs(value) >= 10_000 || (value != 0 && abs(value) < 0.0005) {
            return value.formatted(.percent.notation(.scientific).precision(.significantDigits(1...4)))
        }
        return value.formatted(.percent.precision(.fractionLength(1)))
    }

    static func ratio(_ value: Double) -> String { number(value, decimals: 2) }

    static func axisDistances(_ value: Double, width: Double, height: Double) -> String {
        "↔ ≈ " + number(value * width, decimals: 1) + " mm · ↕ ≈ " + number(value * height, decimals: 1) + " mm"
    }
}

/// ui (localized) text for the rejection reasons and warnings the core returns.

extension RejectionReason {
    var text: String {
        switch self {
        case .extraFingerLanded: String(localized: "fazladan parmak indi")
        case .anchorLifted: String(localized: "sabit parmak kalktı")
        case .anchorMoved(let value, let limit):
            String(localized: "sabit parmak kaydı \(Self.distance(value)) > \(Self.distance(limit))")
        case .tapperMoved(let value, let limit):
            String(localized: "dokunan parmak kaydı \(Self.distance(value)) > \(Self.distance(limit))")
        case .tooLong(let value, let limit):
            String(localized: "süre \(GestureMeasurement.duration(value)) > \(GestureMeasurement.duration(limit))")
        case .tappersOnBothSides: String(localized: "dokunan parmaklar sabitlerin iki yanında")
        case .moved(let value, let limit):
            String(localized: "kayma \(Self.distance(value)) > \(Self.distance(limit))")
        case .diagonal(let ratio, let limit):
            String(localized: "çapraz: yan/ana oran \(Self.ratio(ratio)) > \(Self.ratio(limit))")
        case .fingersDisagree(let weakest, let needed):
            String(localized: "parmaklar aynı yöne gitmiyor: \(Self.distance(weakest)) < \(Self.distance(needed))")
        }
    }

    /// Normalized displacement; each axis is relative to its own trackpad dimension.
    private static func distance(_ value: Double) -> String {
        GestureMeasurement.distance(value)
    }

    private static func ratio(_ value: Double) -> String {
        GestureMeasurement.ratio(value)
    }
}

extension GestureConfig.Warning {
    var text: String {
        switch self {
        case .unknownGesture(let name):
            String(localized: "Bilinmeyen jest: \(name)")
        case .invalidShortcut(let gesture, let error):
            "\(gesture): \(error.text)"
        }
    }
}

extension KeyShortcut.ParseError {
    var text: String {
        switch self {
        case .empty: String(localized: "boş kısayol")
        case .missingKey(let s): String(localized: "tuş yok: “\(s)”")
        case .unknownToken(let token): String(localized: "bilinmeyen tuş ya da değiştirici: “\(token)”")
        case .multipleKeys(let s): String(localized: "birden fazla tuş: “\(s)”")
        }
    }
}
