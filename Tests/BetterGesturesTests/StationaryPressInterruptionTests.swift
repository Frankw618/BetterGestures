import CoreGraphics
import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

struct StationaryPressInterruptionTests {
    @Test(arguments: [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput])
    func aLostButtonStreamCannotFinishOrRestartAHeldTipTapUntilANewPress(_ interruption: CGEventType) throws {
        let clock = OSAllocatedUnfairLock(initialState: 10.0)
        let held = OSAllocatedUnfairLock(initialState: false)
        let actions = OSAllocatedUnfairLock(initialState: [String]())
        let phases = OSAllocatedUnfairLock(initialState: [String]())
        let sampleClock: @Sendable () -> TimeInterval = { clock.withLock { $0 } }
        let button: @Sendable (CGMouseButton) -> Bool = { b in b == .left && held.withLock { $0 } }
        let pipeline = TouchPipeline(captureAction: { action, _, _ in
            actions.withLock { $0.append(action.text) }
            return { .sent }
        }, hardwareButtonDown: button, uptime: sampleClock)
        var settings = TouchPipeline.Settings(enabled: true, bindings: [.threeAnchorTipTapLeft: try .init(parsing: "f6")],
                                              nativeThreeFingerDragEnabled: true)
        settings.tuning.tipTapAnchorMinHold = 0.1
        pipeline.apply(settings)
        pipeline.setDragSurfaces([1: CGSize(width: 156, height: 96)])
        let filter = InputFilter(handlePress: { p, phase in
            phases.withLock { $0.append("\(p.id)-\(phase)") }
            return pipeline.handlePress(p, phase)
        }, observeButtons: pipeline.observeButtons, uptime: sampleClock, hardwareButtonDown: button)
        filter.setClickDevices([100: 1])
        filter.setCaptureClicks(true)
        var frame = 0
        func sample(tap: Bool = false) {
            frame += 1
            let t = 10 + Double(frame) * 0.008
            clock.withLock { $0 = t }
            var points = [0.4, 0.5, 0.6].enumerated().map { TouchPoint(id: $0, phase: .touching, x: $1, y: 0.55) }
            if tap { points.append(.init(id: 9, phase: .touching, x: 0.24, y: 0.55)) }
            pipeline.handle(.init(timestamp: 1000 + t, frameID: frame, deviceID: 1, builtIn: true, touches: points))
        }
        func event(_ type: CGEventType, number: Int64) throws -> Bool {
            let e = try #require(CGEvent(source: nil))
            e.type = .leftMouseDown
            e.timestamp = UInt64(sampleClock() * 1_000_000_000)
            e.setIntegerValueField(try #require(CGEventField(rawValue: 87)), value: 100)
            e.setIntegerValueField(.mouseEventNumber, value: number)
            return filter.shouldDrop(type, e)
        }
        func tap() { sample(tap: true); sample() }

        for _ in 0..<24 { sample() }
        held.withLock { $0 = true }
        #expect(try !event(.leftMouseDown, number: 1))
        tap()
        #expect(actions.withLock { $0 } == ["f6"])

        sample(tap: true)
        #expect(try !event(interruption, number: 1))
        sample() // Original candidate lifts while the old press still appears held.
        for _ in 0..<30 { sample() }
        tap()    // A new tapper is also ineligible during that interrupted press.
        #expect(actions.withLock { $0 } == ["f6"])
        #expect(phases.withLock { $0 } == ["1-down"])

        held.withLock { $0 = false }
        #expect(try !event(.leftMouseUp, number: 1))
        for _ in 0..<24 { sample() }
        held.withLock { $0 = true } // A second press began entirely inside another gap.
        #expect(try !event(interruption, number: 8))
        sample()
        held.withLock { $0 = false }
        #expect(try !event(.leftMouseUp, number: 8)) // No local token and no intervening touch frame.
        held.withLock { $0 = true }
        #expect(try !event(.leftMouseDown, number: 2))
        tap()
        held.withLock { $0 = false }
        #expect(try !event(.leftMouseUp, number: 2))
        #expect(actions.withLock { $0 } == ["f6", "f6"])
        #expect(phases.withLock { $0 } == ["1-down", "1-up", "2-down", "2-up"])
    }

    @Test(arguments: [true, false], [CGMouseButton.left, .right])
    func aDownMissedInTheGapCannotBecomeAnOrdinaryTipTap(startBeforeRecovery: Bool, missing: CGMouseButton) throws {
        let held = OSAllocatedUnfairLock(initialState: false)
        let actions = OSAllocatedUnfairLock(initialState: [String]())
        let button: @Sendable (CGMouseButton) -> Bool = { b in b == missing && held.withLock { $0 } }
        let pipeline = TouchPipeline(captureAction: { action, _, _ in
            actions.withLock { $0.append(action.text) }; return { .sent }
        }, hardwareButtonDown: button)
        pipeline.apply(.init(enabled: true, bindings: [.threeAnchorTipTapLeft: try .init(parsing: "f6")],
                             nativeThreeFingerDragEnabled: true))
        let filter = InputFilter(handlePress: pipeline.handlePress, observeButtons: pipeline.observeButtons,
                                 hardwareButtonDown: button)
        var n = 0
        func frame(_ tap: Bool = false) {
            n += 1
            var points = [0.4,0.5,0.6].enumerated().map { TouchPoint(id: $0, phase: .touching, x: $1, y: 0.55) }
            if tap { points.append(.init(id: 9, phase: .touching, x: 0.24, y: 0.55)) }
            pipeline.handle(.init(timestamp: 10 + Double(n)*0.008, frameID: n, deviceID: 1, builtIn: true, touches: points))
        }
        for _ in 0..<30 { frame() }
        let status = try #require(CGEvent(source: nil))
        held.withLock { $0 = startBeforeRecovery }
        #expect(!filter.shouldDrop(.tapDisabledByTimeout, status))
        held.withLock { $0 = true } // No mouseDown callback: there is no local press token.
        frame(true); frame()
        #expect(actions.withLock { $0 }.isEmpty)

        held.withLock { $0 = false }
        frame()
        frame(true); frame()
        #expect(actions.withLock { $0 } == ["f6"])
    }

    @Test func aMissedDownAndUpBetweenTouchFramesCancelsTheOldTapper() throws {
        let held = OSAllocatedUnfairLock(initialState: false)
        let seen = OSAllocatedUnfairLock(initialState: [String]())
        let pipeline = TouchPipeline(captureAction: { action, _, _ in
            seen.withLock { $0.append(action.text) }; return { .sent }
        }, hardwareButtonDown: { b in b == .left && held.withLock { $0 } })
        pipeline.apply(.init(enabled: true, bindings: [.threeAnchorTipTapLeft: try .init(parsing: "f6")]))
        let anchors = [0.4,0.5,0.6].enumerated().map { TouchPoint(id: $0, phase: .touching, x: $1, y: 0.55) }
        let tap = TouchPoint(id: 9, phase: .touching, x: 0.24, y: 0.55)
        func feed(_ time: Double, _ touches: [TouchPoint]) {
            pipeline.handle(.init(timestamp: time, deviceID: 1, builtIn: true, touches: touches))
        }
        feed(10, anchors)
        feed(10.2, anchors + [tap])
        held.withLock { $0 = true }
        pipeline.observeButtons(.interrupted) // Same entry used when install finds an existing port disabled.
        held.withLock { $0 = false }
        pipeline.observeButtons(.resumed)
        feed(10.25, anchors)
        #expect(seen.withLock { $0 }.isEmpty)
        feed(10.3, anchors + [tap])
        feed(10.35, anchors)
        #expect(seen.withLock { $0 } == ["f6"])
    }

    @Test func releasingOnlyOneOfTwoMissedButtonsDoesNotRestoreOrdinaryGestures() throws {
        let down = OSAllocatedUnfairLock(initialState: Set<CGMouseButton>())
        let seen = OSAllocatedUnfairLock(initialState: [String]())
        let pipeline = TouchPipeline(captureAction: { action, _, _ in
            seen.withLock { $0.append(action.text) }; return { .sent }
        }, hardwareButtonDown: { b in down.withLock { $0.contains(b) } })
        pipeline.apply(.init(enabled: true, bindings: [.threeAnchorTipTapLeft: try .init(parsing: "f6")]))
        let anchors = [0.4,0.5,0.6].enumerated().map { TouchPoint(id: $0, phase: .touching, x: $1, y: 0.55) }
        let tap = [TouchPoint(id: 9, phase: .touching, x: 0.24, y: 0.55)]
        func sample(_ t: Double, _ fourth: Bool) {
            pipeline.handle(.init(timestamp: t, deviceID: 1, builtIn: true, touches: anchors + (fourth ? tap : [])))
        }
        sample(1, false)
        down.withLock { $0 = [.left, .right] }
        pipeline.observeButtons(.interrupted)
        pipeline.observeButtons(.resumed)
        down.withLock { _ = $0.remove(.left) }
        pipeline.observeButtons(.nativeUp(button: .left, sender: 0, number: 0, uptime: nil))
        sample(1.3, true); sample(1.35, false)
        #expect(seen.withLock { $0 }.isEmpty)
        down.withLock { $0.removeAll() }
        sample(1.4, true); sample(1.45, false)
        #expect(seen.withLock { $0 } == ["f6"])
    }
}
