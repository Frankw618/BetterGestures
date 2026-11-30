import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

struct DebugLoggerTests {
    enum Restart: CaseIterable { case rescan, toggle }

    private final class WeakSession {
        weak var value: DebugLogger.FrameSession?
        init(_ value: DebugLogger.FrameSession) { self.value = value }
    }

    @Test func aBlockedWriterRetainsOnlySessionsWithAnAcceptedFrame() throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let lastFrame = DispatchSemaphore(value: 0)
        let drained = DispatchSemaphore(value: 0)
        let logger = DebugLogger { line in
            if line == "pause" {
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            } else if line == "done" {
                drained.signal()
            } else if line.contains("#63 ") {
                lastFrame.signal()
            }
        }
        logger.enqueue("pause")
        defer { release.signal() }
        try #require(entered.wait(timeout: .now() + 2) == .success)
        let finger = TouchPoint(id: 1, phase: .touching, x: 0.3, y: 0.5)
        var sessions: [WeakSession] = []
        for i in 1...100 {
            let session = DebugLogger.FrameSession()
            sessions.append(WeakSession(session))
            logger.enqueue(TouchFrame(timestamp: Double(i), frameID: i, touches: [finger]), in: session)
        }
        // The blocked line already occupies the first of 64 slots.
        #expect(sessions.count { $0.value != nil } == 63)
        release.signal()
        try #require(lastFrame.wait(timeout: .now() + 2) == .success)
        logger.enqueue("done")
        try #require(drained.wait(timeout: .now() + 2) == .success)
        #expect(sessions.allSatisfy { $0.value == nil })
    }

    @Test(arguments: Restart.allCases)
    func queuedFramesKeepTheirSessionWhenLoggingRestarts(_ restart: Restart) throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let output = OSAllocatedUnfairLock(initialState: [String]())
        let logger = DebugLogger { line in
            switch line {
            case "pause":
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            case "done": done.signal()
            default: output.withLock { $0.append(line) }
            }
        }
        let pipeline = TouchPipeline(logger: logger)
        var settings = TouchPipeline.Settings(debug: true)
        pipeline.apply(settings)
        logger.enqueue("pause")
        defer { release.signal() }
        try #require(entered.wait(timeout: .now() + 2) == .success)
        let finger = TouchPoint(id: 1, phase: .touching, x: 0.3, y: 0.5)
        func frame(_ time: Int, pressed: Bool) -> TouchFrame {
            TouchFrame(timestamp: Double(time), frameID: time, deviceID: 1, touches: pressed ? [finger] : [])
        }
        pipeline.handle(frame(10, pressed: true))
        switch restart {
        case .rescan: pipeline.beginDeviceDrain(); pipeline.reset()
        case .toggle:
            settings.debug = false
            pipeline.apply(settings)
            settings.debug = true
            pipeline.apply(settings)
        }
        // Same physical ID, but its old start time and frame counter belong to the old session.
        pipeline.handle(frame(75, pressed: false))
        pipeline.handle(frame(80, pressed: true))
        pipeline.handle(frame(81, pressed: false))
        logger.enqueue("done")
        release.signal()
        try #require(done.wait(timeout: .now() + 2) == .success)
        let lines = output.withLock { $0 }
        #expect(lines.count == 3)
        #expect(lines.first?.contains("#10") == true)
        #expect(lines.last?.contains("duration=1000ms frames=1") == true)
    }
}
