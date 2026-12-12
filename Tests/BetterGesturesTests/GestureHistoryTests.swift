import Foundation
import GestureCore
import Testing
@testable import BetterGestures

struct GestureHistoryTests {
    @Test func deliveryAndReturnAreReportedSeparatelyAndOnlyWhenMeasured() {
        var timing = GestureTiming(recognition: 0.002)
        #expect(timing.summary.contains("2 ms"))
        #expect(timing.detail == timing.summary)
        timing.capture = 0.005
        timing.queue = 0.001
        timing.dispatch = 0.015
        timing.delivery = 0.021
        timing.route = .init(longest: .focusWait, duration: 0.012, focusPolls: 2, lastMiss: .different)
        #expect(timing.summary.contains("21 ms") && !timing.summary.contains("15 ms"))
        #expect(timing.detail.contains("15 ms") && timing.detail.contains("12 ms") && timing.detail.contains("5 ms"))
        timing.recognition = 0.000004
        #expect(timing.summary.contains("4 µs") && !timing.summary.contains("0 ms"))
        timing.focusReturn = 0.079
        #expect(timing.summary.contains("79 ms"))
        #expect(!timing.detail.contains("100 ms"))
    }

    @Test func waitingForFocusExplainsTheLastCheckWithoutChangingTheCompactRow() {
        var timing = GestureTiming(recognition: 0.000012, delivery: 0.5)
        let summary = timing.summary
        #expect(!timing.detail.contains("Focus rechecks"))
        timing.route = .init(longest: .focusWait, duration: 0.45, focusPolls: 12,
                             lastMiss: .different, lastPresence: .visible)
        #expect(timing.detail.contains("Focus rechecks · 12"))
        #expect(timing.detail.contains("Another window had focus"))
        #expect(timing.detail.contains("Last window check · Visible"))
        timing.route.lastMiss = .unavailable(.axError(-25204))
        timing.route.lastPresence = .destroyed
        #expect(timing.detail.contains("Accessibility error (-25204)"))
        #expect(timing.detail.contains("Last window check · Window gone"))
        #expect(timing.summary == summary)
        #expect(GestureOutcome.targetChanged.label.contains("input"))
    }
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

    @Test func reorderedCompletionsKeepOnlyTheNewestEightyIdentities() {
        var history = GestureHistory()
        for id: UInt64 in 1...125 where id != 73 { history.record(event(id, .pending)) }
        // A missing row arrives in the middle after the list has filled.
        history.record(event(73, .sent))
        history.record(event(73, .pending))
        for id: UInt64 in (1...125).reversed() {
            history.record(event(id, .targetChanged))
        }
        #expect(history.entries.map(\.id) == Array((UInt64(46)...125).reversed()))
        #expect(history.entries.allSatisfy { $0.outcome == ($0.id == 73 ? .sent : .targetChanged) })
        #expect(history.lastRecognized?.id == 125)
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
        #expect(retry.canAttempt(at: 100))
    }
}
