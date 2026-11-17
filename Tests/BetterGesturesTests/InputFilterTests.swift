import CoreGraphics
import Dispatch
import GestureCore
import Testing
import os
@testable import BetterGestures

struct InputFilterTests {
    @Test func repeatedSettingsSyncDoesNotRetryOrExtendAnExistingBackoff() {
        var retry = RetryDelay()
        var calls = 0
        func fail() -> Bool { calls += 1; return false }
        #expect(retry.attemptIfDue(at: 10, fail) == false)
        for time in [10.01, 10.25, 11, 11.99] { #expect(retry.attemptIfDue(at: time, fail) == nil) }
        #expect(retry.attemptIfDue(at: 12, fail) == false)
        #expect(retry.attemptIfDue(at: 15.99, fail) == nil)
        #expect(calls == 2)
        #expect(retry.attemptIfDue(at: 16) { true } == true)
        retry.reset()
        #expect(retry.attemptIfDue(at: 16.1, fail) == false)
    }

    @Test func inactiveDuplicateAndUnidentifiedEndpointsCannotLendTheirSharedSenderToAnotherPad() {
        let paths: [UInt64: [[UInt64]]] = [
            1: [[10, 11, 12, 13, 0]], 2: [[20, 11]], 3: [[30, 12], [31]], 0: [[40, 13]],
        ]
        #expect(TrackpadClickSource.uniqueSenders(in: paths, listeningTo: [1, 3]) == [10: 1])
        #expect(TrackpadClickSource.uniqueSenders(in: paths, listeningTo: [1, 2, 3]) == [10: 1, 20: 2])
    }

    private struct ScrollFixture {
        let pipeline: TouchPipeline
        let filter: InputFilter
        let clock: OSAllocatedUnfairLock<UInt64>

        init() {
            let pipeline = TouchPipeline()
            self.pipeline = pipeline
            let clock = OSAllocatedUnfairLock(initialState: DispatchTime.now().uptimeNanoseconds)
            self.clock = clock
            filter = InputFilter(fingerState: pipeline.fingerState, onClick: { _ in false }, uptime: { clock.withLock { $0 } })
            filter.setOptions(.init(blockScroll: true))
        }

        func touch(_ count: Int, at time: Double, device: UInt64 = 1) {
            let points = (0..<count).map { TouchPoint(id: $0, phase: .touching, x: Double($0) * 0.1, y: 0.5) }
            pipeline.handle(TouchFrame(timestamp: time, deviceID: device, touches: points))
        }

        func dropsScroll(continuous: Bool = true, sender: Int64 = 0, phase: CGScrollPhase? = nil,
                         momentum: CGMomentumScrollPhase = .none, millisecondsAfterLift: UInt64? = nil) throws -> Bool {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: continuous ? .pixel : .line,
                                             wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
            event.setIntegerValueField(try #require(CGEventField(rawValue: 87)), value: sender)
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: continuous ? 1 : 0)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
            let arrival: UInt64
            if let millisecondsAfterLift {
                let lift = try #require(pipeline.fingerState().liftedAt)
                arrival = lift + millisecondsAfterLift * 1_000_000
            } else {
                arrival = DispatchTime.now().uptimeNanoseconds
            }
            clock.withLock { $0 = arrival }
            return filter.shouldDrop(.scrollWheel, event)
        }
    }

    @Test(arguments: [0, 2])
    func firstScrollWhileLiftingOrAfterLiftBelongsToThreeFingerTouch(remaining: Int) throws {
        let input = ScrollFixture()
        input.touch(3, at: 1)
        input.touch(remaining, at: 1.05)
        #expect(try !input.dropsScroll(continuous: false))
        #expect(try input.dropsScroll(phase: remaining == 2 ? .began : nil, momentum: remaining == 0 ? .begin : .none))
        input.touch(0, at: 1.1)
        #expect(try input.dropsScroll(momentum: .continuous))
        input.touch(2, at: 2)
        #expect(try !input.dropsScroll())
        input.touch(0, at: 2.1)
        #expect(try !input.dropsScroll(momentum: .begin))
    }

    @Test func aFreshScrollBeginAfterLiftClosesEvenAnImmediateUnphasedTail() throws {
        let input = ScrollFixture()
        input.touch(3, at: 1)
        input.touch(0, at: 1.1)
        #expect(try input.dropsScroll(millisecondsAfterLift: 5))
        #expect(try !input.dropsScroll(phase: .began, millisecondsAfterLift: 10))
        #expect(try !input.dropsScroll(phase: .changed, millisecondsAfterLift: 15))
        #expect(try !input.dropsScroll(momentum: .begin, millisecondsAfterLift: 20))
    }

    @Test(arguments: [CGMomentumScrollPhase.none, .begin])
    func aLateFirstScrollAfterANonScrollingTouchPassesThrough(momentum: CGMomentumScrollPhase) throws {
        let input = ScrollFixture()
        input.touch(3, at: 1)
        input.touch(0, at: 1.1)
        #expect(try !input.dropsScroll(momentum: momentum, millisecondsAfterLift: 1_000))
    }

    @Test func momentumCanOutliveTheLiftWindowAndEndsWithTheSystemPhase() throws {
        let input = ScrollFixture()
        input.touch(3, at: 1)
        input.touch(0, at: 1.1)
        #expect(try input.dropsScroll(phase: .ended, millisecondsAfterLift: 2))
        #expect(try !input.dropsScroll(millisecondsAfterLift: 3))
        #expect(try input.dropsScroll(momentum: .begin, millisecondsAfterLift: 4))
        for elapsed: UInt64 in [104, 204, 304] {
            #expect(try input.dropsScroll(momentum: .continuous, millisecondsAfterLift: elapsed))
        }
        #expect(try input.dropsScroll(momentum: .end, millisecondsAfterLift: 310))
        #expect(try !input.dropsScroll(millisecondsAfterLift: 312))
        #expect(try !input.dropsScroll(momentum: .continuous, millisecondsAfterLift: 315))
    }

    @Test func enablingTheFilterDiscardsOldMomentumButIncludesCurrentlyHeldThreeFingers() throws {
        let input = ScrollFixture()
        input.touch(3, at: 1)
        input.filter.setOptions(.init())
        #expect(try !input.dropsScroll())
        input.touch(2, at: 1.05)
        input.filter.setOptions(.init(blockScroll: true))
        #expect(try !input.dropsScroll())
        input.touch(3, at: 1.08)
        input.touch(0, at: 1.1)
        #expect(try input.dropsScroll(momentum: .begin))
        input.filter.setOptions(.init())
        input.filter.setOptions(.init(blockScroll: true))
        #expect(try !input.dropsScroll(momentum: .begin))
        input.filter.setOptions(.init())
        input.touch(3, at: 2)
        input.filter.setOptions(.init(blockScroll: true))
        input.touch(2, at: 2.05)
        #expect(try input.dropsScroll())
    }

    @Test func rescanAndAnOverlappingSecondTrackpadDoNotInheritBlockedScroll() throws {
        let input = ScrollFixture()
        input.touch(3, at: 1)
        #expect(try input.dropsScroll())
        input.pipeline.reset()
        #expect(try !input.dropsScroll(momentum: .begin))
        input.touch(3, at: 2)
        #expect(try input.dropsScroll())
        input.touch(2, at: 2.1, device: 2)
        #expect(try !input.dropsScroll())
        input.touch(0, at: 2.2)
        #expect(try !input.dropsScroll())
        input.touch(0, at: 2.3, device: 2)
        #expect(try !input.dropsScroll(momentum: .begin))
    }

    @Test func momentumFromAnotherIdentifiedPadPassesAfterItsFingersLift() throws {
        let input = ScrollFixture()
        input.filter.setClickDevices([100: 1, 200: 2])
        input.touch(3, at: 1)
        input.touch(2, at: 1.02, device: 2)
        input.touch(0, at: 1.06, device: 2)
        input.touch(3, at: 1.08)
        #expect(try !input.dropsScroll(sender: 200, momentum: .begin))
        #expect(try input.dropsScroll(sender: 100, phase: .changed))
        input.touch(0, at: 1.10)
        #expect(try !input.dropsScroll(sender: 200, momentum: .continuous, millisecondsAfterLift: 5))
        #expect(try input.dropsScroll(sender: 100, momentum: .begin, millisecondsAfterLift: 8))
    }

    @Test func aReenabledTapDiscardsInterruptedMomentumButKeepsActivelyHeldThreeFingers() throws {
        let input = ScrollFixture()
        let disabled = try #require(CGEvent(source: nil))
        input.touch(3, at: 1)
        #expect(!input.filter.shouldDrop(.tapDisabledByTimeout, disabled))
        #expect(try input.dropsScroll())
        input.touch(0, at: 1.05)
        #expect(try input.dropsScroll(momentum: .begin, millisecondsAfterLift: 2))
        #expect(!input.filter.shouldDrop(.tapDisabledByTimeout, disabled))
        #expect(try !input.dropsScroll(momentum: .continuous, millisecondsAfterLift: 3))
        input.touch(3, at: 2)
        #expect(try input.dropsScroll())
    }

    private func makeFilter(onClick: @escaping @Sendable (UInt64) -> Bool = { $0 == 1 }) -> InputFilter {
        let filter = InputFilter(fingerState: { .init(counts: [1: 3, 2: 1]) }, onClick: onClick)
        filter.setClickDevices([100: 1, 200: 2])
        filter.setOptions(.init(captureClicks: true))
        return filter
    }

    /// Set the same Quartz metadata as a hardware event, without posting it.
    private func clickEvent(sender: Int64 = 100, number: Int64 = 1) throws -> CGEvent {
        let event = try #require(CGEvent(source: nil))
        event.type = .leftMouseDown // Quartz only stores mouse fields on mouse events.
        let senderField = try #require(CGEventField(rawValue: 87))
        event.setIntegerValueField(senderField, value: sender)
        event.setIntegerValueField(.mouseEventNumber, value: number)
        return event
    }

    @Test func overlappingCapturedButtonsOwnTheirDragsAndReleases() throws {
        let filter = makeFilter()
        let event = try clickEvent()
        let sequence: [CGEventType] = [.leftMouseDown, .rightMouseDown, .leftMouseDragged,
                                       .leftMouseUp, .rightMouseDragged, .rightMouseUp]
        #expect(sequence.map { filter.shouldDrop($0, event) } == Array(repeating: true, count: sequence.count))
        #expect(!filter.shouldDrop(.leftMouseUp, event))
        #expect(!filter.shouldDrop(.rightMouseUp, event))
    }

    @Test func ordinaryOrGeneratedClickDoesNotClearOtherButton() throws {
        let filter = makeFilter()
        let event = try clickEvent()
        #expect(filter.shouldDrop(.rightMouseDown, event))
        filter.setOptions(.init())
        #expect(!filter.shouldDrop(.leftMouseDown, event))
        #expect(!filter.shouldDrop(.leftMouseUp, event))
        filter.setOptions(.init(captureClicks: true))
        let generated = try clickEvent()
        generated.setIntegerValueField(.eventSourceUserData, value: ShortcutSender.commandClickEventTag)
        #expect(!filter.shouldDrop(.leftMouseDown, generated))
        #expect(!filter.shouldDrop(.leftMouseUp, generated))
        #expect(filter.shouldDrop(.rightMouseUp, event))
    }

    @Test func disabledTapForgetsBothCapturedButtons() throws {
        let filter = makeFilter()
        let event = try clickEvent()
        #expect(filter.shouldDrop(.rightMouseDown, event))
        #expect(filter.shouldDrop(.leftMouseDown, event))
        #expect(!filter.shouldDrop(.tapDisabledByTimeout, event))
        #expect(!filter.shouldDrop(.rightMouseUp, event))
        #expect(!filter.shouldDrop(.leftMouseUp, event))
    }

    @Test func interleavedMouseAndOtherTrackpadNeverOwnTheCapturedTrackpadPress() throws {
        let calls = OSAllocatedUnfairLock(initialState: [UInt64]())
        let filter = makeFilter { device in
            calls.withLock { $0.append(device) }
            return true
        }
        let captured = try clickEvent(sender: 100, number: 11)
        #expect(filter.shouldDrop(.leftMouseDown, captured))
        for sender: Int64 in [200, 300, 0] {
            let other = try clickEvent(sender: sender, number: 12)
            #expect(!filter.shouldDrop(.leftMouseDown, other))
            #expect(!filter.shouldDrop(.leftMouseDragged, other))
            #expect(!filter.shouldDrop(.leftMouseUp, other))
        }
        #expect(filter.shouldDrop(.leftMouseDragged, captured))
        #expect(try filter.shouldDrop(.leftMouseUp, clickEvent(sender: 0, number: 11)))
        #expect(!filter.shouldDrop(.leftMouseUp, captured))
        #expect(calls.withLock { $0 } == [1])
    }

    @Test func capturedPressKeepsItsOriginalSendersThroughRescan() throws {
        let filter = makeFilter()
        filter.setClickDevices([100: 1, 101: 1])
        #expect(try filter.shouldDrop(.leftMouseDown, clickEvent(sender: 100, number: 11)))
        filter.setClickDevices([300: 1])
        #expect(try !filter.shouldDrop(.leftMouseDragged, clickEvent(sender: 300, number: 20)))
        #expect(try !filter.shouldDrop(.leftMouseUp, clickEvent(sender: 300, number: 20)))
        #expect(try filter.shouldDrop(.leftMouseDragged, clickEvent(sender: 101, number: 11)))
        filter.setClickDevices([:])
        #expect(try filter.shouldDrop(.leftMouseUp, clickEvent(sender: 101, number: 11)))
        #expect(try !filter.shouldDrop(.leftMouseUp, clickEvent(sender: 101, number: 11)))
    }

    @Test func freshUnmappedPressAfterRescanPassesItsOwnRelease() throws {
        let filter = makeFilter()
        #expect(try filter.shouldDrop(.leftMouseDown, clickEvent(sender: 100, number: 11)))
        filter.setClickDevices([:])
        #expect(try !filter.shouldDrop(.leftMouseDown, clickEvent(sender: 100, number: 12)))
        #expect(try !filter.shouldDrop(.leftMouseDragged, clickEvent(sender: 100, number: 12)))
        #expect(try !filter.shouldDrop(.leftMouseUp, clickEvent(sender: 100, number: 0)))
    }

    @Test func newSenderReusingLogicalDeviceIDCannotReplaceAnOlderPhysicalPress() throws {
        let filter = makeFilter()
        filter.setClickDevices([100: 1, 101: 1])
        #expect(try filter.shouldDrop(.leftMouseDown, clickEvent(sender: 100, number: 11)))
        filter.setClickDevices([300: 1, 101: 1])
        #expect(try filter.shouldDrop(.leftMouseDown, clickEvent(sender: 300, number: 12)))
        #expect(try filter.shouldDrop(.leftMouseUp, clickEvent(sender: 101, number: 11)))
        #expect(try filter.shouldDrop(.leftMouseUp, clickEvent(sender: 101, number: 12)))
    }
}
