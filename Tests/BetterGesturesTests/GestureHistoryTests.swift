import Foundation
import GestureCore
import Testing
@testable import BetterGestures

struct GestureHistoryTests {
    private func event(_ id: UInt64, _ outcome: GestureOutcome) -> TouchPipeline.Event {
        .init(id: id, date: Date(timeIntervalSince1970: Double(id)),
              gesture: .threeFingerTap, action: .commandClick, outcome: outcome,
              timing: .init(recognition: 0.001))
    }

    @Test func completionUpdatesThePendingRowAtItsOriginalPosition() {
        var history = GestureHistory()
        history.record(event(1, .pending))
        history.record(event(2, .preview))
        var delivered = event(1, .sent)
        delivered.timing.dispatch = 0.085
        history.record(delivered)
        history.record(event(1, .pending))
        #expect(history.entries.map(\.id) == [2, 1])
        #expect(history.entries.last == delivered)
        #expect(history.lastRecognized?.id == 2)
    }

    @Test func delayedResultsCannotRepopulateClearedOrEvictedRows() {
        var history = GestureHistory()
        history.record(event(1, .pending))
        history.clear(through: 3)
        history.record(event(2, .sent))
        history.record(event(3, .pending))
        #expect(history.entries.isEmpty)
        for id: UInt64 in 4...85 { history.record(event(id, .preview)) }
        history.record(event(4, .sent))
        #expect(history.entries.count == 80)
        #expect(history.entries.last?.id == 6)
    }

    @Test func closeHistoryDistinguishesPostingFromFocusRestoration() {
        let results: [CloseFocusResult] = [.restored, .alreadyFocused, .originUnavailable, .prompt,
            .userChanged, .originalUnavailable, .unconfirmed, .restoreFailed]
        for result in results {
            let outcome = GestureOutcome.close(result)
            #expect(event(1, outcome).sent)
            #expect(outcome.receiptName == "close." + result.rawValue)
            let failed = GestureOutcome.closeNotSent(.focusFailed, result)
            #expect(!event(1, failed).sent)
            #expect(failed.receiptName == "notSent.focusFailed." + result.rawValue)
            #expect(failed.label.contains(GestureOutcome.focusFailed.label) && failed.label != outcome.label)
        }
        #expect(Set(results.map { GestureOutcome.close($0).label }).count == results.count)
        #expect(!event(1, .targetChanged).sent)
    }

    @Test func installationRetriesBackOffAndRecover() {
        var retry = RetryDelay()
        #expect(!retry.isDue(at: 10))
        retry.failed(at: 10)
        #expect(!retry.isDue(at: 11))
        #expect(retry.isDue(at: 12))
        retry.failed(at: 12)
        #expect(!retry.isDue(at: 14))
        #expect(retry.isDue(at: 16))
        retry.reset()
        #expect(!retry.isDue(at: 100))
        #expect(retry.canAttempt)
    }
}
