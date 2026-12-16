import Foundation
import GestureCore

struct GestureEvent: Sendable, Identifiable, Equatable {
    let id: UInt64
    let date: Date
    let gesture: Gesture
    let action: GestureAction?
    var outcome: GestureOutcome
    var timing: GestureTiming
    // Snapshot the feedback policy at recognition, independently of the
    // effective route. A later settings change cannot alter this pulse.
    var focusPausedByHover = false

    var recognized: Bool { if case .rejected = outcome { false } else { true } }
    var sent: Bool { outcome.sentShortcut }

    var requestsHapticFeedback: Bool {
        guard let action else { return false }
        switch gesture.kind {
        case .tipTap(.twoAnchors, _), .tipTap(.threeAnchors, _):
            return outcome == .pending || outcome == .preview
        default: break
        }
        guard sent else { return false }
        switch action {
        case .focusedShortcut, .commandClick: return true
        case .shortcut: return focusPausedByHover
        }
    }
}

struct GestureHistory {
    typealias Recognition = (id: UInt64, gesture: Gesture)

    private(set) var entries: [GestureEvent] = []
    private(set) var lastRecognized: Recognition?
    private var clearedThrough: UInt64 = 0

    mutating func record(_ event: GestureEvent) {
        guard event.id > clearedThrough else { return }
        if event.recognized, event.id > (lastRecognized?.id ?? 0) {
            lastRecognized = (event.id, event.gesture)
        }
        // Entries descend by recognition ID. The first ID at or below this
        // event is either its pending row or its insertion point.
        let index = entries.firstIndex { $0.id <= event.id } ?? entries.endIndex
        guard index < 80 else { return }
        if index < entries.endIndex, entries[index].id == event.id {
            if entries[index].outcome == .pending { entries[index] = event }
        } else {
            entries.insert(event, at: index)
            if entries.count > 80 { entries.removeLast() }
        }
    }

    mutating func clear(through id: UInt64) {
        clearedThrough = max(clearedThrough, id)
        entries.removeAll(keepingCapacity: true)
    }
}
