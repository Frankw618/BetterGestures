import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

/// Real anonymous XPC connections. This listener only counts requests and cannot post input.
@Suite(.serialized)
struct KeyboardConnectionTests {
    private final class Service: NSObject, NSXPCListenerDelegate, VirtualKeyboardProtocol, @unchecked Sendable {
        let listener = NSXPCListener.anonymous()
        let prepared = DispatchSemaphore(value: 0)
        let driverReady = OSAllocatedUnfairLock(initialState: true)
        let detached = DispatchSemaphore(value: 0)
        let attempted = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var clients: [NSXPCConnection] = []
        private var attempts = 0
        private var probes = 0
        private var keys: [UInt16] = []
        private var handoffSettings: [Bool] = []
        private var destinations: [Int32] = []
        private var heldReply: (@Sendable (Bool) -> Void)?
        private var heldSend: (UInt64, @Sendable (Int32) -> Void)?
        let received = DispatchSemaphore(value: 0)
        let focusReceived = DispatchSemaphore(value: 0)
        let focusCancelled = DispatchSemaphore(value: 0)
        let focusRequests = OSAllocatedUnfairLock(initialState: [UInt64]())
        let focusTargets = OSAllocatedUnfairLock(initialState: [Bool]())
        let cancelled = DispatchSemaphore(value: 0)
        let holdFirstSend: Bool
        let unavailableAttempts: Int
        let coldProbes: Int
        let stallFirstProbe: Bool
        let interruptFirstSend: Bool

        init(unavailable: Int = 0, cold: Int = 0, stall: Bool = false, interrupt: Bool = false,
             holdFirstSend: Bool = false) {
            unavailableAttempts = unavailable
            coldProbes = cold
            stallFirstProbe = stall
            interruptFirstSend = interrupt
            self.holdFirstSend = holdFirstSend
            super.init()
            listener.delegate = self
            listener.activate()
        }

        func make() -> NSXPCConnection? {
            let available = lock.withLock { attempts += 1; return attempts > unavailableAttempts }
            attempted.signal()
            return available ? NSXPCConnection(listenerEndpoint: listener.endpoint) : nil
        }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            connection.exportedInterface = NSXPCInterface(with: VirtualKeyboardProtocol.self)
            connection.exportedObject = self
            connection.invalidationHandler = { [detached] in detached.signal() }
            lock.withLock { clients.append(connection) }
            connection.activate()
            return true
        }

        func prepare(allowHandoff: Bool, reply: @escaping @Sendable (Bool) -> Void) {
            lock.withLock { handoffSettings.append(allowHandoff) }
            let index = lock.withLock { probes += 1; return probes }
            if stallFirstProbe && index == 1 {
                lock.withLock { heldReply = reply }
            } else {
                reply(index > coldProbes && driverReady.withLock { $0 })
            }
            prepared.signal()
        }

        func focusPointer(remote: Bool, timestamp: UInt64, reply: @escaping @Sendable (Bool) -> Void) {
            focusTargets.withLock { $0.append(remote) }
            focusRequests.withLock { $0.append(timestamp) }
            focusReceived.signal()
            reply(true)
        }

        func cancelFocus(timestamp: UInt64) {
            if focusRequests.withLock({ $0.last == timestamp }) { focusCancelled.signal() }
        }

        func send(key: UInt16, modifiers: UInt8, timestamp: UInt64, target: Int32,
                  reply: @escaping @Sendable (Int32) -> Void) {
            lock.withLock { destinations.append(target) }
            let index = lock.withLock { keys.append(key); return keys.count }
            if holdFirstSend && index == 1 {
                lock.withLock { heldSend = (timestamp, reply) }
                received.signal()
            } else if interruptFirstSend && index == 1 { drop() }
            else { reply(KeyboardBridge.Result.posted.rawValue) }
        }

        func cancel(timestamp: UInt64) {
            let match = lock.withLock { () -> (@Sendable (Int32) -> Void)? in
                guard heldSend?.0 == timestamp else { return nil }
                defer { heldSend = nil }
                return heldSend?.1
            }
            if let match {
                match(KeyboardBridge.Result.targetChanged.rawValue)
                cancelled.signal()
            }
        }

        func finishSend() {
            let held = lock.withLock {
                defer { heldSend = nil }
                return heldSend
            }
            held?.1(KeyboardBridge.Result.posted.rawValue)
        }

        func drop() { lock.withLock { clients.last }?.invalidate() }

        func finishFirstProbe() {
            let reply = lock.withLock {
                defer { heldReply = nil }
                return heldReply
            }
            reply?(true)
        }

        func end() {
            let old = lock.withLock {
                defer { clients = []; heldReply = nil }
                return clients
            }
            for connection in old { connection.invalidate() }
            listener.invalidate()
        }

        var allowed: [Bool] { lock.withLock { handoffSettings } }
        var targets: [Int32] { lock.withLock { destinations } }
        var connections: Int { lock.withLock { clients.count } }
        var sent: [UInt16] { lock.withLock { keys } }
    }

    private func wait(_ signal: DispatchSemaphore) -> Bool {
        signal.wait(timeout: .now() + 4) == .success
    }

    @Test func registrationAloneDoesNotMeanTheKeyboardIsReady() throws {
        let service = Service()
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        let states = OSAllocatedUnfairLock(initialState: [Bool]())
        let changed = DispatchSemaphore(value: 0)
        link.observeReadiness { ready in
            states.withLock { $0.append(ready) }
            changed.signal()
        }
        try #require(wait(changed))
        link.start()
        try #require(wait(changed))
        service.driverReady.withLock { $0 = false }
        link.refreshWhileVisible()
        try #require(wait(changed))
        service.driverReady.withLock { $0 = true }
        try #require(wait(changed))
        link.stop()
        try #require(wait(changed))
        #expect(states.withLock { $0 } == [false, true, false, true, false])
        #expect(service.connections == 1 && service.sent.isEmpty)
    }

    @Test(arguments: [false, true])
    func focusOnlyCrossingWaitsForPreparationAndUsesIndependentCancellation(remote: Bool) throws {
        let service = Service(stall: true)
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        link.start()
        try #require(wait(service.prepared))
        link.setHandoffEnabled(true)
        let stamp = KeyboardBridge.now
        let done = DispatchSemaphore(value: 0)
        link.focusPointer(remote: remote, timestamp: stamp, current: { true }) { ok in
            #expect(ok)
            done.signal()
        }
        #expect(service.focusReceived.wait(timeout: .now() + .milliseconds(15)) == .timedOut)
        service.finishFirstProbe()
        try #require(wait(service.focusReceived) && wait(done))
        link.cancelFocus(timestamp: stamp)
        try #require(wait(service.focusCancelled))
        #expect(service.focusRequests.withLock { $0 } == [stamp])
        #expect(service.focusTargets.withLock { $0 } == [remote])
        #expect(service.allowed == [false, true])
        #expect(service.sent.isEmpty && service.targets.isEmpty)
    }

    @Test func cancelledVisitCannotResumeOnAnotherHelper() throws {
        let service = Service(stall: true)
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        link.setHandoffEnabled(true)
        link.start()
        try #require(wait(service.prepared))
        let done = DispatchSemaphore(value: 0)
        link.focusPointer(remote: true, timestamp: KeyboardBridge.now, current: { true }) { ok in
            #expect(!ok)
            done.signal()
        }
        link.stop()
        try #require(wait(done))
        link.start()
        try #require(wait(service.prepared))
        service.finishFirstProbe()
        link.focusPointer(remote: true, timestamp: KeyboardBridge.now, current: { false }) { ok in
            #expect(!ok)
            done.signal()
        }
        try #require(wait(done))
        #expect(service.focusRequests.withLock { $0.isEmpty })
        #expect(service.sent.isEmpty && service.targets.isEmpty)
    }

    @Test func successfulDeliveryDuringColdRetryPublishesReadinessWithoutReplaying() throws {
        let service = Service(cold: 100)
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        let ready = DispatchSemaphore(value: 0)
        link.observeReadiness { if $0 { ready.signal() } }
        link.start()
        try #require(wait(service.prepared))
        // Wait for a second probe so the client has definitely entered backoff.
        try #require(wait(service.prepared))
        #expect(link.send(key: 17, modifiers: 8, timestamp: KeyboardBridge.now) == .posted)
        try #require(wait(ready))
        #expect(service.sent == [17])
    }

    enum Change: CaseIterable, Sendable {
        case preview, rebind, disable, exclude, losePermission, rescan, pointerRoundTrip, keyboardRoundTrip
        case unknown, expectedHandoff, pointerOnlyDuringTyping, keyboardMovesDuringTyping, pointerLeavesFocused
    }

    @Test(arguments: Change.allCases)
    func onlyTheRightOutstandingRequestSurvives(_ change: Change) throws {
        let service = Service(holdFirstSend: true)
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        link.setHandoffEnabled(true)
        link.start()
        try #require(wait(service.prepared))
        let typing = change == .pointerOnlyDuringTyping || change == .keyboardMovesDuringTyping
        let handoff = !typing && change != .pointerLeavesFocused
        let focus = OSAllocatedUnfairLock<DeviceFocus?>(initialState: handoff ? .pointer : [.keyboard, .pointer])
        let read: @Sendable () -> DeviceFocus? = { focus.withLock { $0 } }
        let sender = UniversalKeyboard(focus: read, send: link.send, cancel: link.cancel).route(.init(prepare: { _, _, _ in
            Issue.record("Unexpected local capture")
            return { .sent }
        }, invalidate: {}))
        let pipeline = TouchPipeline(sender: sender, hardwareButtonDown: { _ in false })
        let observe = DeviceFocusMonitor.observer(for: pipeline, read: read)
        observe()
        let complete = DispatchSemaphore(value: 0)
        let results = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
        pipeline.setEventHandler { event in
            if event.outcome == .pending { return }
            results.withLock { $0.append(event.outcome) }
            complete.signal()
        }
        let action: GestureAction = typing ? .shortcut(.commandW) : .focusedShortcut(.commandW)
        var settings = TouchPipeline.Settings(enabled: true, bindings: [.twoAnchorTipTapLeft: action])
        pipeline.apply(settings)
        let anchors = [TouchPoint(id: 1, phase: .touching, x: 0.4, y: 0.5),
                       TouchPoint(id: 2, phase: .touching, x: 0.5, y: 0.5)]
        let tap = TouchPoint(id: 3, phase: .touching, x: 0.2, y: 0.5)
        pipeline.handle(.init(timestamp: 1, touches: anchors))
        pipeline.handle(.init(timestamp: 1.3, touches: anchors + [tap]))
        pipeline.handle(.init(timestamp: 1.35, touches: anchors))
        try #require(wait(service.received))
        func move(_ value: DeviceFocus?) {
            focus.withLock { $0 = value }
            observe()
        }
        if handoff { move([.pointer, .keyboard]) }
        switch change {
        case .preview: settings.previewing = true
        case .rebind: settings.bindings[.twoAnchorTipTapLeft] = .focusedShortcut(try KeyShortcut(parsing: "cmd+t"))
        case .disable: settings.enabled = false
        case .exclude: settings.frontmostExcluded = true
        case .losePermission: settings.accessibilityTrusted = false
        case .rescan: pipeline.beginDeviceDrain()
        case .pointerRoundTrip: move(.keyboard); move([.keyboard, .pointer])
        case .keyboardRoundTrip: move(.pointer); move([.keyboard, .pointer])
        case .unknown: move(nil)
        case .expectedHandoff: break
        case .pointerOnlyDuringTyping, .pointerLeavesFocused: move(.keyboard)
        case .keyboardMovesDuringTyping: move(.pointer)
        }
        pipeline.apply(settings)
        let survives = change == .expectedHandoff || change == .pointerOnlyDuringTyping
        let cancelled = service.cancelled.wait(timeout: .now() + .milliseconds(180)) == .success
        service.finishSend()
        try #require(wait(complete))
        #expect(cancelled == !survives)
        #expect(results.withLock { $0 } == [survives ? .remotePosted : .targetChanged])
        // The previous cancellation must never tear down the next request.
        #expect(link.send(key: 17, modifiers: 8, timestamp: KeyboardBridge.now) == .posted)
        #expect(service.connections == 1)
        #expect(service.sent == [13, 17])
    }

    @Test func handoffUsesExplicitDestinationAndLosesPermissionWhenFocusIsOff() throws {
        let service = Service()
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        link.start()
        try #require(wait(service.prepared))
        #expect(link.send(key: 17, modifiers: 8, timestamp: KeyboardBridge.now, target: .handoff) == .disconnected)
        link.setHandoffEnabled(true)
        try #require(wait(service.prepared))
        #expect(service.sent.isEmpty)
        for target: KeyboardBridge.Target in [.handoff, .focused, .keyboard] {
            #expect(link.send(key: 17, modifiers: 8, timestamp: KeyboardBridge.now, target: target) == .posted)
        }
        link.setHandoffEnabled(false)
        try #require(wait(service.prepared))
        #expect(link.send(key: 17, modifiers: 8, timestamp: KeyboardBridge.now, target: .handoff) == .disconnected)
        #expect(service.allowed == [false, true, false])
        #expect(service.targets == [KeyboardBridge.Target.handoff.rawValue,
                                    KeyboardBridge.Target.focused.rawValue,
                                    KeyboardBridge.Target.keyboard.rawValue])
        #expect(service.sent == [17, 17, 17])
    }

    @Test func configurationChangesDuringSetupAndReconnectDoNotReplayInput() throws {
        let service = Service(stall: true)
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        link.start()
        try #require(wait(service.prepared))
        link.setHandoffEnabled(true)
        service.finishFirstProbe()
        try #require(wait(service.prepared))
        service.drop()
        try #require(wait(service.prepared))
        #expect(service.allowed == [false, true, true])
        #expect(service.targets.isEmpty && service.sent.isEmpty)
        #expect(service.connections == 2)
    }

    @Test func startupInitializesOnceAndReusesTheSameConnection() throws {
        let service = Service()
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        link.start()
        link.start()
        try #require(wait(service.prepared))
        #expect(service.sent.isEmpty)
        for key: UInt16 in [13, 17, 33] {
            #expect(link.send(key: key, modifiers: 8, timestamp: KeyboardBridge.now) == .posted)
        }
        link.refreshAfterWake()
        try #require(wait(service.prepared))
        #expect(service.connections == 1)
        #expect(service.sent == [13, 17, 33])
        link.stop()
        try #require(wait(service.detached))
        #expect(link.send(key: 17, modifiers: 8, timestamp: KeyboardBridge.now) == .disconnected)
        #expect(service.sent == [13, 17, 33])
    }

    @Test func slowKeyboardKeepsItsClientWhileMissingServiceRetries() throws {
        let service = Service(unavailable: 1, cold: 1)
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        link.start()
        try #require(wait(service.prepared))
        try #require(wait(service.prepared))
        #expect(service.connections == 1)
        #expect(service.sent.isEmpty)
        #expect(service.prepared.wait(timeout: .now() + 0.4) == .timedOut)
    }

    @Test(arguments: [false, true])
    func renewsLostOrUnresponsiveSessionWithoutAnotherGesture(stall: Bool) throws {
        let service = Service(stall: stall)
        let link = KeyboardConnection(probeTimeout: .milliseconds(350), makeConnection: service.make)
        defer { link.stop(); service.end() }
        link.start()
        try #require(wait(service.prepared))
        if !stall { service.drop() }
        try #require(wait(service.detached))
        try #require(wait(service.prepared))
        #expect(service.connections == 2)
        #expect(service.sent.isEmpty)
        #expect(link.send(key: 17, modifiers: 8, timestamp: KeyboardBridge.now) == .posted)
        #expect(service.sent == [17])
    }

    @Test func lostReplyNeverReplaysAShortcutOrCreatesTwoReplacementConnections() throws {
        let service = Service(interrupt: true)
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        link.start()
        try #require(wait(service.prepared))
        #expect(link.send(key: 13, modifiers: 8, timestamp: KeyboardBridge.now) != .posted)
        try #require(wait(service.prepared))
        #expect(link.send(key: 17, modifiers: 8, timestamp: KeyboardBridge.now) == .posted)
        #expect(service.prepared.wait(timeout: .now() + 0.4) == .timedOut)
        #expect(service.connections == 2)
        #expect(service.sent == [13, 17])
    }

    @Test func stoppingDuringBackoffCancelsAllRetriesAndAllowsAFreshStart() throws {
        let service = Service(unavailable: 1)
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        link.start()
        try #require(wait(service.attempted))
        link.stop()
        link.refreshAfterWake()
        #expect(service.attempted.wait(timeout: .now() + 0.5) == .timedOut)
        link.start()
        try #require(wait(service.prepared))
        #expect(service.connections == 1)
        #expect(service.sent.isEmpty)
    }
}

extension KeyboardConnectionTests {
    @Test(arguments: [false, true])
    func anUnsentHoverCannotSurviveCancellationDuringPreparation(disable: Bool) throws {
        let service = Service(stall: true)
        let link = KeyboardConnection(makeConnection: service.make)
        defer { link.stop(); service.end() }
        link.setHandoffEnabled(true)
        link.start()
        try #require(wait(service.prepared))
        let stamp = KeyboardBridge.now
        let results = OSAllocatedUnfairLock(initialState: [Bool]())
        let done = DispatchSemaphore(value: 0)
        link.focusPointer(remote: true, timestamp: stamp, current: { true }) { ok in
            results.withLock { $0.append(ok) }
            done.signal()
        }
        if disable {
            link.setHandoffEnabled(false)
            link.setHandoffEnabled(true)
        } else {
            link.cancelFocus(timestamp: stamp)
        }
        service.finishFirstProbe()
        try #require(wait(done))
        #expect(results.withLock { $0 } == [false])
        #expect(service.focusRequests.withLock { $0.isEmpty })
        #expect(service.sent.isEmpty)
    }
}
