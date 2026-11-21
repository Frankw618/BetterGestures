import GestureCore
import Testing
import os
@testable import BetterGestures

struct PreviewDragHandoffTests {
    private struct Desktop {
        let clock = OSAllocatedUnfairLock(initialState: 0.0)
        let requests = OSAllocatedUnfairLock(initialState: [TrackpadPress]())
        let pipeline: TouchPipeline
        var settings: TouchPipeline.Settings
        var frame = 0

        init() {
            settings = .init(enabled: true, previewing: true, bindings: [.twoAnchorTipTapRight: .commandClick],
                             frontmostPID: 1001, optimizeThreeFingerDrag: true)
            pipeline = TouchPipeline(captureAction: { _, _, _ in { .sent } }, hardwareButtonDown: { _ in true },
                                     uptime: { [clock] in clock.withLock { $0 } })
            pipeline.apply(settings)
            pipeline.setDragReleaseHandler { [requests] p in requests.withLock { $0.append(p) } }
        }

        mutating func activateTarget() {
            settings.previewing = false
            settings.frontmostPID = 1002
            pipeline.apply(settings)
        }

        mutating func touch(_ ids: [Int], at time: Double) {
            clock.withLock { $0 = time }
            frame += 1
            let points = ids.map { TouchPoint(id: $0, phase: .touching, x: Double($0) * 0.14, y: 0.65) }
            pipeline.handle(.init(timestamp: time, frameID: frame, deviceID: 7, builtIn: true, touches: points))
        }
    }

    @Test(arguments: [false, true])
    func draggingOutOfSettingsReleasesOnTheFirstLiftAndRestoresTheTwoRemainingAnchors(downBeforeActivation: Bool) {
        var desktop = Desktop()
        desktop.touch([1, 2, 3], at: 0.80)
        desktop.touch([1, 2, 3], at: 1.000)
        desktop.touch([1, 2, 3], at: 1.008)
        desktop.touch([1, 2, 3], at: 1.016)
        let press = TrackpadPress(device: 7, button: .left, id: 10, generation: 0, downUptime: 1.016)
        if !downBeforeActivation { desktop.activateTarget() }
        #expect(!desktop.pipeline.handlePress(press, .down))
        #expect(!desktop.pipeline.handlePress(press, .drag))
        if downBeforeActivation { desktop.activateTarget() }

        desktop.touch([1, 2, 3], at: 1.024)
        desktop.touch([2, 3], at: 1.032)
        #expect(desktop.requests.withLock { $0 } == [press])
        #expect(desktop.pipeline.latestEventID() == 0)
        #expect(desktop.pipeline.commitDragRelease(press) { true })
        #expect(desktop.pipeline.liveSnapshot().heldButtons[7] == [.left])
        desktop.pipeline.confirmDragRelease(press)
        #expect(desktop.pipeline.liveSnapshot().heldButtons.isEmpty)

        // These same two fingertips never lifted. Only a fresh tap after confirmed release counts.
        desktop.touch([2, 3], at: 1.040)
        desktop.touch([2, 3, 4], at: 1.055)
        desktop.touch([2, 3], at: 1.096)
        #expect(desktop.pipeline.latestEventID() == 1)
        desktop.touch([], at: 1.30)
        #expect(desktop.pipeline.latestEventID() == 1)
    }

    @Test func anOrdinaryContactSequenceCannotCarryAPreviewTipTapIntoAnotherApplication() {
        var desktop = Desktop()
        desktop.touch([1, 2], at: 1.00)
        desktop.touch([1, 2], at: 1.18)
        desktop.touch([1, 2, 3], at: 1.20)
        desktop.activateTarget()
        desktop.touch([1, 2], at: 1.24)
        desktop.touch([1, 2, 4], at: 1.47)
        desktop.touch([1, 2], at: 1.50)
        #expect(desktop.requests.withLock { $0.isEmpty })
        #expect(desktop.pipeline.latestEventID() == 0)
        desktop.touch([], at: 1.52)

        desktop.touch([1, 2], at: 2)
        desktop.touch([1, 2, 4], at: 2.20)
        desktop.touch([1, 2], at: 2.23)
        #expect(desktop.pipeline.latestEventID() == 1)
    }
}
