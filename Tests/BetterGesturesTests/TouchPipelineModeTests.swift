import Dispatch
import GestureCore
import Testing
import os
@testable import BetterGestures

/// Observe the same gesture decisions as the Live pane without sending system input.
struct TouchPipelineModeTests {
    private func frame(_ time: Double, device: UInt64, fingers: Int) -> TouchFrame {
        let touches = (0..<fingers).map {
            TouchPoint(id: $0, phase: .touching, x: 0.2 + 0.1 * Double($0), y: 0.5)
        }
        return TouchFrame(timestamp: time, deviceID: device, touches: touches)
    }

    @Test(arguments: [false, true])
    func liveWaitsForTheShortcutSenderToReportItsResult(sent: Bool) throws {
        let shortcut = GestureAction.shortcut(try KeyShortcut(parsing: "cmd+t"))
        let pending = OSAllocatedUnfairLock<(@Sendable (Bool) -> Void)?>(initialState: nil)
        let reported = OSAllocatedUnfairLock(initialState: [Bool]())
        let pipeline = TouchPipeline { action, _, completion in
            #expect(action == shortcut)
            pending.withLock { $0 = completion }
        }
        pipeline.setEventHandler { event in reported.withLock { $0.append(event.sent) } }
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerTap: shortcut]))
        pipeline.handle(frame(10, device: 1, fingers: 3))
        pipeline.handle(frame(10.05, device: 1, fingers: 0))
        #expect(reported.withLock { $0 }.isEmpty)
        let finish = try #require(pending.withLock { $0 })
        finish(sent)
        #expect(reported.withLock { $0 } == [sent])
    }

    @Test func leavingPreviewDiscardsAnAlreadyLiftedTapBeforeTheTimerFires() {
        let pipeline = TouchPipeline()
        let decisions = OSAllocatedUnfairLock(initialState: [GestureCore.Gesture]())
        let liveTimerFired = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            guard event.recognized else { return }
            decisions.withLock { $0.append(event.gesture) }
            if event.gesture == .fourFingerTap { liveTimerFired.signal() }
        }
        // Only a possible *double* is bound. The live four-finger single tap on another
        // device serves as a witness that the pending-tap timer actually ran after the switch.
        var settings = TouchPipeline.Settings(enabled: true, previewing: true,
                                              bindings: [.fourFingerDoubleTap: .commandClick])
        pipeline.apply(settings)
        pipeline.handle(frame(10, device: 1, fingers: 3))
        pipeline.handle(frame(10.05, device: 1, fingers: 0))
        settings.previewing = false
        pipeline.apply(settings)
        pipeline.handle(frame(20, device: 2, fingers: 4))
        pipeline.handle(frame(20.05, device: 2, fingers: 0))

        #expect(liveTimerFired.wait(timeout: .now() + 3) == .success)
        #expect(decisions.withLock { $0 } == [.fourFingerTap])
    }

    @Test func shorteningTheDoubleTapWindowReschedulesALiftedTapWithoutAnotherFrame() {
        let pipeline = TouchPipeline()
        let released = DispatchSemaphore(value: 0)
        pipeline.setEventHandler { event in
            if event.recognized && event.gesture == .threeFingerTap { released.signal() }
        }
        var settings = TouchPipeline.Settings(enabled: true, bindings: [.threeFingerDoubleTap: .commandClick])
        settings.tuning.doubleTapWindow = 30
        pipeline.apply(settings)
        pipeline.handle(frame(10, device: 1, fingers: 3))
        pipeline.handle(frame(10.05, device: 1, fingers: 0))
        #expect(released.wait(timeout: .now()) == .timedOut)

        settings.tuning.doubleTapWindow = 0.03
        pipeline.apply(settings)
        #expect(released.wait(timeout: .now() + 2) == .success)
    }

    @Test func fingersHeldAcrossPreviewExitMustLiftBeforeTheyCanTriggerAgain() {
        let pipeline = TouchPipeline()
        let decisions = OSAllocatedUnfairLock(initialState: [GestureCore.Gesture]())
        pipeline.setEventHandler { event in
            if event.recognized { decisions.withLock { $0.append(event.gesture) } }
        }
        pipeline.apply(.init(enabled: true, previewing: true))
        pipeline.handle(frame(10, device: 1, fingers: 3))
        pipeline.apply(.init(enabled: true))
        pipeline.handle(frame(10.02, device: 1, fingers: 3))
        pipeline.handle(frame(20, device: 2, fingers: 3))
        pipeline.handle(frame(20.04, device: 2, fingers: 0))
        pipeline.handle(frame(10.05, device: 1, fingers: 0))
        #expect(decisions.withLock { $0 } == [.threeFingerTap])

        pipeline.handle(frame(11, device: 1, fingers: 3))
        pipeline.handle(frame(11.05, device: 1, fingers: 0))
        #expect(decisions.withLock { $0 } == [.threeFingerTap, .threeFingerTap])
    }
}
