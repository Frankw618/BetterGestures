import Foundation
import Synchronization
import SystemConfiguration
import notify

/// A connection belongs to one signed GUI client. The daemon never loads user
/// preferences or accepts scripts, paths, event sequences or unpaired key edges.
final class KeyboardSession: NSObject, VirtualKeyboardProtocol, @unchecked Sendable {
    static let queue = DispatchQueue(label: "dev.ozberk.BetterGestures.virtual-keyboard")
    private let closed = Atomic(false)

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

    func prepare(reply: @escaping @Sendable (Bool) -> Void) {
        Self.queue.async { [self] in
            // Creating this keyboard posts no input. Only post() requires a remote target.
            reply(current && keyboardStart() && keyboardReady())
        }
    }

    func send(key: UInt16, modifiers: UInt8, timestamp: UInt64, reply: @escaping @Sendable (Int32) -> Void) {
        Self.queue.async { [self] in
            let result = post(key: key, modifiers: modifiers, timestamp: timestamp)
            reply(result.rawValue)
        }
    }

    private func post(key: UInt16, modifiers: UInt8, timestamp: UInt64) -> KeyboardBridge.Result {
        guard let chord = VirtualChord(key: key, modifiers: modifiers) else { return .unsupported }
        guard current, DeviceFocus.read(token: token)?.contains(.keyboard) == true else {
            return .targetChanged
        }
        guard KeyboardBridge.now &- timestamp < KeyboardBridge.lifetime else { return .expired }
        guard keyboardStart() else { return .disconnected }
        // A cold driver may take a moment to announce the new keyboard. Never
        // buffer a chord across a disconnect or beyond its originating gesture.
        while !keyboardReady() {
            if KeyboardBridge.now &- timestamp >= KeyboardBridge.lifetime { return .disconnected }
            if closed.load(ordering: .acquiring) || DeviceFocus.read(token: token)?.contains(.keyboard) != true { return .targetChanged }
            Thread.sleep(forTimeInterval: 0.005)
        }
        guard current, DeviceFocus.read(token: token)?.contains(.keyboard) == true else {
            return .targetChanged
        }
        guard KeyboardBridge.now &- timestamp < KeyboardBridge.lifetime else { return .expired }
        return keyboardPost(chord.usage, chord.usbModifiers, chord.function) ? .posted : .disconnected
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
