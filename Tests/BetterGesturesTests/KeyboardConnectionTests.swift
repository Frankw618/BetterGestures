import Foundation
import Testing
@testable import BetterGestures

/// Real anonymous XPC connections. This listener only counts requests and cannot post input.
@Suite(.serialized)
struct KeyboardConnectionTests {
    private final class Service: NSObject, NSXPCListenerDelegate, VirtualKeyboardProtocol, @unchecked Sendable {
        let listener = NSXPCListener.anonymous()
        let prepared = DispatchSemaphore(value: 0)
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
        let unavailableAttempts: Int
        let coldProbes: Int
        let stallFirstProbe: Bool
        let interruptFirstSend: Bool

        init(unavailable: Int = 0, cold: Int = 0, stall: Bool = false, interrupt: Bool = false) {
            unavailableAttempts = unavailable
            coldProbes = cold
            stallFirstProbe = stall
            interruptFirstSend = interrupt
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
                reply(index > coldProbes)
            }
            prepared.signal()
        }

        func send(key: UInt16, modifiers: UInt8, timestamp: UInt64, target: Int32,
                  reply: @escaping @Sendable (Int32) -> Void) {
            lock.withLock { destinations.append(target) }
            let index = lock.withLock { keys.append(key); return keys.count }
            if interruptFirstSend && index == 1 { drop() }
            else { reply(KeyboardBridge.Result.posted.rawValue) }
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
