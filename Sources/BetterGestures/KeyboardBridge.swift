import Foundation
import Security
import notify

/// A client can request a device focus transfer or one physical key and
/// modifiers. Clients cannot supply raw reports or key-up events.
@objc(BGVirtualKeyboardProtocol)
protocol VirtualKeyboardProtocol {
    func prepare(allowHandoff: Bool, reply: @escaping @Sendable (Bool) -> Void)
    func focusPointer(remote: Bool, timestamp: UInt64, reply: @escaping @Sendable (Bool) -> Void)
    func cancelFocus(timestamp: UInt64)
    func cancel(timestamp: UInt64)
    func send(key: UInt16, modifiers: UInt8, timestamp: UInt64, target: Int32,
              reply: @escaping @Sendable (Int32) -> Void)
}

enum KeyboardBridge {
    static let application = "dev.ozberk.BetterGestures"
    static let service = application + ".UniversalKeyboard"
    static let plist = service + ".plist"
    static let lifetime: UInt64 = 500_000_000
    static var now: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
    static let lifetimeInterval = DispatchTimeInterval.nanoseconds(Int(lifetime))

    /// The helper uses the raw monotonic clock, while local recognition uses
    /// DispatchTime. Only elapsed durations cross that boundary.
    static func isFresh(_ timestamp: UInt64, at time: UInt64 = now, reserving reserve: UInt64 = 0) -> Bool {
        reserve < lifetime && time &- timestamp < lifetime - reserve
    }

    static func timestamp(since start: DispatchTime, at time: DispatchTime = .now(), raw: UInt64 = now) -> UInt64 {
        let elapsed = time.uptimeNanoseconds &- start.uptimeNanoseconds
        return raw &- min(elapsed, lifetime)
    }

    enum Result: Int32 { case posted, disconnected, targetChanged, expired, unsupported, handoffFailed }

    // The caller can request a destination, never a particular mouse button.
    enum Target: Int32, Sendable {
        case keyboard, focused, handoff

        func accepts(_ focus: DeviceFocus?) -> Bool {
            switch self {
            case .keyboard: focus?.contains(.keyboard) == true
            case .focused: focus == DeviceFocus.Handoff(remote: true).destination
            case .handoff: focus == DeviceFocus.Handoff(remote: true).split
            }
        }
    }

    // Check both peers against our own signing team. Ad hoc/unidentified
    // executables cannot use the privileged path.
    static func requirement(for identifier: String) -> String? {
        var code: SecCode?
        var signed: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &signed) == errSecSuccess, let signed,
              SecCodeCopySigningInformation(signed, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.utf8.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) })
        else { return nil }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\" and !entitlement[\"com.apple.security.get-task-allow\"] exists"
    }
}

/// Universal Control publishes device-level input ownership, not window IDs.
/// The pointer and keyboard can cross the boundary at different times.
struct DeviceFocus: OptionSet, Sendable {
    let rawValue: UInt64
    static let keyboard = Self(rawValue: 1)
    static let pointer = Self(rawValue: 2)

    /// One contract for the app and the helper, in both directions.
    struct Handoff: Equatable, Sendable {
        let remote: Bool
        var split: DeviceFocus { remote ? .pointer : .keyboard }
        var destination: DeviceFocus { remote ? [.pointer, .keyboard] : [] }
    }

    var pointerIsRemote: Bool { contains(.pointer) }
    var keyboardIsRemote: Bool { contains(.keyboard) }
    var handoff: Handoff? {
        pointerIsRemote == keyboardIsRemote ? nil : Handoff(remote: pointerIsRemote)
    }

    struct Change: Sendable {
        let previous: DeviceFocus?
        let current: DeviceFocus?

        var crossed: Bool {
            guard let previous, let current else { return false }
            return previous.pointerIsRemote != current.pointerIsRemote
        }
        func resumesLocalHover(enabled: Bool) -> Bool {
            enabled && crossed && current?.pointerIsRemote == false
        }
        var keyboardFollowed: Bool {
            guard let handoff = previous?.handoff else { return false }
            return current == handoff.destination
        }
    }

    static func name(uid: uid_t) -> String { "user.uid.\(uid).com.apple.universalcontrol.inputstate" }

    static func read(token: Int32) -> Self? {
        var bits: UInt64 = 0
        guard token >= 0, notify_get_state(token, &bits) == NOTIFY_STATUS_OK, bits < 4 else { return nil }
        return Self(rawValue: bits)
    }
}

/// Physical macOS virtual key positions to USB HID Keyboard/Keypad usages.
/// Both callers validate the same table. Unassigned positions are zero.
struct VirtualChord: Equatable, Sendable {
    let usage: UInt16
    let modifiers: UInt8
    var function: Bool { modifiers & 0x10 != 0 }
    var usbModifiers: UInt8 { modifiers & 0x0f }

    init?(key: UInt16, modifiers: UInt8) {
        guard modifiers < 32, Int(key) < Self.usages.count else { return nil }
        let usage = Self.usages[Int(key)]
        guard usage != 0 else { return nil }
        self.usage = UInt16(usage)
        self.modifiers = modifiers
    }

    // Indexed by kVK_* in HIToolbox/Events.h. Extended keys include the ISO
    // section key, JIS keys, keypad, arrows, volume and F13 through F20.
    private static let usages: [UInt8] = [
        0x04,0x16,0x07,0x09,0x0b,0x0a,0x1d,0x1b,0x06,0x19,0x64,0x05,0x14,0x1a,0x08,0x15, // 00
        0x1c,0x17,0x1e,0x1f,0x20,0x21,0x23,0x22,0x2e,0x26,0x24,0x2d,0x25,0x27,0x30,0x12, // 10
        0x18,0x2f,0x0c,0x13,0x28,0x0f,0x0d,0x34,0x0e,0x33,0x31,0x36,0x38,0x11,0x10,0x37, // 20
        0x2b,0x2c,0x35,0x2a,0x58,0x29,   0,   0,   0,0x39,   0,   0,   0,   0,   0,   0, // 30
        0x6c,0x63,   0,0x55,   0,0x57,   0,0x53,0x80,0x81,0x7f,0x54,0x58,   0,0x56,0x6d, // 40
        0x6e,0x67,0x62,0x59,0x5a,0x5b,0x5c,0x5d,0x5e,0x5f,0x6f,0x60,0x61,0x89,0x87,0x85, // 50
        0x3e,0x3f,0x40,0x3c,0x41,0x42,0x91,0x44,0x90,0x68,0x6b,0x69,   0,0x43,0x65,0x45, // 60
           0,0x6a,0x49,0x4a,0x4b,0x4c,0x3d,0x4d,0x3b,0x4e,0x3a,0x50,0x4f,0x51,0x52,   0  // 70
    ]
}
