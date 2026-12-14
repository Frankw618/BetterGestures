import Foundation
import GestureCore

extension RouteStage {
    var label: String {
        switch self {
        case .capture: "Capture target"
        case .queue: "Queue"
        case .resolve: "Locate target window"
        case .coordinator: "Wait for window coordinator"
        case .origin: "Identify original window"
        case .focus: "Check focus"
        case .activation: "Activate window"
        case .focusWait: "Wait for focus"
        case .snapshot: "Check before closing"
        case .verify: "Verify recipient"
        case .send: "Send input"
        case .restore: "Focus return"
        }
    }
}

extension GestureOutcome {
    var label: String {
        switch self {
        case .pending: "Queued"
        case .sent: "Sent"
        case .remotePosted: "Sent to Karabiner for Universal Control"
        case .remoteUnavailable: "Virtual keyboard unavailable · Check General and Karabiner"
        case .remoteUnsupported: "This action has no virtual keyboard equivalent"
        case .remoteHandoffFailed: "Keyboard focus did not transfer · Shortcut skipped"
        case .deviceUnknown: "Universal Control state unavailable"
        case .close(let result): ["Sent", result.label].joined(separator: " · ")
        case .closeNotSent(let failure, let result):
            ["Not sent", failure.label, result.label].joined(separator: " · ")
        case .preview: "Settings preview"
        case .disabled: "Gestures disabled"
        case .timedOut: "Timed out"
        case .cancelled: "Cancelled"
        case .permissionDenied: "No Accessibility permission"
        case .targetChanged: "Window or input changed"
        case .targetUnavailable: "Target could not be verified"
        case .focusFailed: "Window could not be focused"
        case .eventCreationFailed: "Could not create input event"
        case .excludedApplication: "Excluded application"
        case .rejected(let reason): reason.text
        }
    }
}

private extension CloseFocusResult {
    var label: String {
        switch self {
        case .restored: "Original window restored"
        case .targetStillVisible: "Target window is still open and keeps focus"
        case .alreadyFocused: "Target already had focus"
        case .originUnavailable: "Original window could not be identified"
        case .prompt: "Dialog kept focus"
        case .userChanged: "Your focus change was preserved"
        case .originalUnavailable: "Original window no longer available"
        case .unconfirmed: "Original window focus unconfirmed"
        case .restoreFailed: "Return to original window unconfirmed"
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

/// Display text for recognition failures and configuration warnings.
extension RejectionReason {
    var text: String {
        switch self {
        case .extraFingerLanded: return "extra finger touched down"
        case .cornerContactChanged: return "edge contact could no longer be identified as a resting palm"
        case .anchorLifted: return "resting finger lifted"
        case .anchorMoved(let value, let limit):
            let (a, b) = GestureMeasurement.comparison(value, limit, as: .distance)
            return "resting finger moved \(a) > \(b)"
        case .tapperMoved(let value, let limit):
            let (a, b) = GestureMeasurement.comparison(value, limit, as: .distance)
            return "tapping finger moved \(a) > \(b)"
        case .tooLong(let value, let limit):
            let (a, b) = GestureMeasurement.comparison(value, limit, as: .duration)
            return "duration \(a) > \(b)"
        case .tapBetweenAnchors: return "tap landed between resting fingers"
        case .ambiguousPalm: return "could not distinguish the palm contact"
        case .moved(let value, let limit):
            let (a, b) = GestureMeasurement.comparison(value, limit, as: .distance)
            return "movement \(a) > \(b)"
        }
    }
}

extension GestureConfig.Warning {
    var text: String {
        switch self {
        case .unknownGesture(let name):
            "Unknown gesture: \(name)"
        case .invalidShortcut(let gesture, let error):
            "\(gesture): \(error.text)"
        case .threeAnchorTipTapsPaused:
            "TipTaps with 3 resting fingers are paused while 3-finger Hold is assigned."
        }
    }
}

extension KeyShortcut.ParseError {
    var text: String {
        switch self {
        case .empty: "empty shortcut"
        case .missingKey(let s): "no key: “\(s)”"
        case .unknownToken(let token): "unknown key or modifier: “\(token)”"
        case .multipleKeys(let s): "more than one key: “\(s)”"
        }
    }
}
