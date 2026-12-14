import Foundation
import GestureCore
import notify
import os

/// Device ownership is independent of the Mac's frontmost application.
/// Never substitute a local key after attempting a remote one.
struct UniversalKeyboard: Sendable {
    let focus: @Sendable () -> DeviceFocus?
    let send: @Sendable (UInt16, UInt8, UInt64, KeyboardBridge.Target) -> KeyboardBridge.Result
    var cancel: @Sendable (UInt64) -> Void = { _ in }

    func route(_ local: ShortcutSender) -> ShortcutSender {
        // The dispatcher executes one prepared action at a time. Publish its
        // identity before entering XPC, without holding this lock across IPC.
        let pending = OSAllocatedUnfairLock<(timestamp: UInt64, target: KeyboardBridge.Target)?>(initialState: nil)
        return ShortcutSender(prepare: { action, context, deadline in
            guard let state = focus() else { return { .deviceUnknown } }
            func prepareLocal(requiring input: DeviceFocus) -> ShortcutSender.Prepared {
                let post = local.prepare(action, context, deadline)
                return {
                    // The device state can change before its notification runs.
                    guard focus()?.contains(input) == false else { return .cancelled }
                    return post()
                }
            }
            let key: KeyShortcut
            let target: KeyboardBridge.Target
            switch action {
            case .commandClick:
                guard !state.contains(.pointer) else { return { .remoteUnsupported } }
                return prepareLocal(requiring: .pointer)
            case .focusedShortcut(let shortcut):
                guard state.contains(.pointer) else { return prepareLocal(requiring: .pointer) }
                target = state.contains(.keyboard) ? .focused : .handoff
                key = shortcut
            case .shortcut(let shortcut):
                // With Focus off, hovering on the other device leaves typing on the Mac.
                guard state.contains(.keyboard) else { return prepareLocal(requiring: .keyboard) }
                target = .keyboard
                key = shortcut
            }

            let flags = Self.modifiers(key.modifiers)
            guard VirtualChord(key: key.keyCode, modifiers: flags) != nil else { return { .remoteUnsupported } }
            // Carry time already spent before capture into the helper's clock.
            // An ordinary remote shortcut keeps its existing transport budget.
            let elapsed = target == .keyboard ? 0 : DispatchTime.now().uptimeNanoseconds &- context.recognizedAt.uptimeNanoseconds
            let timestamp = KeyboardBridge.now &- min(elapsed, KeyboardBridge.lifetime)
            return {
                guard target.accepts(focus()) else { return .cancelled }
                guard DispatchTime.now() < deadline else { return .timedOut }
                guard KeyboardBridge.now &- timestamp < KeyboardBridge.lifetime else { return .timedOut }
                guard pending.withLock({ active in
                    guard active == nil, context.isCurrent() else { return false }
                    active = (timestamp, target)
                    return true
                }) else { return .cancelled }
                defer { pending.withLock { $0 = nil } }
                context.enter(.send)
                switch send(key.keyCode, flags, timestamp, target) {
                case .posted: return .remotePosted
                case .expired: return .timedOut
                case .targetChanged: return .targetChanged
                case .disconnected: return .remoteUnavailable
                case .unsupported: return .remoteUnsupported
                case .handoffFailed: return .remoteHandoffFailed
                }
            }
        }, invalidate: local.invalidate, cancelRemote: { reason in
            guard let active = pending.withLock({ $0 }) else { return }
            // Only the in-flight handoff may survive its own 0x2 -> 0x3
            // transition. Actions still in the queue are invalidated as usual.
            if reason == .keyboardFollowedPointer && active.target == .handoff { return }
            if reason == .pointerOnly && active.target == .keyboard { return }
            cancel(active.timestamp)
        })
    }

    static func modifiers(_ flags: KeyShortcut.Modifiers) -> UInt8 {
        var result: UInt8 = 0
        if flags.contains(.control) { result |= 1 }
        if flags.contains(.shift) { result |= 2 }
        if flags.contains(.option) { result |= 4 }
        if flags.contains(.command) { result |= 8 }
        if flags.contains(.function) { result |= 16 }
        return result
    }
}

/// One notification registration per app. A transition also retires old
/// window captures and pending focus returns without resetting finger tracking.
final class DeviceFocusMonitor: Sendable {
    private let token: Int32
    private let onChange = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    init() {
        let callback = onChange
        var value: Int32 = -1
        let status = notify_register_dispatch(DeviceFocus.name(uid: getuid()), &value, .global(qos: .userInteractive)) { _ in
            callback.withLock { $0 }?()
        }
        token = status == NOTIFY_STATUS_OK ? value : -1
    }

    deinit { if token >= 0 { notify_cancel(token) } }

    func current() -> DeviceFocus? { DeviceFocus.read(token: token) }

    func observe(pipeline: TouchPipeline, onChange didChange: @escaping @Sendable (DeviceFocus?) -> Void) {
        let callback = Self.observer(for: pipeline, didChange: didChange) { [weak self] in self?.current() }
        onChange.withLock { $0 = callback }
        callback()
    }

    func refresh() { onChange.withLock { $0 }?() }

    static func observer(for pipeline: TouchPipeline, didChange: @escaping @Sendable (DeviceFocus?) -> Void = { _ in },
                         read: @escaping @Sendable () -> DeviceFocus?) -> @Sendable () -> Void {
        let previous = OSAllocatedUnfairLock<DeviceFocus?>(initialState: nil)
        return { [weak pipeline] in
            guard let pipeline else { return }
            // Read and deliver in order even if startup, wake and a notification overlap.
            previous.withLock { old in
                let state = read()
                guard state != old else { return }
                // Unknown ownership on either side cancels every pending action.
                let change: ShortcutSender.Invalidation
                if old == .pointer && state == [.pointer, .keyboard] {
                    change = .keyboardFollowedPointer
                } else if old?.contains(.keyboard) == state?.contains(.keyboard) {
                    change = .pointerOnly
                } else {
                    change = .all
                }
                old = state
                pipeline.deviceFocusChanged(pointerIsRemote: state?.contains(.pointer), invalidation: change)
                didChange(state)
            }
        }
    }
}
