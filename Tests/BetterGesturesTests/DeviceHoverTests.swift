import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

/// All clocks, button requests and key recipients are isolated from the desktop.
struct DeviceHoverTests {
    private static let both: DeviceFocus = [.pointer, .keyboard]

    private final class Fixture: Sendable {
        typealias Work = @Sendable () -> Void
        let live = OSAllocatedUnfairLock<DeviceFocus?>(initialState: [])
        let timers = OSAllocatedUnfairLock(initialState: [(DispatchTime, Work)]())
        let requests = OSAllocatedUnfairLock(initialState: [UInt64]())
        let targets = OSAllocatedUnfairLock(initialState: [Bool]())
        let replies = OSAllocatedUnfairLock(initialState: [@Sendable (Bool) -> Void]())
        let cancelled = OSAllocatedUnfairLock(initialState: [UInt64]())
        let destinations = OSAllocatedUnfairLock(initialState: [String]())
        let start = DispatchTime.now()
        let simulatesMotion: Bool
        let hover: DeviceHover
        let pipeline: TouchPipeline
        let observe: Work
        let sender: ShortcutSender
        let done = DispatchSemaphore(value: 0)
        let results = OSAllocatedUnfairLock(initialState: [GestureOutcome]())

        init(delay: Int = 9, initially: DeviceFocus? = [], physical: Bool = true) {
            simulatesMotion = physical
            live.withLock { $0 = initially }
            let read: @Sendable () -> DeviceFocus? = { [live] in live.withLock { $0 } }
            hover = DeviceHover(read: read, request: { [requests, replies, targets] remote, stamp, current, reply in
                guard current() else { reply(false); return }
                targets.withLock { $0.append(remote) }
                requests.withLock { $0.append(stamp) }
                replies.withLock { $0.append(reply) }
            }, cancel: { [cancelled] stamp in cancelled.withLock { $0.append(stamp) } },
            schedule: { [timers] when, action in timers.withLock { $0.append((when, { action(when) })) } })
            hover.configure(enabled: true, delay: .milliseconds(delay * 10))
            if physical { hover.physicalPointerMoved(at: start) }
            let keyboard = UniversalKeyboard(focus: read, send: { [destinations] key, flags, _, target in
                #expect(key == 17 && flags == 8)
                destinations.withLock { $0.append("remote.\(target)") }
                return .posted
            }, hover: hover)
            sender = keyboard.route(.init(prepare: { [destinations] _,_,_ in {
                destinations.withLock { $0.append("local") }
                return .sent
            } }, invalidate: {}))
            pipeline = TouchPipeline(sender: sender, hardwareButtonDown: { _ in false })
            pipeline.setEventHandler { [results, done] event in
                if event.outcome == .pending { return }
                results.withLock { $0.append(event.outcome) }
                done.signal()
            }
            pipeline.apply(.init(enabled: true, bindings: [.twoAnchorTipTapRight: .shortcut(try! .init(parsing: "cmd+t"))]))
            observe = DeviceFocusMonitor.observer(for: pipeline, hover: hover, read: read)
            observe()
        }

        func move(_ state: DeviceFocus?) {
            if state == .pointer && live.withLock({ $0?.pointerIsRemote == false }) && simulatesMotion {
                hover.physicalPointerMoved(at: .now())
            }
            live.withLock { $0 = state }
            observe()
        }

        func fire(_ index: Int = 0) throws {
            let item = try #require(timers.withLock { $0.indices.contains(index) ? $0[index].1 : nil })
            item()
        }

        func respond(_ result: Bool, at index: Int = 0) throws {
            let cb = try #require(replies.withLock { $0.indices.contains(index) ? $0[index] : nil })
            cb(result)
        }

        func tap(_ t: Double = 1) {
            let anchors = [TouchPoint(id: 1, phase: .touching, x: 0.4, y: 0.5),
                           TouchPoint(id: 2, phase: .touching, x: 0.5, y: 0.5)]
            let tap = TouchPoint(id: 3, phase: .touching, x: 0.8, y: 0.5)
            pipeline.handle(.init(timestamp: t, touches: anchors))
            pipeline.handle(.init(timestamp: t+0.3, touches: anchors + [tap]))
            pipeline.handle(.init(timestamp: t+0.35, touches: anchors))
            pipeline.handle(.init(timestamp: t+0.5, touches: []))
        }

        func prepared() throws -> ShortcutSender.Prepared {
            let context = ActionContext(excludedBundleIDs: [], frontmostPID: nil, requiresOriginalForeground: false) { true }
            return sender.prepare(.shortcut(try .init(parsing: "cmd+t")), context, .distantFuture)
        }
    }

    @Test func everySliderValueUsesTheDeviceEntryTime() throws {
        for i in 1...100 {
            let f = Fixture(delay: i)
            f.live.withLock { $0 = .pointer }
            f.hover.observe(.pointer, at: f.start)
            f.hover.observe(.pointer, at: f.start + .milliseconds(5))
            #expect(f.timers.withLock { $0.map(\.0) } == [f.start + .milliseconds(i*10)])
            #expect(f.requests.withLock { $0.isEmpty })
            try f.fire()
            try f.fire()
            #expect(f.requests.withLock { $0.count } == 1)
            #expect(f.destinations.withLock { $0.isEmpty })
        }
    }

    @Test func crossingBackBeforeDwellAndReentryDiscardStaleTimer() throws {
        let f = Fixture()
        f.move(.pointer)
        f.move([])
        f.move(.pointer)
        try f.fire()
        #expect(f.requests.withLock { $0.isEmpty })
        try f.fire(1)
        f.move(Self.both)
        try f.respond(true)
        f.move(.pointer)
        f.move(Self.both)
        #expect(f.requests.withLock { $0.count } == 1)
        #expect(f.timers.withLock { $0.count } == 3)
        #expect(f.cancelled.withLock { $0.isEmpty })
    }

    @Test func automaticTransferDuringDwellOrStartupAwaySendsNothing() throws {
        let f = Fixture(initially: .pointer)
        f.move(Self.both)
        f.move(.pointer)
        f.move(nil)
        f.move(.pointer)
        #expect(f.timers.withLock { $0.isEmpty })
        f.move([])
        f.move(.pointer)
        f.move(Self.both)
        try f.fire()
        #expect(f.requests.withLock { $0.isEmpty })
        #expect(f.hover.pending == nil)
    }

    @Test func staleStatusAndSettingsChangesRetireDwell() throws {
        let f = Fixture()
        f.move(.pointer)
        f.live.withLock { $0 = [] }
        try f.fire()
        f.observe()
        f.move(.pointer)
        f.hover.configure(enabled: true, delay: .milliseconds(50))
        try f.fire(1)
        f.move([])
        f.move(.pointer)
        f.hover.configure(enabled: false, delay: .milliseconds(50))
        try f.fire(2)
        #expect(f.requests.withLock { $0.isEmpty })
        #expect(try f.prepared()() == .sent)
        #expect(f.destinations.withLock { $0 } == ["local"])
    }

    @Test func staleReplyCannotFinishAnotherVisitAndMissingReplyExpires() throws {
        let f = Fixture()
        f.move(.pointer)
        try f.fire()
        f.move([])
        f.move(.pointer)
        try f.fire(2)
        let second = try #require(f.hover.pending)
        try f.respond(true)
        try f.fire(1)
        #expect(f.hover.pending === second)
        try f.fire(3)
        #expect(f.hover.pending == nil)
        #expect(f.cancelled.withLock { $0 } == f.requests.withLock { $0 })
        try f.respond(true, at: 1)
        #expect(f.destinations.withLock { $0.isEmpty })
    }

    @Test func firstTipTapWaitsForTheSameHandoffAndPostsOnce() throws {
        let f = Fixture()
        f.move(.pointer)
        f.tap()
        try f.fire()
        f.move(Self.both)
        try f.respond(true)
        try #require(f.done.wait(timeout: .now()+1) == .success)
        #expect(f.results.withLock { $0 } == [.remotePosted])
        #expect(f.destinations.withLock { $0 } == ["remote.focused"])
        #expect(f.cancelled.withLock { $0.isEmpty })
    }

    @Test func aFailedHandoffNeverSendsToTheMacOrRetries() throws {
        let f = Fixture()
        f.move(.pointer)
        let first = try f.prepared()
        try f.fire()
        try f.respond(false)
        #expect(first() == .cancelled)
        #expect(try f.prepared()() == .remoteHandoffFailed)
        f.observe()
        #expect(f.requests.withLock { $0.count } == 1)
        #expect(f.destinations.withLock { $0.isEmpty })
    }

    @Test func aFailedSettleCannotReleaseAQueuedChordOnTheFirstOwnershipChange() throws {
        let f = Fixture()
        f.move(.pointer)
        let first = try f.prepared()
        try f.fire()
        f.move(Self.both)
        let second = try f.prepared()
        try f.respond(false)
        #expect(first() == .cancelled)
        #expect(second() == .cancelled)
        #expect(f.destinations.withLock { $0.isEmpty })
    }

    @Test func localReturnNeverSendsToPreviousDevice() throws {
        let f = Fixture()
        f.move(Self.both)
        f.move(.keyboard)
        f.tap()
        f.move([])
        try #require(f.done.wait(timeout: .now()+1) == .success)
        #expect(f.destinations.withLock { $0 } == ["local"])
        #expect(f.requests.withLock { $0.isEmpty })
    }

    @Test func deviceAndWindowShareTheReturnDwell() throws {
        let f = Fixture()
        f.move(Self.both)
        f.live.withLock { $0 = .keyboard }
        f.hover.observe(.keyboard, at: f.start)
        f.observe()
        #expect(f.timers.withLock { $0.map(\.0) } == [f.start + .milliseconds(90)])
        f.tap()
        try f.fire()
        #expect(f.hover.returningToMac)
        #expect(f.targets.withLock { $0 } == [false])
        f.move([])
        #expect(f.hover.returningToMac)
        #expect(f.destinations.withLock { $0.isEmpty })
        try f.respond(true)
        try #require(f.done.wait(timeout: .now()+1) == .success)
        #expect(!f.hover.returningToMac)
        #expect(f.destinations.withLock { $0 } == ["local"])
        #expect(f.cancelled.withLock { $0.isEmpty })
    }

    @Test func returnFlickerAndOldRepliesCannotRouteAcrossDevices() throws {
        let f = Fixture()
        f.move(Self.both)
        f.move(.keyboard)
        f.move(Self.both)
        try f.fire()
        #expect(f.targets.withLock { $0.isEmpty })
        f.move(.keyboard)
        try f.fire(1)
        let early = try f.prepared()
        f.move(Self.both)
        try f.respond(true)
        #expect(early() == .cancelled)
        #expect(f.destinations.withLock { $0.isEmpty })
        #expect(f.cancelled.withLock { $0.count } == 1)
        #expect(!f.hover.returningToMac)
    }

    @Test func eachFullRoundTripRequestsOnlyOnePulsePerDirection() throws {
        let f = Fixture()
        for n in 0..<12 {
            f.move(.pointer)
            try f.fire(4*n)
            f.move(Self.both)
            try f.respond(true, at: n*2)
            f.move(.keyboard)
            try f.fire(4*n+2)
            f.move([])
            try f.respond(true, at: n*2+1)
        }
        #expect(f.targets.withLock { $0 } == Array(repeating: [true, false], count: 12).flatMap { $0 })
        #expect(f.destinations.withLock { $0.isEmpty })
    }

    @Test func sideButtonReleaseDoesNotRestartTheWindowDelay() {
        var dwell = PointerDwell<CGPoint>()
        let start = DispatchTime.now()
        let point = CGPoint(x: 2, y: 5)
        _ = dwell.move(to: point, at: start, delay: .milliseconds(90))
        #expect(dwell.resume(at: .zero, now: start) == nil)
        #expect(dwell.resume(at: point, now: start + .milliseconds(75)) == start + .milliseconds(90))
        #expect(dwell.wake(at: start + .milliseconds(90)) == .focus(point))
        let after = start + .milliseconds(110)
        #expect(dwell.resume(at: point, now: after) == after)
        #expect(dwell.wake(at: after) == .focus(point))
        #expect(dwell.wake(at: after) == .idle)
        dwell.finish()
        #expect(dwell.resume(at: point, now: after) == nil)
        #expect(dwell.move(to: point, at: after, delay: .milliseconds(90)) == nil)
        #expect(dwell.move(to: .zero, at: after, delay: .milliseconds(90)) != nil)
        #expect(dwell.resume(at: .zero, now: after) == after + .milliseconds(90))
    }

    @Test func unrelatedGestureNeverSurvivesAPointerRoundTrip() throws {
        let f = Fixture()
        f.move(.pointer)
        f.tap()
        f.move([])
        f.move(Self.both)
        try #require(f.done.wait(timeout: .now()+1) == .success)
        #expect(f.results.withLock { $0 } == [.cancelled])
        #expect(f.destinations.withLock { $0.isEmpty })
    }
}

extension DeviceHoverTests {
    private func sample(_ x: Double, y: Double = 0.4, device: UInt64 = 1, id: Int = 1,
                        fingers: Int = 1, builtIn: Bool = true) -> TouchFrame {
        .init(timestamp: 1, deviceID: device, builtIn: builtIn, touches: (0..<fingers).map {
            .init(id: id + $0, phase: .touching, x: x + Double($0) * 0.1, y: y)
        })
    }

    @Test(arguments: [true, false])
    func continuingThroughTheDeviceBoundaryRestartsDwellUntilTheFingerStops(remote: Bool) throws {
        let f = Fixture(delay: 10, initially: remote ? [] : Self.both)
        let split: DeviceFocus = remote ? .pointer : .keyboard
        f.hover.track(sample(0.20), at: f.start)
        f.live.withLock { $0 = split }
        f.hover.observe(split, at: f.start)
        var next = 0
        for i in 1...250 {
            let now = f.start + .milliseconds(8*i)
            f.hover.track(sample(0.20 + Double(i)*0.002), at: now)
            if let due = f.timers.withLock({ [next] in $0.indices.contains(next) ? $0[next].0 : nil }), due <= now {
                try f.fire(next)
                next += 1
            }
            #expect(f.requests.withLock { $0.isEmpty })
        }
        let expected = f.start + .milliseconds(2100)
        if f.timers.withLock({ [next] in $0[next].0 }) < expected {
            try f.fire(next)
            next += 1
        }
        #expect(f.requests.withLock { $0.isEmpty })
        let finalDeadline = f.timers.withLock { [next] in $0[next].0 }
        #expect(finalDeadline == expected)
        f.hover.track(sample(0.7), at: expected - .milliseconds(2))
        try f.fire(next)
        #expect(f.targets.withLock { $0 } == [remote])
        #expect(f.destinations.withLock { $0.isEmpty })
        #expect(next < 25)
    }

    @Test func slowMotionAccumulatesWithoutCountingReplacedFingersOrOtherGestures() {
        let motion = PointerMotion()
        #expect(motion.activity(in: sample(0.5)) != .pointer)
        motion.configure(enabled: true)
        #expect(motion.activity(in: sample(0.3)) != .pointer)
        #expect(motion.activity(in: sample(0.3001)) != .pointer)
        #expect(motion.activity(in: sample(0.3002)) != .pointer)
        #expect(motion.activity(in: sample(0.3003)) == .pointer)
        #expect(motion.activity(in: sample(0.6, device: 2, builtIn: false)) != .pointer)
        #expect(motion.activity(in: sample(0.6, y: 0.6, device: 2, builtIn: false)) == .pointer)
        #expect(motion.activity(in: sample(0.3003)) != .pointer)
        #expect(motion.activity(in: sample(0.8, id: 2)) != .pointer)
        #expect(motion.activity(in: sample(0.7, fingers: 2)) != .pointer)
        #expect(motion.activity(in: sample(0.4, fingers: 3)) != .pointer)
        #expect(motion.activity(in: sample(.nan)) != .pointer)
        #expect(motion.activity(in: sample(0.1)) != .pointer)
        #expect(motion.activity(in: sample(0.1, fingers: 0)) != .pointer)
        #expect(motion.activity(in: sample(0.8)) != .pointer)
        motion.configure(enabled: false)
        #expect(motion.activity(in: sample(0.9)) != .pointer)
    }

    @Test func aSwipeCanPostponeButCannotInitiateAPulse() throws {
        for physical in [true, false] {
            let f = Fixture(delay: 10, physical: physical)
            f.live.withLock { $0 = .pointer }
            f.hover.observe(.pointer, at: f.start)
            f.hover.track(sample(0.3, fingers: 2), at: f.start + .milliseconds(30))
            f.hover.track(sample(0.4, fingers: 2), at: f.start + .milliseconds(80))
            try f.fire()
            #expect(f.requests.withLock { $0.isEmpty })
            try f.fire(1)
            #expect(f.requests.withLock { $0.count } == (physical ? 1 : 0))
        }
    }

    @Test func rapidReentryCannotReusePhysicalMotionFromTheFirstVisit() throws {
        let f = Fixture(physical: false)
        f.hover.physicalPointerMoved(at: f.start)
        f.move(.pointer)
        f.move([])
        f.move(.pointer)
        try f.fire(0)
        try f.fire(1)
        #expect(f.requests.withLock { $0.isEmpty })
    }

    @Test func samePhysicalMotionPostponesMacWindowAndDeviceWithIndependentTargets() throws {
        let f = Fixture(delay: 10)
        let point = CGPoint(x: 12, y: 14)
        var window = PointerDwell<CGPoint>()
        let start = f.start
        let delay = DispatchTimeInterval.milliseconds(100)
        _ = window.move(to: point, at: start, delay: delay)
        f.live.withLock { $0 = .pointer }
        f.hover.observe(.pointer, at: start)
        f.hover.track(sample(0.1), at: start)
        f.hover.track(sample(0.2), at: start + .milliseconds(99))
        f.hover.track(sample(0.2, fingers: 0), at: start + .milliseconds(100))
        let due = start + .milliseconds(199)
        #expect(window.wake(at: start + delay, lastMotion: f.hover.motion.latest) == .wait(due))
        try f.fire()
        #expect(f.requests.withLock { $0.isEmpty })
        #expect(f.timers.withLock { $0.last?.0 } == due)
        #expect(window.wake(at: due, lastMotion: f.hover.motion.latest) == .focus(point))
        try f.fire(1)
        #expect(f.requests.withLock { $0.count } == 1)
    }

    @Test func motionCancelsAnAlreadyClaimedRequestWithoutRepeatingThePulse() throws {
        let f = Fixture()
        f.move(.pointer)
        try f.fire()
        f.hover.pointerMoved(at: f.start + .milliseconds(120))
        try f.respond(false)
        #expect(f.hover.pending == nil)
        #expect(f.cancelled.withLock { $0 } == f.requests.withLock { $0 })
        #expect(f.targets.withLock { $0 } == [true])
    }

    @Test func movementDuringColdPreparationRetiresOnlyTheOldTimestamp() throws {
        let f = Fixture()
        let requests = OSAllocatedUnfairLock(initialState: [(@Sendable () -> Bool, @Sendable (Bool) -> Void)]())
        let timers = OSAllocatedUnfairLock(initialState: [Fixture.Work]())
        let hover = DeviceHover(read: { f.live.withLock { $0 } }, request: { _,_,current,reply in
            requests.withLock { $0.append((current,reply)) }
        }, cancel: { _ in }, schedule: { due, action in timers.withLock { $0.append({ action(due) }) } })
        hover.configure(enabled: true, delay: .milliseconds(100))
        hover.physicalPointerMoved(at: f.start)
        f.live.withLock { $0 = .pointer }
        hover.observe(.pointer, at: f.start)
        timers.withLock { $0[0] }()
        let first = try #require(requests.withLock { $0.first })
        hover.pointerMoved(at: f.start + .milliseconds(112))
        #expect(!first.0())
        first.1(false)
        try #require(timers.withLock { $0.count } == 3)
        timers.withLock { $0[2] }()
        timers.withLock { $0[1] }()
        try #require(requests.withLock { $0.count } == 2)
        let latest = requests.withLock { $0[1] }
        #expect(latest.0())
        latest.1(true)
        #expect(hover.pending == nil)
    }

    @Test func quickReturnWhileMovingNeverSubmitsEvenAfterOldDeadline() throws {
        let f = Fixture()
        f.move(.pointer)
        f.hover.pointerMoved(at: f.start + .milliseconds(80))
        try f.fire()
        f.move([])
        try f.fire(1)
        #expect(f.requests.withLock { $0.isEmpty })
    }

    @Test func frozenMacCoordinatesAreNotEvidenceOfAnIdleExternalMouse() throws {
        for stale in [false, true] {
            let f = Fixture(physical: false)
            if stale { f.hover.physicalPointerMoved(at: f.start - .seconds(2)) }
            f.hover.pointerMoved(at: f.start)
            f.move(.pointer)
            try f.fire()
            #expect(f.requests.withLock { $0.isEmpty })
            #expect(f.hover.pending == nil)
        }
    }

    @Test func aRelativeMouseMovementAfterEntryUsesTheSameDeadline() throws {
        let f = Fixture(delay: 10, physical: false)
        f.live.withLock { $0 = .pointer }
        f.hover.observe(.pointer, at: f.start)
        f.hover.physicalPointerMoved(at: f.start + .milliseconds(75))
        try f.fire()
        #expect(f.requests.withLock { $0.isEmpty })
        let due = f.timers.withLock { $0.last?.0 }
        #expect(due == f.start + .milliseconds(175))
        try f.fire(1)
        #expect(f.targets.withLock { $0 } == [true])
    }
}
