import Foundation
import ServiceManagement
import os

/// One authenticated connection owns the virtual keyboard for the lifetime of the app.
/// Only connection setup is retried. A failed shortcut is never sent a second time.
final class KeyboardConnection: @unchecked Sendable {
    static var service: SMAppService? {
        guard ListenerLaunch.current?.installed == true else { return nil }
        return .daemon(plistName: KeyboardBridge.plist)
    }
    static let log = Logger(subsystem: DebugLogger.subsystem, category: "universal-keyboard")
    private static let requirement = KeyboardBridge.requirement(for: KeyboardBridge.service)

    // All connection state is confined to this queue. The gesture sender waits
    // for its own reply outside the queue so a stalled send cannot block shutdown.
    private let queue = DispatchQueue(label: "dev.ozberk.BetterGestures.keyboard-link", qos: .userInitiated)
    private let makeConnection: @Sendable () -> NSXPCConnection?
    private let probeTimeout: DispatchTimeInterval
    private var enabled = false
    private var allowHandoff = false
    private var connection: NSXPCConnection?
    private var generation: UInt64 = 0
    private var probing = false
    private var preparedHandoff = false
    private var pendingHover: (timestamp: UInt64, complete: @Sendable (Bool) -> Void)?
    private var ready = false
    private var readinessChanged: (@Sendable (Bool) -> Void)?
    private var retryDelay = 250
    private var scheduled: DispatchWorkItem?

    init(probeTimeout: DispatchTimeInterval = .seconds(12),
         makeConnection: @escaping @Sendable () -> NSXPCConnection? = KeyboardConnection.makeSignedConnection) {
        self.probeTimeout = probeTimeout
        self.makeConnection = makeConnection
    }

    deinit {
        scheduled?.cancel()
        connection?.invalidate()
    }

    private static func makeSignedConnection() -> NSXPCConnection? {
        guard let requirement, let launch = ListenerLaunch.current else { return nil }
        if launch.installed && service?.status != .enabled { return nil }
        let link = NSXPCConnection(machServiceName: KeyboardBridge.service, options: .privileged)
        link.setCodeSigningRequirement(requirement)
        return link
    }

    func start() {
        queue.async { [self] in
            guard !enabled else { return }
            enabled = true
            connect()
        }
    }

    func stop() {
        queue.sync {
            enabled = false
            retire()
            retryDelay = 250
        }
    }

    func observeReadiness(_ receive: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            readinessChanged = receive
            receive(ready)
        }
    }

    private func updateReadiness(_ value: Bool) {
        guard ready != value else { return }
        ready = value
        readinessChanged?(value)
        if value { Self.log.notice("Virtual keyboard ready on persistent connection") }
    }

    /// Only the visible General pane requests a fresh successful probe.
    /// Missing connections and cold keyboards keep their own normal backoff.
    func refreshWhileVisible() {
        queue.async { [self] in
            if enabled && ready { prepare() }
        }
    }

    /// Hover and per-gesture Focus share one virtual pointing device.
    /// Configuration changes never submit a report or repeat an old chord.
    func setHandoffEnabled(_ value: Bool) {
        queue.async { [self] in
            guard allowHandoff != value else { return }
            allowHandoff = value
            if !value {
                preparedHandoff = false
                finishPendingHover(allow: false)
            }
            if enabled { prepare() }
        }
    }

    func refreshAfterWake() {
        queue.async { [self] in
            guard enabled else { return }
            connectOrPrepare()
        }
    }

    private func retire() {
        updateReadiness(false)
        generation &+= 1
        preparedHandoff = false
        finishPendingHover(allow: false)
        probing = false
        scheduled?.cancel()
        scheduled = nil
        connection?.invalidate()
        connection = nil
    }

    private func connect() {
        retire()
        guard let link = makeConnection() else { retry(); return }
        let id = generation
        connection = link
        link.remoteObjectInterface = NSXPCInterface(with: VirtualKeyboardProtocol.self)
        let lost: @Sendable () -> Void = { [weak self] in self?.disconnected(id) }
        link.interruptionHandler = lost
        link.invalidationHandler = lost
        link.activate()
        prepare()
    }

    private func disconnected(_ id: UInt64) {
        queue.async { [weak self] in self?.lostConnection(id) }
    }

    private func lostConnection(_ id: UInt64) {
        guard enabled, generation == id else { return }
        retire()
        Self.log.notice("Keyboard helper disconnected, reconnecting")
        retry()
    }

    private func retry() {
        let delay = retryDelay
        retryDelay = min(30_000, delay * 2)
        schedule(after: .milliseconds(delay)) { $0.connectOrPrepare() }
    }

    private func connectOrPrepare() {
        if connection == nil { connect() }
        else { prepare() }
    }

    private func schedule(after delay: DispatchTimeInterval, _ action: @escaping @Sendable (KeyboardConnection) -> Void) {
        scheduled?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, enabled else { return }
            scheduled = nil
            action(self)
        }
        scheduled = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Called only on the connection queue. Failures from a retired proxy
    /// can finish its own request but cannot tear down a newer connection.
    private func proxy(on connection: NSXPCConnection,
                       onError: @escaping @Sendable () -> Void = {}) -> VirtualKeyboardProtocol? {
        let id = generation
        let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable [weak self] _ in
            self?.disconnected(id)
            onError()
        }
        guard let remote = proxy as? VirtualKeyboardProtocol else { lostConnection(id); return nil }
        return remote
    }

    private func prepare() {
        guard let connection, !probing, let remote = proxy(on: connection) else { return }
        probing = true
        let id = generation
        schedule(after: probeTimeout) { $0.lostConnection(id) }
        let requestedHandoff = allowHandoff
        remote.prepare(allowHandoff: requestedHandoff) { [weak self] ready in
            self?.queue.async { [weak self] in
                guard let self, enabled, generation == id else { return }
                probing = false
                preparedHandoff = requestedHandoff && allowHandoff
                scheduled?.cancel()
                scheduled = nil
                if requestedHandoff != allowHandoff {
                    prepare()
                    return
                }
                finishPendingHover(allow: preparedHandoff)
                updateReadiness(ready)
                if ready {
                    retryDelay = 250
                } else {
                    // A connected Karabiner client initializes asynchronously.
                    // Keep it alive while waiting for the driver to report ready.
                    retry()
                }
            }
        }
    }

    private func finishPendingHover(allow: Bool) {
        let request = pendingHover
        pendingHover = nil
        request?.complete(allow)
    }

    /// Never block the main thread or replay a crossing on a new connection.
    func focusPointer(remote: Bool, timestamp: UInt64, current: @escaping @Sendable () -> Bool,
                      reply: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            finishPendingHover(allow: false)
            let id = generation
            let submit: @Sendable (Bool) -> Void = { [weak self] allowed in
                guard allowed, let self, generation == id, enabled, allowHandoff, preparedHandoff,
                      let connection, KeyboardBridge.isFresh(timestamp),
                      current() else { reply(false); return }
                guard let service = proxy(on: connection, onError: { reply(false) }) else { reply(false); return }
                service.focusPointer(remote: remote, timestamp: timestamp, reply: reply)
            }
            // A prior prepare(false) may still be in flight when Hover turns on.
            if enabled && allowHandoff && probing && !preparedHandoff {
                pendingHover = (timestamp, submit)
            } else {
                submit(true)
            }
        }
    }

    func cancelFocus(timestamp: UInt64) {
        revoke(.hover, timestamp: timestamp)
    }

    // Called from the recognizer. Never wait for the helper or disconnect the
    // persistent keyboard just to revoke one request.
    func cancel(timestamp: UInt64) {
        revoke(.shortcut, timestamp: timestamp)
    }

    private enum RequestKind { case hover, shortcut }

    private func revoke(_ kind: RequestKind, timestamp: UInt64) {
        queue.async { [weak self] in
            guard let self, enabled else { return }
            if kind == .hover, pendingHover?.timestamp == timestamp {
                finishPendingHover(allow: false)
                return
            }
            guard let connection, let remote = proxy(on: connection) else { return }
            switch kind {
            case .hover: remote.cancelFocus(timestamp: timestamp)
            case .shortcut: remote.cancel(timestamp: timestamp)
            }
        }
    }

    func send(key: UInt16, modifiers: UInt8, timestamp: UInt64, target: KeyboardBridge.Target = .keyboard) -> KeyboardBridge.Result {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: KeyboardBridge.Result.disconnected)
        let attempt: UInt64? = queue.sync {
            guard enabled, let connection, target != .handoff || allowHandoff else { return nil }
            let id = generation
            guard let remote = proxy(on: connection, onError: { done.signal() }) else { return nil }
            remote.send(key: key, modifiers: modifiers, timestamp: timestamp, target: target.rawValue) { raw in
                result.withLock { $0 = KeyboardBridge.Result(rawValue: raw) ?? .disconnected }
                done.signal()
            }
            return id
        }
        guard let attempt else { return .disconnected }
        guard done.wait(timeout: .now() + KeyboardBridge.lifetimeInterval + .milliseconds(100)) == .success else {
            disconnected(attempt)
            return .expired
        }
        let outcome = result.withLock { $0 }
        if outcome == .posted || outcome == .disconnected {
            queue.async { [weak self] in
                guard let self, enabled, generation == attempt else { return }
                if outcome == .posted && !ready && !probing {
                    // A real delivery may succeed before the next cold-start
                    // retry. Do not cancel a pending probe's own timeout.
                    scheduled?.cancel()
                    scheduled = nil
                    retryDelay = 250
                    updateReadiness(true)
                } else if outcome == .disconnected && ready {
                    updateReadiness(false)
                    prepare()
                }
            }
        }
        return outcome
    }
}
