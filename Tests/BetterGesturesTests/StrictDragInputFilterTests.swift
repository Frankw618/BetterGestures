import CoreGraphics
import Foundation
import Testing
import os
@testable import BetterGestures

/// Quartz events are kept in memory. These tests never post input to the host.
struct StrictDragInputFilterTests {
    // After capture the serial test only reads the exact CGEvent emitted by the filter. A
    // CGEvent.data round trip on macOS can discard source metadata used for acknowledgment.
    private final class EmittedEvent: @unchecked Sendable {
        let value: CGEvent
        init(_ value: CGEvent) { self.value = value }
    }

    private struct Signals: Sendable {
        var held = false
        var rightHeld = false
        var fixedUptime: TimeInterval?
        var acceptBoundary = true
        var mayPost = true
        var pointerIsLocal = true
        var captureClick = false
        var downs: [TrackpadPress] = []
        var dragCallbacks = 0
        var posted: [EmittedEvent] = []
        var confirmed: [TrackpadPress] = []
        var allowRedrag = false
        var lease = true
        var children: [TrackpadPress] = []
        var pairedUps: [EmittedEvent] = []
        var retired: [TrackpadPress] = []
    }

    private struct Fixture {
        let signals = OSAllocatedUnfairLock(initialState: Signals())
        let filter: InputFilter

        init() {
            let state = signals
            filter = InputFilter(handlePress: { press, phase in
                state.withLock { value in
                    if phase == .down { value.downs.append(press) }
                    if phase == .drag { value.dragCallbacks += 1 }
                    if phase == .up { value.retired.append(press) }
                    return phase == .down && value.captureClick
                }
            }, commitDragRelease: { _, post in
                guard state.withLock({ $0.acceptBoundary }) else { return false }
                return post()
            }, confirmDragRelease: { press in state.withLock { $0.confirmed.append(press) } },
               claimRedrag: { released, next in
                   state.withLock {
                       guard $0.allowRedrag, $0.confirmed.last == released else { return false }
                       $0.children.append(next)
                       return true
                   }
               }, redragStillActive: { _ in state.withLock { $0.lease } },
               dragPointerIsLocal: { state.withLock { $0.pointerIsLocal } },
               makeDragReleaseEvent: {
                   let event = CGEvent(source: nil)
                   event?.type = .leftMouseUp
                   return event
               }, releasePointerState: { (.zero, []) }, postRelease: { event in
                   let emitted = EmittedEvent(event)
                   state.withLock { $0.posted.append(emitted) }
               },
               postSessionRelease: { event in
                   let captured = EmittedEvent(event)
                   state.withLock { $0.pairedUps.append(captured) }
               }, postAllowed: { state.withLock { $0.mayPost } },
               uptime: { state.withLock { $0.fixedUptime } ?? ProcessInfo.processInfo.systemUptime },
               hardwareButtonDown: { button in state.withLock { button == .left ? $0.held : $0.rightHeld } })
            filter.setClickDevices([100: 1, 101: 1, 200: 2])
            filter.setCaptureClicks(true)
            filter.setStrictDragEnabled(true)
        }

        func event(_ type: CGEventType, sender: Int64 = 100, number: Int64 = 7, pid: Int64 = 0,
                   privateSource: Bool = false) throws -> CGEvent {
            let event = try #require(CGEvent(source: nil))
            event.type = type
            event.setIntegerValueField(try #require(CGEventField(rawValue: 87)), value: sender)
            event.setIntegerValueField(.mouseEventNumber, value: number)
            event.setIntegerValueField(.eventSourceUnixProcessID, value: pid)
            event.setIntegerValueField(.eventSourceStateID, value: Int64(privateSource ? CGEventSourceStateID.privateState.rawValue : CGEventSourceStateID.hidSystemState.rawValue))
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            return event
        }

        @discardableResult
        func send(_ type: CGEventType, sender: Int64 = 100, number: Int64 = 7, pid: Int64 = 0,
                  privateSource: Bool = false) throws -> Bool {
            if type == .leftMouseDown { signals.withLock { $0.held = true } }
            return try filter.shouldDrop(type, event(type, sender: sender, number: number, pid: pid, privateSource: privateSource))
        }

        func request(after delay: Double = 0) throws {
            let press = try #require(signals.withLock { $0.downs.last })
            filter.releaseDragOnEventThread(press, requestedAt: ProcessInfo.processInfo.systemUptime - delay)
        }
        var posted: [CGEvent] { signals.withLock { $0.posted }.map(\.value) }
    }

    private func releasedFixture() throws -> Fixture {
        let f = Fixture()
        try f.send(.leftMouseDown)
        try f.send(.leftMouseDragged)
        try f.request()
        #expect(try !f.filter.shouldDrop(.leftMouseUp, #require(f.posted.only)))
        f.signals.withLock { $0.held = false } // The HID-level early up already cleared the macOS button.
        return f
    }

    private func motion(_ f: Fixture, number: Int64 = 7, dx: Int64 = 8, sender: Int64 = 100,
                        insert: (CGEvent) -> Void) throws -> Bool {
        let event = try f.event(.leftMouseDragged, sender: sender, number: number)
        event.location = CGPoint(x: 600, y: 140)
        event.setIntegerValueField(.mouseEventDeltaX, value: dx)
        return withoutActuallyEscaping(insert) { ordered in
            f.filter.shouldDrop(.leftMouseDragged, event, insertBefore: ordered)
        }
    }

    @Test func pointerDepartureBeforeNotificationCannotStartARedrag() throws {
        let f = try releasedFixture()
        f.signals.withLock { $0.allowRedrag = true; $0.pointerIsLocal = false }
        #expect(try motion(f) { _ in Issue.record("Synthesized a down after leaving Mac") })
        let child = try #require(f.signals.withLock { $0.children.only })
        #expect(f.signals.withLock { $0.retired.contains(child) && $0.pairedUps.isEmpty })
        f.signals.withLock { $0.pointerIsLocal = true }
        #expect(try motion(f) { _ in Issue.record("Reused a stale three-finger drag") })
    }

    enum RedragState: CaseIterable { case active, releasing, expired }

    @Test(arguments: RedragState.allCases)
    func commandClickArrivingDuringDragCannotInterruptOrDuplicateItsRelease(state: RedragState) throws {
        let f = try releasedFixture()
        f.signals.withLock { $0.allowRedrag = true; $0.fixedUptime = 100 }
        #expect(try !motion(f) { _ in })
        let child = try #require(f.signals.withLock { $0.children.only })
        if state != .active {
            f.filter.releaseDragOnEventThread(child, requestedAt: 100)
            if state == .expired {
                f.signals.withLock { $0.fixedUptime = 101 }
                f.filter.reconcileRedragOnEventThread()
            }
        }
        var inserted: [CGEventType] = []
        func generated(_ type: CGEventType) throws -> Bool {
            let event = try f.event(type, sender: 0, number: 0, privateSource: true)
            event.setIntegerValueField(.eventSourceUserData, value: CommandClickSender.eventTag)
            return f.filter.shouldDrop(type, event) { inserted.append($0.type) }
        }
        #expect(try generated(.leftMouseDown) == (state != .expired))
        if state == .active {
            #expect(try !motion(f) { _ in Issue.record("Another drag was started") })
            #expect(try !f.send(.leftMouseUp))
        } else {
            let release = try #require(f.signals.withLock { $0.pairedUps.only }?.value)
            #expect(f.filter.shouldDrop(.leftMouseUp, release) == (state == .expired))
        }
        // Even when the native drag ends between the two generated edges,
        // only its own release should reach the downstream app.
        #expect(try generated(.leftMouseUp) == (state != .expired))
        #expect(inserted == (state == .expired ? [.leftMouseUp] : []))
        #expect(try !generated(.leftMouseDown))
        #expect(try !generated(.leftMouseUp))
    }

    @Test func pointerDepartureBalancesAnExistingRedragAtItsLastMacLocation() throws {
        let f = try releasedFixture()
        f.signals.withLock { $0.allowRedrag = true }
        var inserted: [CGEventType] = []
        #expect(try !motion(f) { inserted.append($0.type) })
        #expect(inserted == [.leftMouseDown])
        let child = try #require(f.signals.withLock { $0.children.only })
        f.signals.withLock { $0.pointerIsLocal = false }
        f.filter.releaseDragOnEventThread(child, requestedAt: ProcessInfo.processInfo.systemUptime)
        f.filter.setStrictDragEnabled(false)
        f.filter.reconcileRedragOnEventThread()
        let up = try #require(f.signals.withLock { $0.pairedUps.only }?.value)
        #expect(up.type == .leftMouseUp)
        #expect(up.location == CGPoint(x: 600, y: 140))
        #expect(!f.filter.shouldDrop(.leftMouseUp, up))
        #expect(f.filter.shouldDrop(.leftMouseUp, up))
        #expect(f.signals.withLock { !$0.confirmed.contains(child) && $0.retired.contains(child) })
    }

    @Test func eachNewIntentCanRestartTheSameNumberAndRetainsItsFirstMovement() throws {
        let f = try releasedFixture()
        var injected: [CGEvent] = []
        #expect(try motion(f) { injected.append($0) }) // no touch evidence, even with nonzero old-number motion
        f.signals.withLock { $0.allowRedrag = true }
        #expect(try motion(f, dx: 0) { injected.append($0) })
        #expect(injected.isEmpty)
        for index in 0..<2 {
            #expect(try !motion(f) { injected.append($0) })
            #expect(injected.map(\.type) == Array(repeating: .leftMouseDown, count: index + 1))
            let down = try #require(injected.last)
            #expect(down.getIntegerValueField(.mouseEventNumber) == 7)
            #expect(down.getIntegerValueField(.mouseEventDeltaX) == 0)
            let child = try #require(f.signals.withLock { $0.children.last })
            #expect(child.id != f.signals.withLock { $0.confirmed.last?.id })
            #expect(try !motion(f) { _ in Issue.record("Duplicate logical down") })
            f.filter.releaseDragOnEventThread(child, requestedAt: ProcessInfo.processInfo.systemUptime)
            f.filter.releaseDragOnEventThread(child, requestedAt: ProcessInfo.processInfo.systemUptime)
            #expect(f.signals.withLock { $0.pairedUps.count } == index + 1)
            #expect(try motion(f) { _ in Issue.record("Extra release while the posted up is pending") })
            f.filter.reconcileRedragOnEventThread()
            let up = try #require(f.signals.withLock { $0.pairedUps.last }?.value)
            #expect(up.type == .leftMouseUp)
            #expect(!f.filter.shouldDrop(.leftMouseUp, up))
            #expect(f.filter.shouldDrop(.leftMouseUp, up))
            #expect(f.signals.withLock { $0.confirmed.last } == child)
        }
        #expect(try f.send(.leftMouseUp))
    }

    @Test(arguments: [0.499, 0.500, 0.501], [false, true])
    func childReleaseDeadlineIsIndependentOfProbeOrder(elapsed: TimeInterval, probeFirst: Bool) throws {
        let f = try releasedFixture()
        f.signals.withLock { $0.allowRedrag = true }
        #expect(try !motion(f) { _ in })
        let child = try #require(f.signals.withLock { $0.children.only })
        let start: TimeInterval = 100
        f.signals.withLock { $0.fixedUptime = start }
        f.filter.releaseDragOnEventThread(child, requestedAt: start)
        let up = try #require(f.signals.withLock { $0.pairedUps.only }?.value)

        f.signals.withLock { $0.fixedUptime = start + elapsed }
        if probeFirst { f.filter.reconcileRedragOnEventThread() }
        #expect(!f.filter.shouldDrop(.leftMouseUp, up))
        f.filter.reconcileRedragOnEventThread()
        #expect(f.filter.shouldDrop(.leftMouseUp, up))

        let timely = elapsed <= 0.5
        #expect(f.signals.withLock { $0.confirmed.filter { $0 == child }.count } == (timely ? 1 : 0))
        #expect(f.signals.withLock { $0.retired.filter { $0 == child }.count } == (timely ? 0 : 1))
        var inserted: [CGEventType] = []
        let dropped = try motion(f) { inserted.append($0.type) }
        #expect(dropped == !timely)
        #expect(inserted == (timely ? [.leftMouseDown] : []))
    }

    @Test func naturalEndOfAChildPassesExactlyOnceAndDoesNotArmAnotherChild() throws {
        let f = try releasedFixture()
        f.signals.withLock { $0.allowRedrag = true }
        var initialDowns: [CGEventType] = []
        #expect(try !motion(f) { initialDowns.append($0.type) })
        #expect(initialDowns == [.leftMouseDown])
        let child = try #require(f.signals.withLock { $0.children.last })
        #expect(try !f.send(.leftMouseUp))
        #expect(f.signals.withLock { $0.pairedUps.isEmpty && $0.retired.contains(child) })
        #expect(try !motion(f) { _ in Issue.record("No prior release ticket after the natural up") })
        #expect(f.signals.withLock { $0.children == [child] })
    }

    @Test(arguments: [false, true], [Int64(100), 101])
    func unnumberedUpFromAnActiveRedragBalancesItOnce(pending: Bool, sender: Int64) throws {
        let f = try releasedFixture()
        let stale = try f.event(.leftMouseUp, sender: sender, number: 0)
        f.signals.withLock { $0.allowRedrag = true }
        var inserted: [CGEventType] = []
        #expect(try !motion(f) { inserted.append($0.type) })
        let child = try #require(f.signals.withLock { $0.children.only })
        #expect(f.filter.shouldDrop(.leftMouseUp, stale, insertBefore: { inserted.append($0.type) }))
        #expect(f.signals.withLock { !$0.retired.contains(child) })
        if pending { f.filter.releaseDragOnEventThread(child, requestedAt: ProcessInfo.processInfo.systemUptime) }
        let up = try f.event(.leftMouseUp, sender: sender, number: 0)
        #expect(!f.filter.shouldDrop(.leftMouseUp, up, insertBefore: { inserted.append($0.type) }))
        #expect(inserted == [.leftMouseDown])
        #expect(f.signals.withLock { $0.retired.filter { $0 == child }.count } == 1)
        if pending {
            let duplicate = try #require(f.signals.withLock { $0.pairedUps.only }?.value)
            #expect(f.filter.shouldDrop(.leftMouseUp, duplicate))
        }
    }

    @Test(arguments: [Int64(0), 200, 999])
    func unknownUpDoesNotClaimAResumedDrag(sender: Int64) throws {
        let f = try releasedFixture()
        f.signals.withLock { $0.allowRedrag = true }
        var inserted: [CGEventType] = []
        #expect(try !motion(f) { inserted.append($0.type) })
        let other = try f.event(.leftMouseUp, sender: sender, number: 0)
        #expect(!f.filter.shouldDrop(.leftMouseUp, other, insertBefore: { inserted.append($0.type) }))
        #expect(inserted == [.leftMouseDown, .leftMouseUp]) // Balance our own down before the unrelated native up.
    }

    @Test(arguments: [false, true])
    func unnumberedNaturalUpCannotDuplicateAConfirmedReleaseOrStealANewPress(newDown: Bool) throws {
        let f = try releasedFixture()
        f.signals.withLock { $0.allowRedrag = true }
        #expect(try !motion(f) { _ in })
        let child = try #require(f.signals.withLock { $0.children.only })
        f.filter.releaseDragOnEventThread(child, requestedAt: ProcessInfo.processInfo.systemUptime)
        let synthetic = try #require(f.signals.withLock { $0.pairedUps.only }?.value)
        #expect(!f.filter.shouldDrop(.leftMouseUp, synthetic))
        if newDown {
            #expect(try !f.send(.leftMouseDown, number: 81))
            f.signals.withLock { $0.held = false }
        }
        #expect(try f.send(.leftMouseUp, sender: 101, number: 0) == !newDown)
        #expect(try !f.send(.leftMouseUp, sender: 101, number: 0))
    }

    @Test func delayedSameNumberEventsFromBeforeTheNewDownCannotDisplaceOrEndIt() throws {
        let f = try releasedFixture()
        let oldUp = try f.event(.leftMouseUp, sender: 101)
        let anonymousOldUp = try f.event(.leftMouseUp, sender: 0)
        let oldDrag = try f.event(.leftMouseDragged)
        f.signals.withLock { $0.allowRedrag = true }
        #expect(try !motion(f) { _ in })
        #expect(f.filter.shouldDrop(.leftMouseDragged, oldDrag))
        #expect(f.filter.shouldDrop(.leftMouseUp, oldUp))
        #expect(f.filter.shouldDrop(.leftMouseUp, anonymousOldUp))
        #expect(try !motion(f) { _ in Issue.record("The current drag must still be active") })
        #expect(try !f.send(.leftMouseUp))
        #expect(f.signals.withLock { $0.pairedUps.isEmpty && $0.children.count == 1 })
    }

    @Test func competingDownGetsThePairedUpFirstAndInvalidatesAnyQueuedDuplicate() throws {
        let f = try releasedFixture()
        f.signals.withLock { $0.allowRedrag = true }
        #expect(try !motion(f) { _ in })
        let child = try #require(f.signals.withLock { $0.children.last })
        f.filter.releaseDragOnEventThread(child, requestedAt: ProcessInfo.processInfo.systemUptime)
        let pending = try #require(f.signals.withLock { $0.pairedUps.only }?.value)
        let foreign = try f.event(.leftMouseDown, sender: 999, number: 111)
        var ordered: [CGEventType] = []
        #expect(!f.filter.shouldDrop(.leftMouseDown, foreign, insertBefore: { ordered.append($0.type) }))
        #expect(ordered == [.leftMouseUp])
        #expect(f.filter.shouldDrop(.leftMouseUp, pending))
        #expect(f.signals.withLock { $0.retired.contains(child) })
        #expect(try f.send(.leftMouseDragged)) // the older source is still quarantined
    }

    @Test(arguments: [false, true])
    func lossOfEligibilityBalancesAnAdoptedButtonEvenWithNoNativeHIDButton(disable: Bool) throws {
        let f = try releasedFixture()
        f.signals.withLock { $0.allowRedrag = true }
        #expect(try !motion(f) { _ in })
        let child = try #require(f.signals.withLock { $0.children.last })
        if disable { f.filter.setStrictDragEnabled(false) } else { f.signals.withLock { $0.lease = false } }
        f.filter.reconcileRedragOnEventThread()
        f.filter.reconcileRedragOnEventThread()
        let up = try #require(f.signals.withLock { $0.pairedUps.only }?.value)
        #expect(!f.filter.shouldDrop(.leftMouseUp, up))
        #expect(f.signals.withLock { $0.retired.contains(child) && !$0.confirmed.contains(child) })
        #expect(try f.send(.leftMouseUp))
    }

    enum PolicyChange: CaseIterable { case none, strictOff, strictOffOn, captureOff, captureOffOn, slowDelivery, stoppedTouchSource }

    @Test(arguments: PolicyChange.allCases)
    func aSubmittedUpSettlesExactlyOnceEvenIfThePolicyChanges(change: PolicyChange) throws {
        var passed = 0, confirmed = 0, retired = 0, duplicateDropped = 0
        for _ in 0..<32 {
            let f = Fixture()
            try f.send(.leftMouseDown)
            try f.send(.leftMouseDragged)
            try f.request()
            let up = try #require(f.posted.only)
            f.signals.withLock { $0.held = false }
            switch change {
            case .none: break
            case .strictOff: f.filter.setStrictDragEnabled(false)
            case .strictOffOn: f.filter.setStrictDragEnabled(false); f.filter.setStrictDragEnabled(true)
            case .captureOff: f.filter.setCaptureClicks(false)
            case .captureOffOn: f.filter.setCaptureClicks(false); f.filter.setCaptureClicks(true)
            case .slowDelivery: f.signals.withLock { $0.fixedUptime = ProcessInfo.processInfo.systemUptime + 1 }
            case .stoppedTouchSource: f.filter.setClickDevices([:], generation: 2)
            }
            if !f.filter.shouldDrop(.leftMouseUp, up) { passed += 1 }
            if f.filter.shouldDrop(.leftMouseUp, up) { duplicateDropped += 1 }
            confirmed += f.signals.withLock { $0.confirmed.count }
            retired += f.signals.withLock { $0.retired.count }
            f.signals.withLock { $0.allowRedrag = true }
            if change != .none {
                _ = try motion(f) { _ in Issue.record("A previous policy must not start a new drag") }
            }
        }
        #expect(passed == 32)
        #expect(duplicateDropped == 32)
        #expect(confirmed == (change == .none ? 32 : 0))
        #expect(retired == (change == .none ? 0 : 32))
    }

    enum PreviousUp: CaseIterable { case absent, delayed, otherPad, beforeNextDown }

    @Test(arguments: PreviousUp.allCases)
    func aSupersededUnoptimizedPressCannotCancelTheNewRelease(old: PreviousUp) throws {
        var newDowns = 0, newDrags = 0, releases = 0
        for _ in 0..<32 {
            let f = Fixture()
            try f.send(.leftMouseDown, number: 7)
            try f.send(.leftMouseDragged, number: 7)
            let up = try f.event(.leftMouseUp, sender: old == .otherPad ? 200 : 101, number: 7)
            if old == .beforeNextDown {
                f.signals.withLock { $0.held = false }
                _ = f.filter.shouldDrop(.leftMouseUp, up)
            }
            if try !f.send(.leftMouseDown, number: 8) { newDowns += 1 }
            if try !f.send(.leftMouseDragged, number: 8) { newDrags += 1 }
            if old == .delayed || old == .otherPad {
                // Its event number belongs to the earlier native press; no early up was posted for #7.
                #expect(!f.filter.shouldDrop(.leftMouseUp, up))
            }
            try f.request()
            releases += f.posted.filter { $0.getIntegerValueField(.mouseEventNumber) == 8 }.count
        }
        #expect(newDowns == 32 && newDrags == 32)
        #expect(releases == 32)
    }

    @Test(arguments: [false, true])
    func aGapInObservationOrAReassignedSenderVoidsThePriorDeliveryTicket(interrupted: Bool) throws {
        let f = Fixture()
        try f.send(.leftMouseDown)
        try f.send(.leftMouseDragged)
        try f.request()
        let old = try #require(f.posted.only)
        if interrupted {
            _ = try f.filter.shouldDrop(.tapDisabledByTimeout, f.event(.leftMouseDown))
        } else {
            f.filter.setClickDevices([100: 9, 101: 1], generation: 2)
        }
        #expect(f.filter.shouldDrop(.leftMouseUp, old))
        #expect(f.signals.withLock { $0.confirmed.isEmpty })
    }

    @Test func anUnnumberedDragOnTheSameDeviceDoesNotReplaceAnAlreadySubmittedRelease() throws {
        let f = Fixture()
        try f.send(.leftMouseDown)
        try f.send(.leftMouseDragged)
        try f.request()
        let up = try #require(f.posted.only)
        #expect(try !f.send(.leftMouseDragged, sender: 101, number: 0))
        f.filter.setStrictDragEnabled(false)
        #expect(!f.filter.shouldDrop(.leftMouseUp, up))
        #expect(f.filter.shouldDrop(.leftMouseUp, up))
        #expect(f.signals.withLock { $0.retired.count == 1 && $0.confirmed.isEmpty })
    }

    @Test func completelyDisabledFilterPassesInputButStillDropsItsOwnRetiredOutput() throws {
        let f = try releasedFixture()
        let old = try #require(f.posted.only)
        #expect(try f.send(.leftMouseUp))
        f.filter.setStrictDragEnabled(false)
        f.filter.setCaptureClicks(false)
        let counts = f.signals.withLock { ($0.downs.count, $0.dragCallbacks) }
        for type in [CGEventType.leftMouseDown, .leftMouseDragged, .leftMouseUp,
                     .rightMouseDown, .rightMouseDragged, .rightMouseUp] {
            #expect(try !f.send(type, number: 9))
        }
        #expect(f.filter.shouldDrop(.leftMouseUp, old))
        #expect(f.signals.withLock { $0.downs.count == counts.0 && $0.dragCallbacks == counts.1 })
    }

    @Test func freshDownReusingNumberSettlesTheOlderDebtBeforeItGetsANewToken() throws {
        let f = Fixture()
        try f.send(.leftMouseDown)
        try f.send(.leftMouseDragged)
        try f.request()
        let old = try #require(f.posted.only)
        let next = try f.event(.leftMouseDown, sender: 101, number: 7)
        let previous = try #require(f.signals.withLock { $0.downs.last })
        var paired: [CGEventType] = []
        #expect(!f.filter.shouldDrop(.leftMouseDown, next, insertBefore: { paired.append($0.type) }))
        #expect(paired == [.leftMouseUp])
        #expect(f.filter.shouldDrop(.leftMouseUp, old))
        #expect(f.signals.withLock { $0.downs.last != previous })
        try f.send(.leftMouseDragged)
        try f.request()
        #expect(f.posted.count == 2)
    }

    @Test func aCompetingDownGetsTheOutstandingNativeUpFirstAndThePostedCopyIsIgnored() throws {
        let f = Fixture()
        try f.send(.leftMouseDown)
        try f.send(.leftMouseDragged)
        try f.request()
        let queued = try #require(f.posted.only)
        var ordered: [CGEventType] = []
        let next = try f.event(.leftMouseDown, number: 8)
        #expect(!f.filter.shouldDrop(.leftMouseDown, next, insertBefore: { ordered.append($0.type) }))
        #expect(ordered == [.leftMouseUp])
        #expect(f.filter.shouldDrop(.leftMouseUp, queued))
        #expect(f.signals.withLock { $0.confirmed.isEmpty })
        #expect(try !f.send(.leftMouseDragged, number: 8))
        try f.request()
        #expect(f.posted.count == 2)
    }

    @Test func outOfOrderMovementCannotChangeTheNextDownLocationOrAnActiveDrag() throws {
        let f = try releasedFixture()
        let t = DispatchTime.now().uptimeNanoseconds + 1_000_000
        func move(_ offset: UInt64, _ x: CGFloat, ordered: (CGEvent) -> Void) throws -> Bool {
            let event = try f.event(.leftMouseDragged)
            event.timestamp = t + offset
            event.location = CGPoint(x: x, y: 100)
            event.setIntegerValueField(.mouseEventDeltaX, value: 1)
            return withoutActuallyEscaping(ordered) { f.filter.shouldDrop(.leftMouseDragged, event, insertBefore: $0) }
        }
        #expect(try move(20, 200) { _ in Issue.record("No movement claim yet") })
        #expect(try move(15, 150) { _ in Issue.record("Stale movement cannot claim") })
        f.signals.withLock { $0.allowRedrag = true }
        var downX: CGFloat?
        #expect(try !move(25, 250) { downX = $0.location.x })
        #expect(downX == 200)
        #expect(try !move(40, 400) { _ in Issue.record("Unexpected down") })
        #expect(try move(30, 300) { _ in Issue.record("Unexpected event") })
        let lateUp = try f.event(.leftMouseUp)
        lateUp.timestamp = t + 35 // still belongs to the active button; only movement uses the monotonic filter
        #expect(!f.filter.shouldDrop(.leftMouseUp, lateUp))
    }

    @Test func theOriginalButtonAndDragPassThenOneConfirmedReleaseOwnsOnlyItsNumberedTail() throws {
        let f = Fixture()
        #expect(try !f.send(.leftMouseDown))
        #expect(try !f.send(.leftMouseDragged, sender: 101))
        try f.request()
        try f.request()
        let release = try #require(f.posted.only)
        #expect(release.type == .leftMouseUp)
        #expect(release.getIntegerValueField(.mouseEventNumber) == 7)
        #expect(f.signals.withLock { $0.confirmed.isEmpty })
        #expect(!f.filter.shouldDrop(.leftMouseUp, release))
        #expect(f.filter.shouldDrop(.leftMouseUp, release)) // duplicate is suppressed
        #expect(f.signals.withLock { $0.confirmed == $0.downs })
        f.filter.setStrictDragEnabled(false)
        let drags = f.signals.withLock { $0.dragCallbacks }
        #expect(try !f.send(.leftMouseDragged, number: 0))   // ambiguous tail passes, without rearming
        #expect(f.signals.withLock { $0.dragCallbacks == drags })
        #expect(try !f.send(.leftMouseDragged, sender: 200, number: 7))
        #expect(try f.send(.leftMouseDragged, sender: 101))
        #expect(try f.send(.leftMouseUp, sender: 100))
        #expect(try !f.send(.leftMouseUp, sender: 101)) // the consumed up retired exactly this tail
    }

    enum Ineligible: CaseIterable {
        case unboundSource, mismatchedDragNumber, zeroNumber, sentByApp, privateSource, captured,
             noNativeDrag, disabled, permissionGone, stale, hardwareUp, otherDevice, missingSender,
             timeout, deviceChange, boundaryChanged, settingsChanged, rightHeld
    }

    @Test(arguments: Ineligible.allCases)
    func ineligibleSequencesCannotPost(reason: Ineligible) throws {
        let f = Fixture()
        if reason == .captured { f.signals.withLock { $0.captureClick = true } }
        let n: Int64 = reason == .zeroNumber ? 0 : 7
        try f.send(.leftMouseDown, number: n, pid: reason == .sentByApp ? Int64(getpid()) : 0,
                   privateSource: reason == .privateSource)
        if reason != .noNativeDrag {
            try f.send(.leftMouseDragged, sender: reason == .unboundSource ? 400 : 100,
                       number: reason == .mismatchedDragNumber ? 8 : n)
        }
        let owned = try #require(f.signals.withLock { $0.downs.first })
        switch reason {
        case .disabled: f.filter.setStrictDragEnabled(false)
        case .permissionGone: f.signals.withLock { $0.mayPost = false }
        case .hardwareUp: f.signals.withLock { $0.held = false }
        case .rightHeld: f.signals.withLock { $0.rightHeld = true }
        case .otherDevice: try f.send(.leftMouseDown, sender: 200, number: 10)
        case .missingSender: try f.send(.leftMouseDown, sender: 0, number: 0)
        case .timeout: _ = try f.filter.shouldDrop(.tapDisabledByTimeout, f.event(.leftMouseDown))
        case .deviceChange: f.filter.setClickDevices([100: 1], generation: 2)
        case .boundaryChanged: f.signals.withLock { $0.acceptBoundary = false }
        case .settingsChanged: f.filter.setStrictDragEnabled(false); f.filter.setStrictDragEnabled(true)
        default: break
        }
        f.filter.releaseDragOnEventThread(owned, requestedAt: ProcessInfo.processInfo.systemUptime - (reason == .stale ? 1 : 0))
        #expect(f.posted.isEmpty)
    }

    @Test func aLostUpFromAnotherDeviceCannotAuthorizeAnOverlappingTrackpadRelease() throws {
        let f = Fixture()
        try f.send(.leftMouseDown, sender: 99, number: 30)
        try f.send(.leftMouseDown)
        try f.send(.leftMouseDragged)
        try f.request()
        #expect(f.posted.isEmpty)
        f.signals.withLock { $0.held = false }
        try f.send(.leftMouseUp)
        try f.send(.leftMouseDown, number: 8)
        try f.send(.leftMouseDragged, number: 8)
        try f.request()
        #expect(f.posted.count == 1)
    }

    @Test func noAcknowledgmentLeavesTheNativeDragAndItsFirstRealReleaseUntouched() throws {
        let f = Fixture()
        try f.send(.leftMouseDown)
        try f.send(.leftMouseDragged)
        try f.request()
        let pending = try #require(f.posted.only)
        #expect(try !f.send(.leftMouseDragged, sender: 101))
        f.signals.withLock { $0.held = false }
        #expect(try !f.send(.leftMouseUp))
        #expect(f.filter.shouldDrop(.leftMouseUp, pending))
        #expect(f.signals.withLock { $0.confirmed.isEmpty })
    }

    @Test func aLateSyntheticUpCannotEndTheNextNativePress() throws {
        let f = Fixture()
        try f.send(.leftMouseDown)
        try f.send(.leftMouseDragged)
        try f.request()
        let old = try #require(f.posted.only)
        try f.send(.leftMouseDown, number: 8)  // an earlier native release was missed
        #expect(f.filter.shouldDrop(.leftMouseUp, old))
        #expect(f.signals.withLock { $0.confirmed.isEmpty })
        try f.send(.leftMouseDragged, number: 8)
        try f.request()
        try #require(f.posted.count == 2)
        #expect(!f.filter.shouldDrop(.leftMouseUp, f.posted[1]))
        #expect(try !f.send(.leftMouseUp, number: 7))
        #expect(try f.send(.leftMouseUp, number: 8))
    }

    @Test func aLateNumberedNativeUpAfterANewDownCannotStealTheNewDrag() throws {
        let f = Fixture()
        try f.send(.leftMouseDown)
        try f.send(.leftMouseDragged)
        try f.request()
        #expect(try !f.filter.shouldDrop(.leftMouseUp, #require(f.posted.only)))
        try f.send(.leftMouseDown, number: 8)
        #expect(try f.send(.leftMouseUp, sender: 101, number: 7))
        try f.send(.leftMouseDragged, number: 8)
        try f.request()
        #expect(f.posted.count == 2)
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

/// Called serially by the test in place of the event run loop. A real port is
/// never installed and no test input is delivered outside the in-memory filter.
private final class MemoryTap: InputEventTap, @unchecked Sendable {
    var isEnabled = true
    var canEnable = true
    var enables = 0
    var removals = 0

    func enable() -> Bool {
        enables += 1
        isEnabled = canEnable
        return isEnabled
    }

    func invalidate() {
        removals += 1
        isEnabled = false
    }
}

extension StrictDragInputFilterTests {
    @Test(arguments: [CGMouseButton.left, .right])
    func heldMouseAtTapInstallationVetoesReplacementUntilVerifiedUp(button: CGMouseButton) throws {
        let f = Fixture()
        let tap = MemoryTap()
        let down: CGEventType = button == .left ? .leftMouseDown : .rightMouseDown
        let up: CGEventType = button == .left ? .leftMouseUp : .rightMouseUp
        f.signals.withLock {
            $0.captureClick = true
            $0.held = button == .left
            $0.rightHeld = button == .right
        }
        f.filter.recoverTapOnEventThread(nil) { tap }
        #expect(try f.send(down))
        #expect(try f.send(up))
        tap.isEnabled = false
        // The external mouse lifted while the event tap was unavailable.
        f.signals.withLock { $0.held = false; $0.rightHeld = false }
        f.filter.recoverTapOnEventThread(tap)
        f.signals.withLock { $0.rightHeld = button == .right }
        #expect(try f.send(down, number: 12))
        f.signals.withLock { $0.held = false; $0.rightHeld = false }
        #expect(try f.send(up, number: 12))
        f.filter.reconcileBlockedButtonsOnEventThread()
        #expect(f.signals.withLock { $0.downs.map(\.overlapsUnattributedButton) } == [true, false])
    }

    @Test(arguments: [true, false], [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput])
    func aRecoveryCannotConsumeANewPressWhenTheOtherSignalArrivesLater(
        pollFirst: Bool, notice: CGEventType
    ) throws {
        let f = Fixture()
        let tap = MemoryTap()
        f.filter.recoverTapOnEventThread(nil) { tap }
        try f.send(.leftMouseDown)
        try f.send(.leftMouseDragged)
        try f.request()
        let pending = try #require(f.posted.only)
        f.signals.withLock { $0.held = false }
        tap.isEnabled = false
        func signal(poll: Bool) throws {
            if poll {
                f.filter.recoverTapOnEventThread(tap) { Issue.record("Healthy port replaced"); return nil }
            } else {
                let status = try f.event(.leftMouseUp)
                #expect(!f.filter.receive(notice, status, from: tap, insertBefore: { _ in Issue.record("Extra up") }))
            }
        }
        try signal(poll: pollFirst)
        #expect(f.filter.shouldDrop(.leftMouseUp, pending))
        #expect(f.signals.withLock { $0.confirmed.isEmpty && $0.retired == $0.downs })
        try f.send(.leftMouseDown, number: 8)
        try f.send(.leftMouseDragged, number: 8)
        try signal(poll: !pollFirst)
        try f.request()
        #expect(f.posted.map { $0.getIntegerValueField(.mouseEventNumber) } == [7, 8])
        #expect(tap.enables == 1 && tap.removals == 0)
        f.signals.withLock { $0.held = false }
        tap.isEnabled = false
        try signal(poll: pollFirst)
        #expect(tap.enables == 2)
        #expect(f.filter.shouldDrop(.leftMouseUp, f.posted[1]))
    }

    @Test func aFailedReplacementDoesNotRepeatCleanupOrLetTheOldPortHandleNewEvents() throws {
        let pulses = OSAllocatedUnfairLock(initialState: [String]())
        let filter = InputFilter(handlePress: { _, _ in true }, observeButtons: { signal in
            pulses.withLock { $0.append(String(describing: signal)) }
        }, hardwareButtonDown: { _ in false })
        filter.setCaptureClicks(true)
        filter.setClickDevices([100: 1])
        let first = MemoryTap(), next = MemoryTap()
        filter.recoverTapOnEventThread(nil) { first }
        first.isEnabled = false
        first.canEnable = false
        filter.recoverTapOnEventThread(first) { nil }
        #expect(first.removals == 1 && !filter.isInstalled)
        filter.recoverTapOnEventThread(nil) { nil }
        filter.recoverTapOnEventThread(nil) { next }
        #expect(filter.isInstalled)
        let down = try Fixture().event(.leftMouseDown)
        #expect(filter.receive(.leftMouseDown, down, from: next, insertBefore: { _ in }))
        #expect(!filter.receive(.tapDisabledByTimeout, down, from: first, insertBefore: { _ in }))
        #expect(!filter.receive(.leftMouseUp, down, from: first, insertBefore: { _ in }))
        filter.recoverTapOnEventThread(first) { Issue.record("Retired port tried to reinstall"); return nil }
        #expect(pulses.withLock { $0 } == ["interrupted", "resumed", "interrupted", "resumed"])
        #expect(filter.receive(.leftMouseUp, down, from: next, insertBefore: { _ in }))
    }

    @Test func pollingAloneRevokesCapturedButtonsAndNeverSwallowsTheirNativeRelease() throws {
        let held = OSAllocatedUnfairLock(initialState: false)
        let filter = InputFilter(handlePress: { _, _ in true }, hardwareButtonDown: { _ in held.withLock { $0 } })
        filter.setClickDevices([100: 1, 101: 1])
        filter.setCaptureClicks(true)
        let tap = MemoryTap()
        filter.recoverTapOnEventThread(nil) { tap }
        let f = Fixture()
        held.withLock { $0 = true }
        #expect(try filter.shouldDrop(.leftMouseDown, f.event(.leftMouseDown)))
        tap.isEnabled = false
        filter.recoverTapOnEventThread(tap) { nil }
        #expect(try !filter.shouldDrop(.leftMouseDragged, f.event(.leftMouseDragged, sender: 101)))
        held.withLock { $0 = false }
        #expect(try !filter.shouldDrop(.leftMouseUp, f.event(.leftMouseUp, sender: 101)))
    }

    @Test func recoveryBalancesAnActiveRedragOnlyOnceAndCannotRearmIt() throws {
        let f = Fixture()
        let tap = MemoryTap()
        f.filter.recoverTapOnEventThread(nil) { tap }
        try f.send(.leftMouseDown)
        try f.send(.leftMouseDragged)
        try f.request()
        #expect(try !f.filter.shouldDrop(.leftMouseUp, #require(f.posted.only)))
        f.signals.withLock { $0.held = false; $0.allowRedrag = true }
        #expect(try !motion(f) { _ in })
        tap.isEnabled = false
        f.filter.recoverTapOnEventThread(tap) { nil }
        f.filter.recoverTapOnEventThread(tap) { nil }
        let up = try #require(f.signals.withLock { $0.pairedUps.only }?.value)
        #expect(!f.filter.shouldDrop(.leftMouseUp, up))
        #expect(f.filter.shouldDrop(.leftMouseUp, up))
        #expect(try motion(f) { _ in Issue.record("Old redrag was rearmed") })
        #expect(f.signals.withLock { $0.children.count == 1 && $0.retired == $0.children })
    }
}

extension StrictDragInputFilterTests {
    /// Run the actual MainActor → CFRunLoop → MainActor path, with an inert tap.
    /// Calling recoverTapOnEventThread directly cannot detect actor inheritance.
    @Test @MainActor func installationRunsOnTheTapThreadAndCompletesOnMain() async {
        let clock = OSAllocatedUnfairLock(initialState: 10.0)
        let attempts = OSAllocatedUnfairLock(initialState: [String]())
        let tap = MemoryTap()
        let filter = InputFilter(handlePress: { _, _ in false }, uptime: { clock.withLock { $0 } }, makeTap: { _ in
            #expect(!Thread.isMainThread)
            let count = attempts.withLock { $0.append(Thread.current.name ?? ""); return $0.count }
            return count == 3 ? tap : nil
        }, hardwareButtonDown: { _ in false })
        func attempt(at time: Double, succeeds: Bool) async {
            clock.withLock { $0 = time }
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                filter.syncCapture(true) { failed in
                    MainActor.preconditionIsolated()
                    #expect(failed != succeeds && filter.isInstalled == succeeds)
                    done.resume()
                }
                filter.syncCapture(true) { _ in Issue.record("Repeated an in-flight attempt") }
            }
        }
        func early(_ time: Double) {
            clock.withLock { $0 = time }
            filter.syncCapture(true) { _ in Issue.record("Settings bypassed retry deadline") }
        }
        await attempt(at: 10, succeeds: false)
        early(10.01); early(11.99)
        await attempt(at: 12, succeeds: false)
        early(14); early(15.99)
        await attempt(at: 16, succeeds: true)
        tap.isEnabled = false
        tap.canEnable = false
        await attempt(at: 16.1, succeeds: false)
        early(18.09)
        await attempt(at: 18.1, succeeds: false)
        #expect(attempts.withLock { $0 } == Array(repeating: "InputFilter", count: 5))
    }

    @Test @MainActor func disablingWhileCreatingThePortDiscardsALateSuccess() async {
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let tap = MemoryTap()
        let filter = InputFilter(handlePress: { _, _ in false }, makeTap: { _ in
            entered.signal()
            _ = resume.wait(timeout: .now() + 3)
            return tap
        }, hardwareButtonDown: { _ in false })
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            filter.syncCapture(true) { failed in
                #expect(!failed && !filter.isInstalled && !filter.needsInstallation)
                done.resume()
            }
            #expect(entered.wait(timeout: .now() + 2) == .success)
            filter.syncCapture(false) { failed in #expect(!failed) }
            resume.signal()
        }
        #expect(tap.removals == 1)
    }

    @Test @MainActor func wakeRetriesAFailedEventTapWithoutWaitingForTheOldBackoff() async throws {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let tap = MemoryTap()
        let filter = InputFilter(handlePress: { _, _ in false }, uptime: { 10 }, makeTap: { _ in
            let count = attempts.withLock { $0 += 1; return $0 }
            return count == 1 ? nil : tap
        }, hardwareButtonDown: { _ in false })
        let firstFailed = await withCheckedContinuation { done in
            filter.syncCapture(true) { done.resume(returning: $0) }
        }
        try #require(firstFailed && filter.needsInstallation)
        filter.syncCapture(true) { _ in Issue.record("Routine retries must still back off") }
        filter.resetInstallationBackoff()
        filter.syncCapture(true) { failed in #expect(!failed) }
        let deadline = ContinuousClock.now + .seconds(1)
        while !filter.isInstalled && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(filter.isInstalled)
        #expect(attempts.withLock { $0 } == 2)
    }

    @Test func replacementAfterNotificationUsesTheSameInertFactory() throws {
        let tap = MemoryTap()
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let filter = InputFilter(handlePress: { _, _ in false }, makeTap: { _ in
            attempts.withLock { $0 += 1; return $0 == 1 ? tap : nil }
        }, hardwareButtonDown: { _ in false })
        filter.setCaptureClicks(true)
        filter.recoverTapOnEventThread(nil)
        tap.canEnable = false
        tap.isEnabled = false
        #expect(try !filter.receive(.tapDisabledByTimeout, Fixture().event(.leftMouseDown), from: tap, insertBefore: { _ in }))
        #expect(!filter.isInstalled && tap.removals == 1 && attempts.withLock { $0 } == 2)
    }
}

extension StrictDragInputFilterTests {
    @Test @MainActor func disablingDuringPortEnableNeverPublishesAStaleTap() async {
        final class BlockedTap: InputEventTap, @unchecked Sendable {
            let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            var isEnabled = false
            var removed = false
            func enable() -> Bool {
                entered.signal()
                _ = resume.wait(timeout: .now() + 3)
                isEnabled = true
                return true
            }
            func invalidate() { removed = true; isEnabled = false }
        }
        let port = BlockedTap()
        let filter = InputFilter(handlePress: { _, _ in false }, observeButtons: { event in
            if case .resumed = event { Issue.record("Announced a disabled port") }
        }, makeTap: { _ in port }, hardwareButtonDown: { _ in false })
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            filter.syncCapture(true) { failed in
                #expect(!failed && !filter.isInstalled && !filter.needsInstallation)
                done.resume()
            }
            #expect(port.entered.wait(timeout: .now() + 2) == .success)
            filter.syncCapture(false) { failed in #expect(!failed) }
            port.resume.signal()
        }
        #expect(port.removed)
    }
}
