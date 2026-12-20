import GestureCore
import Testing
@testable import BetterGestures

@MainActor
struct LiveFrameDeliveryTests {
    private func frame(_ i: Int, _ phase: TouchPoint.Phase?, x: Double = 0.4) -> TouchFrame {
        let points = phase.map { [TouchPoint(id: 1, phase: $0, x: x, y: 0.5)] } ?? []
        return TouchFrame(timestamp: Double(i) / 125, frameID: i, deviceID: 7, builtIn: true, touches: points)
    }

    @Test func aBurstCoalescesAndTheFinalHoverAndLiftStopRefreshing() async throws {
        let pipeline = TouchPipeline()
        var received: [LiveSnapshot] = []
        let (token, initial) = pipeline.observeLive { received.append($0) }
        defer { pipeline.stopObservingLive(token) }
        #expect(initial.frames.isEmpty)
        for i in 1...125 { pipeline.handle(frame(i, .touching, x: Double(i) / 200)) }
        try await Task.sleep(for: .milliseconds(65))
        #expect(received.count == 1)
        #expect(received.last?.frames[7]?.frameID == 125)
        pipeline.handle(frame(126, .hovering))
        try await Task.sleep(for: .milliseconds(65))
        #expect(received.last?.frames[7]?.touches.first?.phase == .hovering)
        pipeline.handle(frame(127, nil))
        try await Task.sleep(for: .milliseconds(65))
        let countAfterLift = received.count
        #expect(countAfterLift == 3)
        #expect(received.last?.frames[7]?.touches.isEmpty == true)
        for i in 128...145 { pipeline.handle(frame(i, nil)) }
        try await Task.sleep(for: .milliseconds(65))
        #expect(received.count == countAfterLift)
    }

    @Test func buttonUpWithoutATouchFrameAndDeviceRemovalReachOnlyTheCurrentSubscriber() async throws {
        let pipeline = TouchPipeline(hardwareButtonDown: { _ in true })
        pipeline.apply(.init(enabled: true))
        var oldDeliveries = 0
        let (old, _) = pipeline.observeLive { _ in oldDeliveries += 1 }
        pipeline.handle(frame(1, .touching))
        var received: [LiveSnapshot] = []
        let (current, initial) = pipeline.observeLive { received.append($0) }
        #expect(initial.frames[7]?.pressedTouches.count == 1)
        pipeline.stopObservingLive(old)
        let button = TrackpadPress(device: 7, button: .left, id: 1, generation: 0)
        _ = pipeline.handlePress(button, .down)
        try await Task.sleep(for: .milliseconds(65))
        #expect(received.last?.heldButtons[7] == [.left])
        _ = pipeline.handlePress(button, .up)
        try await Task.sleep(for: .milliseconds(65))
        #expect(received.last?.heldButtons.isEmpty == true)
        pipeline.beginDeviceDrain()
        pipeline.reset()
        try await Task.sleep(for: .milliseconds(65))
        #expect(received.last?.frames.isEmpty == true)
        #expect(oldDeliveries == 0)
        pipeline.stopObservingLive(current)
        let finalCount = received.count
        pipeline.handle(frame(2, .touching))
        try await Task.sleep(for: .milliseconds(65))
        #expect(received.count == finalCount)
    }

    @Test func aPressBeforeTheFirstTouchAndAChangeDuringDeliveryAreBothVisible() async throws {
        let pipeline = TouchPipeline(hardwareButtonDown: { _ in true })
        pipeline.apply(.init(enabled: true))
        let press = TrackpadPress(device: 7, button: .left, id: 1, generation: 0)
        var buttons: [Bool] = []
        let (token, _) = pipeline.observeLive { snapshot in
            let down = snapshot.heldButtons[7]?.contains(.left) == true
            buttons.append(down)
            if down { _ = pipeline.handlePress(press, .up) }
        }
        defer { pipeline.stopObservingLive(token) }
        _ = pipeline.handlePress(press, .down)
        // The second delivery is scheduled relative to the first callback.
        // A busy main queue can consume the old fixed wait before that callback.
        let deadline = ContinuousClock.now + .seconds(1)
        while buttons.count < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Keep observing for extra deliveries after the expected pair.
        try await Task.sleep(for: .milliseconds(65))
        #expect(buttons == [true, false])
    }
}
