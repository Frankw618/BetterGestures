import Foundation
import GestureCore

enum GestureOutcome: Sendable, Equatable {
    case pending, sent, preview, disabled, unmapped
    case rejected(RejectionReason)
    case timedOut, cancelled, permissionDenied, targetChanged, targetUnavailable
    case focusFailed, eventCreationFailed, excludedApplication
}

extension TouchPipeline.Event {
    var requestsHapticFeedback: Bool {
        guard let action else { return false }
        if case .tipTap(.twoAnchors, _) = gesture.kind {
            return outcome == .pending || outcome == .preview
        }
        guard outcome == .sent else { return false }
        switch action {
        case .focusedShortcut, .commandClick: return true
        case .shortcut: return false
        }
    }
}

/// Durations are in seconds. A missing stage was not reached.
struct GestureTiming: Sendable, Equatable {
    var recognition: TimeInterval
    var capture: TimeInterval?
    var queue: TimeInterval?
    var dispatch: TimeInterval?
}
