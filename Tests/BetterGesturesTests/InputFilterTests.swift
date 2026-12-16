import CoreGraphics
import GestureCore
import Testing
import os
@testable import BetterGestures

struct InputFilterTests {
    @Test func installationIsOnlyNeededWhileCapturingClicks() {
        let filter = InputFilter(handlePress: { _, _ in false }, hardwareButtonDown: { _ in false })
        #expect(!filter.needsInstallation)
        filter.setStrictDragEnabled(true)
        #expect(!filter.needsInstallation)
        filter.setCaptureClicks(true)
        #expect(filter.needsInstallation)
        filter.setCaptureClicks(false)
        #expect(!filter.needsInstallation)
    }

    @Test func inactiveDuplicateAndUnidentifiedEndpointsCannotLendTheirSharedSenderToAnotherPad() {
        let paths: [UInt64: [[UInt64]]] = [
            1: [[10, 11, 12, 13, 0]], 2: [[20, 11]], 3: [[30, 12], [31]], 0: [[40, 13]],
        ]
        #expect(TrackpadClickSource.uniqueSenders(in: paths, listeningTo: [1, 3]) == [10: 1])
        #expect(TrackpadClickSource.uniqueSenders(in: paths, listeningTo: [1, 2, 3]) == [10: 1, 20: 2])
    }

    @Test func missingClickServiceRetriesWithoutRestartingListeningTrackpads() throws {
        var source = TrackpadClickSource()
        let filter = makeFilter()
        let active: Set<UInt64> = [1, 2]
        let first = source.deviceMap(listeningTo: active, at: 10) { nil }
        #expect(first.isEmpty && !source.retry.isDue(at: 11.9) && source.retry.isDue(at: 12))
        let partial = source.deviceMap(listeningTo: active, at: 12) { [2: [[200]], 0: [[99]]] }
        filter.setClickDevices(partial)
        #expect(try !filter.shouldDrop(.leftMouseDown, clickEvent(sender: 100)))
        #expect(partial == [200: 2] && !source.retry.isDue(at: 15.9) && source.retry.isDue(at: 16))
        let full = source.deviceMap(listeningTo: active, at: 16) { [1: [[100, 99]], 2: [[200]], 0: [[99]]] }
        #expect(full == [100: 1, 200: 2] && !source.retry.isDue(at: 100))
        filter.setClickDevices(full)
        #expect(try filter.shouldDrop(.leftMouseDown, clickEvent(sender: 100)))
        #expect(try !filter.shouldDrop(.leftMouseDown, clickEvent(sender: 99)))
    }

    @Test func emptyRegistryPathRetriesButAmbiguousOrUnidentifiableHardwareIsNeverClaimed() {
        var source = TrackpadClickSource()
        #expect(source.deviceMap(listeningTo: [1], at: 0) { [1: [[]]] }.isEmpty)
        #expect(source.retry.isDue(at: 2))
        #expect(source.deviceMap(listeningTo: [1], at: 2) { [1: [[50], [60]]] }.isEmpty)
        #expect(!source.retry.isDue(at: 100))
        #expect(source.deviceMap(listeningTo: []) {
            Issue.record("Devices without unique hardware IDs should never request registry attribution")
            return [:]
        }.isEmpty)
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
        let filter = InputFilter(handlePress: { press, phase in
            phase == .down && press.device == 1 && onClick(press.device)
        }, hardwareButtonDown: { _ in false })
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

    private struct GestureFixture {
        let pipeline: TouchPipeline
        let filter: InputFilter
        let held = OSAllocatedUnfairLock(initialState: true)

        init(preview: Bool = false, bindings: [Gesture: GestureAction] = [.twoAnchorTipTapRight: .commandClick]) {
            pipeline = TouchPipeline(captureAction: { _, _, _ in { .sent } },
                                     hardwareButtonDown: { [held] _ in held.withLock { $0 } })
            pipeline.apply(.init(enabled: true, previewing: preview, bindings: bindings))
            filter = InputFilter(handlePress: pipeline.handlePress, observeButtons: pipeline.observeButtons,
                                 hardwareButtonDown: { [held] _ in held.withLock { $0 } })
            filter.setClickDevices([100: 1, 101: 1, 200: 2])
            filter.setCaptureClicks(true)
        }

        func touch(_ count: Int, at time: Double, device: UInt64 = 1) {
            let fingers = (0..<count).map { TouchPoint(id: $0, phase: .touching, x: 0.2 + 0.18 * Double($0), y: 0.5) }
            pipeline.handle(TouchFrame(timestamp: time, deviceID: device, touches: fingers))
        }

        func tip(at time: Double, device: UInt64 = 1) {
            touch(3, at: time, device: device)
            touch(2, at: time + 0.03, device: device)
        }
    }

    @Test(arguments: [false, true]) func physicalPressFinishesBeforeNextTipWithSameAnchors(preview: Bool) throws {
        let input = GestureFixture(preview: preview)
        input.touch(2, at: 1)
        input.touch(3, at: 1.3)
        let press = try clickEvent()
        #expect(!input.filter.shouldDrop(.leftMouseDown, press))
        #expect(input.pipeline.liveSnapshot().heldButtons == [1: [.left]])
        #expect(input.pipeline.latestEventID() == 0) // the unassigned physical click stays native
        input.touch(2, at: 1.32)
        input.tip(at: 3)
        #expect(input.pipeline.latestEventID() == 0)
        input.touch(3, at: 3.1)
        #expect(!input.filter.shouldDrop(.leftMouseUp, press))
        #expect(input.pipeline.liveSnapshot().heldButtons.isEmpty)
        input.touch(2, at: 3.12) // the contact already down on release cannot trigger
        #expect(input.pipeline.latestEventID() == 0)
        input.tip(at: 3.2)
        #expect(input.pipeline.latestEventID() == 1)
    }

    @Test func ordinaryAndPreviouslyUnobservedDragsPassThroughWithoutGestureFallback() throws {
        for start in [CGEventType.leftMouseDown, .leftMouseDragged] {
            let input = GestureFixture()
            input.touch(1, at: 1)
            let press = try clickEvent()
            #expect(!input.filter.shouldDrop(start, press))
            input.touch(2, at: 1.3)
            #expect(!input.filter.shouldDrop(.leftMouseDragged, press))
            input.tip(at: 30) // A long drag still owns the touch session.
            #expect(input.pipeline.latestEventID() == 0)
            #expect(!input.filter.shouldDrop(.leftMouseUp, press))
            input.tip(at: 31)
            #expect(input.pipeline.latestEventID() == 1)
            input.touch(0, at: 31.1)
            #expect(input.pipeline.latestEventID() == 1)
        }
    }

    @Test func overlappingNativePressesIsolateButtonsDevicesAndLateReleases() throws {
        let input = GestureFixture()
        input.touch(2, at: 1)
        input.touch(2, at: 1, device: 2)
        let left = try clickEvent(number: 1)
        let right = try clickEvent(number: 2)
        #expect(!input.filter.shouldDrop(.leftMouseDown, left))
        #expect(!input.filter.shouldDrop(.rightMouseDown, right))
        #expect(input.pipeline.liveSnapshot().heldButtons == [1: [.left, .right]])
        #expect(!input.filter.shouldDrop(.leftMouseUp, left))
        #expect(input.pipeline.liveSnapshot().heldButtons == [1: [.right]])
        input.tip(at: 1.3)
        input.tip(at: 1.3, device: 2)
        #expect(input.pipeline.latestEventID() == 1)
        let newer = try clickEvent(number: 3)
        #expect(!input.filter.shouldDrop(.rightMouseDown, newer))
        #expect(!input.filter.shouldDrop(.rightMouseUp, right))
        #expect(input.pipeline.liveSnapshot().heldButtons == [1: [.right]])
        input.tip(at: 1.4)
        #expect(input.pipeline.latestEventID() == 1)
        #expect(!input.filter.shouldDrop(.rightMouseUp, newer))
        #expect(input.pipeline.liveSnapshot().heldButtons.isEmpty)
        input.tip(at: 1.5)
        #expect(input.pipeline.latestEventID() == 2)
    }

    @Test func missingReleaseRecoversOnRawLiftOrConfirmedHardwareUpWithAnchorsHeld() throws {
        for lift in [false, true] {
            let input = GestureFixture()
            input.touch(2, at: 1)
            #expect(try !input.filter.shouldDrop(.leftMouseDown, clickEvent()))
            input.held.withLock { $0 = false }
            if lift {
                input.touch(0, at: 1.1)
                input.touch(2, at: 2)
            }
            input.tip(at: 2.3)
            #expect(input.pipeline.liveSnapshot().heldButtons.isEmpty)
            #expect(input.pipeline.latestEventID() == 1)
        }
    }

    @Test func rawContactGapDuringLongPhysicalDragDoesNotReopenTipTap() throws {
        let input = GestureFixture()
        input.touch(2, at: 1)
        let press = try clickEvent()
        #expect(!input.filter.shouldDrop(.leftMouseDown, press))
        input.touch(0, at: 2)
        #expect(input.pipeline.liveSnapshot().heldButtons == [1: [.left]])
        input.touch(2, at: 3)
        input.tip(at: 10)
        #expect(input.pipeline.latestEventID() == 0)
        #expect(!input.filter.shouldDrop(.leftMouseUp, press))
        input.tip(at: 11)
        #expect(input.pipeline.latestEventID() == 1)
    }

    @Test(arguments: [CGMouseButton.left, .right], [false, true])
    func heldAcrossRescanWithHealthyTapDoesNotReopenTipTap(button: CGMouseButton, emptyScan: Bool) throws {
        let input = GestureFixture()
        let down = try clickEvent(sender: 100, number: 11)
        let left = button == .left
        input.touch(2, at: 1)
        #expect(!input.filter.shouldDrop(left ? .leftMouseDown : .rightMouseDown, down))
        input.pipeline.beginDeviceDrain()
        input.pipeline.reset()
        if emptyScan {
            input.filter.setClickDevices([:], generation: input.pipeline.clickDeviceGeneration)
            input.pipeline.beginDeviceDrain()
            input.pipeline.reset()
        }
        // A wake can restart just the frame stream. The tap still owns its original release.
        input.filter.setClickDevices([100: 1], generation: input.pipeline.clickDeviceGeneration)
        input.touch(2, at: 3)
        #expect(!input.filter.shouldDrop(left ? .leftMouseDragged : .rightMouseDragged, down))
        input.tip(at: 4)
        #expect(input.pipeline.latestEventID() == 0)
        input.held.withLock { $0 = false }
        #expect(!input.filter.shouldDrop(left ? .leftMouseUp : .rightMouseUp, down))
        input.tip(at: 5)
        #expect(input.pipeline.latestEventID() == 1)
    }

    @Test func reconnectKeepsOldCapturedReleaseSeparateFromNewNativePress() throws {
        let input = GestureFixture(bindings: [.threeFingerClick: .commandClick, .twoAnchorTipTapRight: .commandClick])
        input.touch(3, at: 1)
        #expect(try input.filter.shouldDrop(.leftMouseDown, clickEvent(sender: 100, number: 11)))
        input.pipeline.beginDeviceDrain()
        input.pipeline.reset()
        input.touch(3, at: 1.9)
        #expect(try !input.filter.shouldDrop(.rightMouseDown, clickEvent(sender: 100, number: 21)))
        input.filter.setClickDevices([300: 1, 101: 1], generation: input.pipeline.clickDeviceGeneration)
        input.touch(2, at: 2)
        #expect(try !input.filter.shouldDrop(.leftMouseDown, clickEvent(sender: 300, number: 12)))
        #expect(try input.filter.shouldDrop(.leftMouseUp, clickEvent(sender: 101, number: 11)))
        #expect(try !input.filter.shouldDrop(.leftMouseUp, clickEvent(sender: 101, number: 11)))
        input.tip(at: 2.3)
        #expect(input.pipeline.latestEventID() == 1)
        #expect(try !input.filter.shouldDrop(.leftMouseUp, clickEvent(sender: 101, number: 12)))
        input.tip(at: 2.4)
        #expect(input.pipeline.latestEventID() == 2)
    }

    @Test(arguments: [false, true])
    func pressDuringSenderPublicationGapCannotTriggerOrClaimAnAction(senderReplaced: Bool) throws {
        let input = GestureFixture()
        input.pipeline.beginDeviceDrain()
        input.pipeline.reset()
        input.touch(2, at: 1)
        let down = try clickEvent(sender: 100, number: 11)
        #expect(!input.filter.shouldDrop(.leftMouseDown, down))
        input.tip(at: 1.3)
        #expect(input.pipeline.latestEventID() == 0)
        let senders: [UInt64: UInt64] = senderReplaced ? [300: 1, 100: 2] : [100: 1]
        input.filter.setClickDevices(senders, generation: input.pipeline.clickDeviceGeneration)
        #expect(!input.filter.shouldDrop(.leftMouseDragged, down))
        input.tip(at: 2)
        #expect(input.pipeline.latestEventID() == (senderReplaced ? 1 : 0))
        #expect(input.pipeline.liveSnapshot().heldButtons.isEmpty)
    }

    @Test func matchingRetiredReleaseUnblocksEvenWithAnotherMouseDown() throws {
        let input = GestureFixture()
        let press = try clickEvent(sender: 100, number: 11)
        #expect(!input.filter.shouldDrop(.leftMouseDown, press))
        input.pipeline.beginDeviceDrain()
        input.pipeline.reset()
        input.filter.setClickDevices([100: 1], generation: input.pipeline.clickDeviceGeneration)
        input.touch(2, at: 3)
        input.tip(at: 3.4)
        #expect(input.pipeline.latestEventID() == 0)
        // A separate mouse keeps the aggregate HID flag high.
        #expect(!input.filter.shouldDrop(.leftMouseUp, press))
        input.tip(at: 4)
        #expect(input.pipeline.latestEventID() == 1)
    }

    @Test(arguments: [Int64(100), 101], [Int64(0), 12])
    func incompleteReleaseCannotUnlockAReconnectedPress(sender: Int64, newNumber: Int64) throws {
        let input = GestureFixture(preview: true, bindings: [.threeFingerClick: .commandClick, .twoAnchorTipTapRight: .commandClick])
        input.touch(3, at: 1)
        #expect(try input.filter.shouldDrop(.leftMouseDown, clickEvent(sender: 100, number: 11)))
        input.pipeline.beginDeviceDrain()
        input.pipeline.reset()
        input.filter.setClickDevices([100: 1, 101: 1], generation: input.pipeline.clickDeviceGeneration)
        input.touch(3, at: 2)
        #expect(try input.filter.shouldDrop(.leftMouseDown, clickEvent(sender: 100, number: newNumber)))
        input.touch(2, at: 2.05)
        let staleNumber: Int64 = newNumber == 0 ? 11 : 0
        #expect(try !input.filter.shouldDrop(.leftMouseUp, clickEvent(sender: sender, number: staleNumber)))
        input.tip(at: 2.3)
        #expect(input.pipeline.latestEventID() == 2)
        input.held.withLock { $0 = false }
        #expect(try input.filter.shouldDrop(.leftMouseUp, clickEvent(sender: sender, number: 0)))
        input.tip(at: 2.4)
        #expect(input.pipeline.latestEventID() == 3)
    }

    @Test func repeatedDownFromAliasAndInterruptedPassThroughPressHaveSingleLifetime() throws {
        let input = GestureFixture(preview: true, bindings: [.threeFingerClick: .commandClick, .twoAnchorTipTapRight: .commandClick])
        input.touch(3, at: 1)
        #expect(try input.filter.shouldDrop(.leftMouseDown, clickEvent(sender: 100, number: 3)))
        #expect(try input.filter.shouldDrop(.leftMouseDown, clickEvent(sender: 101, number: 3)))
        #expect(input.pipeline.latestEventID() == 1)
        #expect(try input.filter.shouldDrop(.leftMouseUp, clickEvent(sender: 101, number: 3)))
        input.touch(2, at: 1.1)
        #expect(try !input.filter.shouldDrop(.leftMouseDown, clickEvent(number: 4)))
        #expect(try !input.filter.shouldDrop(.tapDisabledByUserInput, clickEvent()))
        input.tip(at: 1.5)
        #expect(input.pipeline.latestEventID() == 1)
        #expect(try !input.filter.shouldDrop(.leftMouseUp, clickEvent(sender: 0, number: 4)))
        input.tip(at: 1.7)
        #expect(input.pipeline.latestEventID() == 1)
        #expect(try !input.filter.shouldDrop(.leftMouseUp, clickEvent(sender: 101, number: 4)))
        #expect(input.pipeline.liveSnapshot().heldButtons.isEmpty)
        input.held.withLock { $0 = false } // Both HID buttons are up after tap recovery.
        input.tip(at: 1.9)
        #expect(input.pipeline.latestEventID() == 2)
    }

    @Test func interruptedCapturedPressReturnsNativeDeliveryAndRecoversFromMissedRelease() throws {
        let input = GestureFixture(preview: true, bindings: [.threeFingerClick: .commandClick, .twoAnchorTipTapRight: .commandClick])
        input.touch(3, at: 1)
        let click = try clickEvent()
        #expect(input.filter.shouldDrop(.leftMouseDown, click))
        input.touch(2, at: 1.1)
        #expect(!input.filter.shouldDrop(.tapDisabledByTimeout, click))
        #expect(!input.filter.shouldDrop(.leftMouseDragged, click))
        input.tip(at: 1.5)
        #expect(input.pipeline.latestEventID() == 1)
        input.held.withLock { $0 = false } // The actual up happened while the tap was disabled.
        input.tip(at: 1.9)
        #expect(input.pipeline.latestEventID() == 2)
        #expect(!input.filter.shouldDrop(.leftMouseUp, click))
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
        generated.setIntegerValueField(.eventSourceUserData, value: CommandClickSender.eventTag)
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

    enum OtherPress: CaseIterable { case mouse, heldWhileDisabled, unknownDrag, lostRelease }

    @Test(arguments: [CGMouseButton.left, .right], OtherPress.allCases)
    func overlappingMouseCannotBorrowTheMappedClickException(button: CGMouseButton, other: OtherPress) throws {
        let held = OSAllocatedUnfairLock(initialState: true)
        let hardware: @Sendable (CGMouseButton) -> Bool = { $0 == button && held.withLock { $0 } }
        let decisions = OSAllocatedUnfairLock(initialState: [Bool]())
        let pipeline = TouchPipeline(captureAction: { _, context, _ in
            let allowed = context.canCommandClick?() == true
            decisions.withLock { $0.append(allowed) }
            return { allowed ? .sent : .targetChanged }
        }, hardwareButtonDown: hardware)
        pipeline.apply(.init(enabled: true, bindings: [.threeFingerClick: .commandClick]))
        let filter = InputFilter(handlePress: pipeline.handlePress, observeButtons: pipeline.observeButtons,
                                 hardwareButtonDown: hardware)
        filter.setClickDevices([100: 1])
        filter.setCaptureClicks(other != .heldWhileDisabled)
        let down: CGEventType = button == .left ? .leftMouseDown : .rightMouseDown
        let drag: CGEventType = button == .left ? .leftMouseDragged : .rightMouseDragged
        let up: CGEventType = button == .left ? .leftMouseUp : .rightMouseUp
        let mouse = try clickEvent(sender: other == .unknownDrag ? 0 : 333, number: 11)
        #expect(!filter.shouldDrop(other == .unknownDrag ? drag : down, mouse))
        filter.setCaptureClicks(true)
        let fingers = (1...3).map { TouchPoint(id: $0, phase: .touching, x: 0.2 * Double($0), y: 0.5) }
        func clickPad(at time: Double, number: Int64) throws {
            let event = try clickEvent(number: number)
            pipeline.handle(.init(timestamp: time, deviceID: 1, touches: fingers))
            #expect(filter.shouldDrop(down, event))
            #expect(filter.shouldDrop(up, event))
            pipeline.handle(.init(timestamp: time + 0.05, deviceID: 1, touches: []))
        }
        try clickPad(at: 1, number: 12)
        // Only the pad lifted. The mouse remains held and still vetoes a second click.
        try clickPad(at: 2, number: 13)
        #expect(decisions.withLock { $0 } == [false, false])
        held.withLock { $0 = false }
        if other == .lostRelease { filter.reconcileBlockedButtonsOnEventThread() }
        else { #expect(!filter.shouldDrop(up, mouse)) }
        held.withLock { $0 = true }
        try clickPad(at: 3, number: 14)
        #expect(decisions.withLock { $0 } == [false, false, true])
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
