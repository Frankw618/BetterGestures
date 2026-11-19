import CoreGraphics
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

    @Test func threeFingerScrollPassesThroughWithoutTriggeringAClick() throws {
        let filter = makeFilter { _ in
            Issue.record("Scroll reached click recognition")
            return true
        }
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                         wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        event.setIntegerValueField(try #require(CGEventField(rawValue: 87)), value: 100)
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)

        #expect(InputFilter.eventMask & (CGEventMask(1) << CGEventType.scrollWheel.rawValue) == 0)
        #expect(!filter.shouldDrop(.scrollWheel, event))
    }

    private func makeFilter(onClick: @escaping @Sendable (UInt64) -> Bool = { $0 == 1 }) -> InputFilter {
        let filter = InputFilter(fingerCount: { [1: 3, 2: 1][$0, default: 0] }, onClick: onClick)
        filter.setClickDevices([100: 1, 200: 2])
        filter.setCaptureClicks(true)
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
        filter.setCaptureClicks(false)
        #expect(!filter.shouldDrop(.leftMouseDown, event))
        #expect(!filter.shouldDrop(.leftMouseUp, event))
        filter.setCaptureClicks(true)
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
