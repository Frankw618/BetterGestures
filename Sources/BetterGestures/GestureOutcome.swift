import Foundation
import GestureCore

/// The close shortcut was posted. The associated result describes focus after dispatch.
enum CloseFocusResult: String, Sendable, Equatable {
    case restored, alreadyFocused, targetStillVisible, originUnavailable, prompt, userChanged
    case originalUnavailable, unconfirmed, restoreFailed
}

enum GestureOutcome: Sendable, Equatable {
    case pending, sent, preview, disabled
    case close(CloseFocusResult)
    indirect case closeNotSent(GestureOutcome, CloseFocusResult)
    case rejected(RejectionReason)
    case timedOut, cancelled, permissionDenied, targetChanged, targetUnavailable
    case focusFailed, eventCreationFailed, excludedApplication
    case remotePosted, remoteUnavailable, remoteUnsupported, remoteHandoffFailed, deviceUnknown

    var sentShortcut: Bool {
        switch self {
        case .sent, .close, .remotePosted: true
        default: false
        }
    }

    var receiptName: String {
        switch self {
        case .close(let result): "close." + result.rawValue
        case .closeNotSent(let failure, let result): "notSent." + failure.receiptName + "." + result.rawValue
        default: String(describing: self)
        }
    }
}

/// Durations are in seconds. A missing stage was not reached.
struct GestureTiming: Sendable, Equatable {
    static func elapsed(_ start: DispatchTime, _ end: DispatchTime) -> TimeInterval {
        Double(end.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000
    }

    var recognition: TimeInterval
    var capture: TimeInterval?
    var queue: TimeInterval?
    var dispatch: TimeInterval?
    var focusReturn: TimeInterval?
    /// Recognition to return of the prepared action, independent of the later focus result.
    var delivery: TimeInterval?
    var route = RouteTiming()
}
