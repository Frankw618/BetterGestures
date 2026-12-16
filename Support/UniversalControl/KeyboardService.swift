import Foundation
import Synchronization
import SystemConfiguration
import notify

/// A connection belongs to one signed GUI client. The daemon never loads user
/// preferences or accepts scripts, paths, event sequences or unpaired key edges.
final class KeyboardSession: NSObject, VirtualKeyboardProtocol, @unchecked Sendable {
    static let queue = DispatchQueue(label: "dev.ozberk.BetterGestures.virtual-keyboard")
    private let closed = Atomic(false)
    private let handoffEnabled = Atomic(false)
    private let cancelledTimestamp = Atomic<UInt64>(0)
    private let hover = HoverTransfers()

    private let uid: uid_t
    private let token: Int32

    init?(uid: uid_t) {
        guard uid != 0, Self.isCurrentUser(uid) else { return nil }
        var handle: Int32 = -1
        guard notify_register_check(DeviceFocus.name(uid: uid), &handle) == NOTIFY_STATUS_OK else { return nil }
        self.uid = uid
        token = handle
    }
    deinit { notify_cancel(token) }

    func close() -> Bool { !closed.exchange(true, ordering: .acquiringAndReleasing) }
    private var current: Bool { !closed.load(ordering: .acquiring) && Self.isCurrentUser(uid) }

    private static func isCurrentUser(_ uid: uid_t) -> Bool {
        var current: uid_t = 0
        return SCDynamicStoreCopyConsoleUser(nil, &current, nil) != nil && uid == current
    }

    func prepare(allowHandoff: Bool, reply: @escaping @Sendable (Bool) -> Void) {
        handoffEnabled.store(allowHandoff, ordering: .releasing)
        if !allowHandoff { hover.cancel(through: KeyboardBridge.now) }
        Self.queue.async { [self] in
            // Initialization does not post input. The keyboard remains usable
            // independently of virtual pointing device readiness.
            guard current else { reply(false); return }
            enableFocusPointer(handoffEnabled.load(ordering: .acquiring))
            reply(keyboardStart() && keyboardReady())
        }
    }

    // This must run on receipt. Enqueuing it behind the report would be too late.
    func cancel(timestamp: UInt64) {
        cancelledTimestamp.store(timestamp, ordering: .releasing)
    }

    func cancelFocus(timestamp: UInt64) {
        guard timestamp <= KeyboardBridge.now else { return }
        hover.cancel(through: timestamp)
    }

    func focusPointer(remote: Bool, timestamp: UInt64, reply: @escaping @Sendable (Bool) -> Void) {
        guard handoffEnabled.load(ordering: .acquiring), hover.begin(timestamp, now: KeyboardBridge.now)
        else { reply(false); return }
        Self.queue.async { [self] in
            let action = delivery(for: .handoff) { !self.hover.current(timestamp) }
            reply(action.focusPointer(remote: remote, timestamp: timestamp))
        }
    }

    func send(key: UInt16, modifiers: UInt8, timestamp: UInt64, target: Int32,
              reply: @escaping @Sendable (Int32) -> Void) {
        guard let destination = KeyboardBridge.Target(rawValue: target) else {
            reply(KeyboardBridge.Result.unsupported.rawValue)
            return
        }
        Self.queue.async { [self] in
            let action = delivery(for: destination) { self.cancelledTimestamp.load(ordering: .acquiring) == timestamp }
            reply(action.post(key: key, modifiers: modifiers, timestamp: timestamp, target: destination).rawValue)
        }
    }

    private func delivery(for destination: KeyboardBridge.Target, cancelled: @escaping () -> Bool) -> KeyboardDelivery {
        KeyboardDelivery(
            currentUser: { Self.isCurrentUser(self.uid) },
            sessionOpen: { !self.closed.load(ordering: .acquiring) && !cancelled() },
            permitsHandoff: { self.handoffEnabled.load(ordering: .acquiring) },
            focus: { DeviceFocus.read(token: self.token) },
            start: {
                if destination == .handoff && self.handoffEnabled.load(ordering: .acquiring) && !focusPointerReady() {
                    enableFocusPointer(true)
                }
                return keyboardStart()
            },
            keyboardReady: keyboardReady, pointerReady: focusPointerReady,
            requestFocus: requestKeyboardFocus,
            postChord: { chord, afterFn in
                keyboardPost(chord.usage, chord.usbModifiers, chord.function, afterFn)
            })
    }
}

final class KeyboardListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener = NSXPCListener(machServiceName: KeyboardBridge.service)
    // Confined to the report queue. A new client can arrive before the old
    // connection finishes invalidating during an app restart.
    private var clients = 0

    func start() {
        guard let requirement = KeyboardBridge.requirement(for: KeyboardBridge.application) else {
            _exit(EXIT_FAILURE)
        }
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = self
        // Only for a launch whose initiating client disappeared before check-in.
        KeyboardSession.queue.asyncAfter(deadline: .now() + .seconds(10)) { [self] in
            if clients == 0 { _exit(EXIT_SUCCESS) }
        }
        listener.activate()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let session = KeyboardSession(uid: connection.effectiveUserIdentifier) else { return false }
        KeyboardSession.queue.sync { clients += 1 }
        let end: @Sendable () -> Void = { [self, session] in
            guard session.close() else { return }
            KeyboardSession.queue.async { [self] in
                // Finish any in-progress key release before closing the driver
                // socket. Karabiner removes only this client's virtual device.
                clients -= 1
                if clients == 0 { _exit(EXIT_SUCCESS) }
            }
        }
        connection.interruptionHandler = end
        connection.invalidationHandler = end
        connection.exportedInterface = NSXPCInterface(with: VirtualKeyboardProtocol.self)
        connection.exportedObject = session
        connection.activate()
        return true
    }
}

@main
enum KeyboardService {
    static func main() {
        guard geteuid() == 0 else { exit(EXIT_FAILURE) }
        let service = KeyboardListener()
        DispatchQueue.global(qos: .userInitiated).async { service.start() }
        withExtendedLifetime(service) { dispatchMain() }
    }
}
