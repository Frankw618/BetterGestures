import Foundation
import GestureCore

enum GestureOutcome: Sendable, Equatable {
    case pending, sent, preview, disabled, unmapped
    case rejected(RejectionReason)
    case timedOut, cancelled, permissionDenied, targetChanged, targetUnavailable
    case focusFailed, eventCreationFailed, excludedApplication
}

/// Durations are in seconds. A missing stage was not reached.
struct GestureTiming: Sendable, Equatable {
    var recognition: TimeInterval
    var capture: TimeInterval?
    var queue: TimeInterval?
    var dispatch: TimeInterval?
}
