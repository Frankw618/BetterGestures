import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

struct CallbackLifetimeTests {
    // Sample from the same call site before and after repeated deliveries.
    // Detect a growing call chain well before a worker exhausts its stack.
    @Test @MainActor func focusRefreshKeepsCallbackDepthBounded() throws {
        let depths = OSAllocatedUnfairLock(initialState: [Int]())
        let monitor = DeviceFocusMonitor(register: { _ in 1 }, unregister: { _ in }, read: { _ in
            depths.withLock { $0.append(Thread.callStackReturnAddresses.count) }
            return []
        }, now: 0)
        let pipeline = TouchPipeline(captureAction: { _, _, _ in { .cancelled } }, hardwareButtonDown: { _ in false })
        monitor.observe(pipeline: pipeline) { _ in }
        depths.withLock { $0.removeAll() }
        withExtendedLifetime(pipeline) {
            for _ in 0..<128 { monitor.refresh() }
        }
        let samples = depths.withLock { $0 }
        try #require(samples.count == 128)
        #expect(samples[127] <= samples[0] + 8)
    }

    @Test func gestureDeliveryKeepsCallbackDepthBounded() throws {
        let depths = OSAllocatedUnfairLock(initialState: [Int]())
        let done = DispatchSemaphore(value: 0)
        let dispatcher = GestureActionDispatcher(lifetime: .seconds(1), captureAction: { _, _, _ in
            { .cancelled }
        }, logger: DebugLogger())
        dispatcher.setEventHandler { event in
            depths.withLock { $0.append(Thread.callStackReturnAddresses.count) }
            if event.id == 128 { done.signal() }
        }
        for id in 1...128 {
            dispatcher.publish(.init(id: UInt64(id), date: Date(), gesture: .threeFingerTap, action: nil,
                                     outcome: .preview, timing: .init(recognition: 0)), debug: false)
        }
        try #require(done.wait(timeout: .now() + 3) == .success)
        let samples = depths.withLock { $0 }
        try #require(samples.count == 128)
        #expect(samples[127] <= samples[0] + 8)
    }
}
