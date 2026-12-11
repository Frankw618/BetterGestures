import Foundation
import GestureCore

extension GestureOutcome {
    var label: String {
        switch self {
        case .pending: String(localized: "Sırada")
        case .sent: String(localized: "Gönderildi")
        case .close(let result): [String(localized: "Gönderildi"), result.label].joined(separator: " · ")
        case .closeNotSent(let failure, let result):
            [String(localized: "Gönderilmedi"), failure.label, result.label].joined(separator: " · ")
        case .preview: String(localized: "Ayarlar önizlemesi")
        case .disabled: String(localized: "Jestler kapalı")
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

private extension CloseFocusResult {
    var label: String {
        switch self {
        case .restored: String(localized: "İlk pencereye dönüldü")
        case .targetStillVisible: String(localized: "Hedef pencere açık ve odakta bırakıldı")
        case .alreadyFocused: String(localized: "Hedef zaten odaktaydı")
        case .originUnavailable: String(localized: "İlk pencere belirlenemedi")
        case .prompt: String(localized: "İletişim kutusu odakta bırakıldı")
        case .userChanged: String(localized: "Seçtiğiniz odak korundu")
        case .originalUnavailable: String(localized: "İlk pencere artık kullanılamıyor")
        case .unconfirmed: String(localized: "İlk pencerenin odağı doğrulanamadı")
        case .restoreFailed: String(localized: "İlk pencereye dönüş doğrulanamadı")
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

    /// Keep ordinary labels short, but distinguish the two sides of a rejection near its limit.
    static func comparison(_ value: Double, _ limit: Double, as unit: RecognizerTuning.Field.Unit) -> (String, String) {
        let compact: (Double) -> String = switch unit {
        case .duration: duration
        case .distance: distance
        }
        let labels = (compact(value), compact(limit))
        guard value != limit, labels.0 == labels.1 else { return labels }

        // For very close durations use seconds to avoid losing the difference in conversion to ms.
        let scientific = max(abs(value), abs(limit)) >= 10_000 || max(abs(value), abs(limit)) < 0.0005
        for digits in [4, 6, 10, 17] {
            let number = FloatingPointFormatStyle<Double>.number
                .notation(scientific ? .scientific : .automatic).precision(.significantDigits(1...digits))
            let percent = FloatingPointFormatStyle<Double>.Percent.percent
                .notation(scientific ? .scientific : .automatic).precision(.significantDigits(1...digits))
            func formatted(_ v: Double) -> String {
                switch unit {
                case .duration: v.formatted(number) + " s"
                case .distance: v.formatted(percent)
                }
            }
            let pair = (formatted(value), formatted(limit))
            if pair.0 != pair.1 { return pair }
        }
        let delta = value > limit ? " + " : " − "
        return (labels.1 + delta + compact(abs(value - limit)), labels.1)
    }

    static func axisDistances(_ value: Double, width: Double, height: Double) -> String {
        "↔ ≈ " + number(value * width, decimals: 1) + " mm · ↕ ≈ " + number(value * height, decimals: 1) + " mm"
    }
}

/// ui (localized) text for the rejection reasons and warnings the core returns.

extension RejectionReason {
    var text: String {
        switch self {
        case .extraFingerLanded: return String(localized: "fazladan parmak indi")
        case .cornerContactChanged: return String(localized: "kenar teması artık avuç içi olarak ayırt edilemiyor")
        case .anchorLifted: return String(localized: "sabit parmak kalktı")
        case .anchorMoved(let value, let limit):
            let (a, b) = GestureMeasurement.comparison(value, limit, as: .distance)
            return String(localized: "sabit parmak kaydı \(a) > \(b)")
        case .tapperMoved(let value, let limit):
            let (a, b) = GestureMeasurement.comparison(value, limit, as: .distance)
            return String(localized: "dokunan parmak kaydı \(a) > \(b)")
        case .tooLong(let value, let limit):
            let (a, b) = GestureMeasurement.comparison(value, limit, as: .duration)
            return String(localized: "süre \(a) > \(b)")
        case .tapBetweenAnchors: return String(localized: "dokunuş sabit parmakların arasında")
        case .ambiguousPalm: return String(localized: "avuç içi teması ayırt edilemedi")
        case .moved(let value, let limit):
            let (a, b) = GestureMeasurement.comparison(value, limit, as: .distance)
            return String(localized: "kayma \(a) > \(b)")
        }
    }
}

extension GestureConfig.Warning {
    var text: String {
        switch self {
        case .unknownGesture(let name):
            String(localized: "Bilinmeyen jest: \(name)")
        case .invalidShortcut(let gesture, let error):
            "\(gesture): \(error.text)"
        case .threeAnchorTipTapsPaused:
            String(localized: "Üç parmakla basılı tutma etkinken üç sabit parmaklı TipTap atamaları duraklatılır.")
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
