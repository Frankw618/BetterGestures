import CoreGraphics
import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

/// The sender and both trackpads are simulated. No event tap is installed.
struct NativeReleasePreparationTests {
    enum Change: CaseIterable {
        case none, allocationFailed, missingPointer, fingersReturned, newPress, rescan, disabled, permission,
             deviceMap, policyRevision, expired, expiredWhileReadingPointer, secondLeftCheck, finalLeftCheck, rightButton,
             remoteBeforeNotification, remoteDuringAllocation, remoteThenLocal, keyboardOnly
    }

    private struct State: Sendable {
        var time = 10.0
        var left = false
        var right = false
        var leftReads = 0
        var denyLeftRead: Int?
        var checkReads = false
        var permitted = true
        var pointerIsLocal = true
        var canAllocate = true
        var pointerReadDelay = 0.0
        var pointer: InputFilter.PointerState? = (.zero, [])
        var prepare: (@Sendable () -> Void)?
        var request: TrackpadPress?
        var earliestTimestamp: UInt64 = 0
        var posts: [(CGPoint, CGEventFlags, UInt64)] = []
    }

    private struct Fixture: Sendable {
        let state = OSAllocatedUnfairLock(initialState: State())
        let pipeline: TouchPipeline
        let filter: InputFilter

        init() {
            let state = self.state
            let pipeline = TouchPipeline(captureAction: { _, _, _ in preconditionFailure("Unexpected gesture") },
                                         hardwareButtonDown: { button in button == .left && state.withLock { $0.left } },
                                         uptime: { state.withLock { $0.time } })
            self.pipeline = pipeline
            filter = InputFilter(handlePress: pipeline.handlePress, commitDragRelease: pipeline.commitDragRelease,
                dragPointerIsLocal: { state.withLock { $0.pointerIsLocal } },
                makeDragReleaseEvent: {
                    let event = CGEvent(source: nil)
                    event?.type = .leftMouseUp
                    event?.timestamp = 1
                    state.withLock { $0.prepare }?()
                    return state.withLock { $0.canAllocate } ? event : nil
                }, releasePointerState: {
                    state.withLock { $0.time += $0.pointerReadDelay; return $0.pointer }
                },
                postRelease: { up in
                    let sample = (up.location, up.flags, up.timestamp)
                    state.withLock { $0.posts.append(sample) }
                },
                postAllowed: { state.withLock { $0.permitted } }, uptime: { state.withLock { $0.time } },
                hardwareButtonDown: { button in
                    state.withLock {
                        guard button == .left else { return $0.right }
                        if $0.checkReads {
                            $0.leftReads += 1
                            if $0.leftReads == $0.denyLeftRead { return false }
                        }
                        return $0.left
                    }
                })
            pipeline.apply(.init(enabled: true, previewing: true, optimizeThreeFingerDrag: true))
            pipeline.setDragReleaseHandler { press in state.withLock { $0.request = press } }
            filter.setClickDevices([100: 1])
            filter.setCaptureClicks(true)
            pipeline.setDragPolicyHandler { [weak filter] enabled in filter?.setStrictDragEnabled(enabled) }
        }

        func frame(_ ids: [Int], number: Int, time: Double) {
            state.withLock { $0.time = time }
            let points = ids.map { TouchPoint(id: $0, phase: .touching, x: Double($0) * 0.16, y: 0.5) }
            pipeline.handle(.init(timestamp: time, frameID: number, deviceID: 1, builtIn: true, touches: points))
        }

        func start() throws -> TrackpadPress {
            frame([1, 2, 3], number: 1, time: 10.000)
            frame([1, 2, 3], number: 2, time: 10.008)
            for (type, time) in [(CGEventType.leftMouseDown, 10.009), (.leftMouseDragged, 10.012)] {
                state.withLock { $0.left = true; $0.time = time }
                let event = try #require(CGEvent(source: nil))
                event.type = type
                event.timestamp = UInt64(time * 1e9)
                event.setIntegerValueField(try #require(CGEventField(rawValue: 87)), value: 100)
                event.setIntegerValueField(.mouseEventNumber, value: 7)
                event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
                event.setIntegerValueField(.eventSourceStateID, value: Int64(CGEventSourceStateID.hidSystemState.rawValue))
                _ = filter.shouldDrop(type, event)
            }
            frame([1, 2], number: 3, time: 10.016)
            state.withLock { $0.checkReads = true }
            return try #require(state.withLock { $0.request })
        }
    }

    @Test(.serialized, arguments: Change.allCases)
    func validatesTheCurrentStateAfterAllocating(change: Change) throws {
        let f = Fixture()
        let press = try f.start()
        f.state.withLock { state in
            state.prepare = {
                f.state.withLock {
                    $0.earliestTimestamp = DispatchTime.now().uptimeNanoseconds
                    $0.pointer = (CGPoint(x: 242, y: 93), .maskShift)
                }
                // A regression that places allocation under the lock must fail this test without deadlocking it.
                let changed = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    switch change {
                    case .none: break
                    case .allocationFailed: f.state.withLock { $0.canAllocate = false }
                    case .missingPointer: f.state.withLock { $0.pointer = nil }
                    case .fingersReturned: f.frame([1, 2, 4], number: 4, time: 10.024)
                    case .newPress: _ = f.pipeline.handlePress(.init(device: 1, button: .left, id: press.id + 1, generation: 0), .down)
                    case .rescan: f.pipeline.beginDeviceDrain(); f.pipeline.reset()
                    case .disabled: f.pipeline.apply(.init(enabled: false))
                    case .permission: f.state.withLock { $0.permitted = false }
                    case .deviceMap: f.filter.setClickDevices([100: 2], generation: 1)
                    case .policyRevision: f.filter.setStrictDragEnabled(false); f.filter.setStrictDragEnabled(true)
                    case .expired: f.state.withLock { $0.time += 0.161 }
                    case .expiredWhileReadingPointer: f.state.withLock { $0.pointerReadDelay = 0.161 }
                    case .secondLeftCheck: f.state.withLock { $0.denyLeftRead = 2 }
                    case .finalLeftCheck: f.state.withLock { $0.denyLeftRead = 3 }
                    case .rightButton: f.state.withLock { $0.right = true }
                    case .remoteBeforeNotification: f.state.withLock { $0.pointerIsLocal = false }
                    case .remoteDuringAllocation: f.pipeline.deviceFocusChanged(pointerIsRemote: true)
                    case .remoteThenLocal:
                        f.pipeline.deviceFocusChanged(pointerIsRemote: true)
                        f.pipeline.deviceFocusChanged(pointerIsRemote: false)
                    case .keyboardOnly: f.pipeline.deviceFocusChanged(pointerIsRemote: false)
                    }
                    changed.signal()
                }
                #expect(changed.wait(timeout: .now() + 2) == .success)
            }
        }
        f.filter.releaseDragOnEventThread(press, requestedAt: 10.016)
        let result = f.state.withLock { $0.prepare = nil; return $0 }
        if change == .none || change == .keyboardOnly {
            try #require(result.posts.count == 1)
            let sent = result.posts[0]
            #expect(sent.0 == CGPoint(x: 242, y: 93))
            #expect(sent.1 == .maskShift)
            #expect(sent.2 >= result.earliestTimestamp)
            #expect(result.leftReads == 3)
        } else {
            #expect(result.posts.isEmpty)
        }
        #expect(!f.pipeline.commitDragRelease(press) { Issue.record("The old claim survived"); return true })
    }

    @Test func aFrameOnAnotherTrackpadCanFinishWhileTheReleaseIsAllocated() throws {
        let f = Fixture()
        let press = try f.start()
        let entered = DispatchSemaphore(value: 0), frameFinished = DispatchSemaphore(value: 0)
        f.state.withLock { $0.prepare = {
            entered.signal()
            #expect(frameFinished.wait(timeout: .now() + 2) == .success)
        } }
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            f.filter.releaseDragOnEventThread(press, requestedAt: 10.016)
            done.signal()
        }
        try #require(entered.wait(timeout: .now() + 2) == .success)
        f.pipeline.handle(.init(timestamp: 10.016, deviceID: 2, touches: []))
        frameFinished.signal()
        try #require(done.wait(timeout: .now() + 2) == .success)
        #expect(f.state.withLock { $0.posts.count } == 1)
    }
}
