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
    var hover: DeviceHover?

    func route(_ local: ShortcutSender) -> ShortcutSender {
        // The dispatcher executes one prepared action at a time. Publish its
        // identity before entering XPC, without holding this lock across IPC.
        let pending = OSAllocatedUnfairLock<(timestamp: UInt64, target: KeyboardBridge.Target)?>(initialState: nil)
        return ShortcutSender(prepare: { action, context, deadline in
            guard let state = focus() else { return { .deviceUnknown } }
            func prepareLocal(requiring input: DeviceFocus, waiting: DeviceHover.Visit? = nil) -> ShortcutSender.Prepared {
                let ownsInput: @Sendable () -> Bool = {
                    guard let live = focus() else { return false }
                    return live.isDisjoint(with: input)
                }
                var localContext = context
                if case .shortcut = action {
                    localContext.localDeviceIsCurrent = { ownsInput() && context.isCurrent() }
                } else {
                    localContext.localDeviceIsCurrent = ownsInput
                    if let waiting { localContext.completedDeviceInput = waiting.completedDeviceInput }
                }
                // Freeze a focused window now, before waiting for the keyboard.
                // A later pointer movement must never retarget this shortcut.
                let post = local.prepare(action, localContext, deadline)
                return {
                    if let stopped = waiting?.wait(for: context, until: deadline) { return stopped }
                    // The device state can change before its notification runs.
                    guard ownsInput() else { return .cancelled }
                    guard context.isCurrent() else { return context.cancellation }
                    return post()
                }
            }
            let key: KeyShortcut
            let target: KeyboardBridge.Target
            let waiting: DeviceHover.Visit?
            switch action {
            case .commandClick:
                guard !state.pointerIsRemote else { return { .remoteUnsupported } }
                return prepareLocal(requiring: .pointer)
            case .focusedShortcut(let shortcut), .shortcut(let shortcut):
                // Hover owns the device crossing. A focused gesture still owns
                // its exact Mac window, but cannot submit a second side button.
                let route = hover?.routing(for: state)
                let hovering = route?.enabled == true
                waiting = route?.wait
                if hovering {
                    if state.handoff != nil && waiting == nil {
                        return { state.pointerIsRemote ? .remoteHandoffFailed : .cancelled }
                    }
                    guard state.pointerIsRemote else {
                        return prepareLocal(requiring: [.pointer, .keyboard], waiting: waiting)
                    }
                    target = .focused
                } else if case .focusedShortcut = action {
                    guard state.pointerIsRemote else { return prepareLocal(requiring: .pointer) }
                    target = state.keyboardIsRemote ? .focused : .handoff
                } else {
                    guard state.keyboardIsRemote else { return prepareLocal(requiring: .keyboard) }
                    target = .keyboard
                }
                key = shortcut
            }

            let flags = Self.modifiers(key.modifiers)
            guard VirtualChord(key: key.keyCode, modifiers: flags) != nil else { return { .remoteUnsupported } }
            // Carry time already spent before capture into the helper's clock.
            // An ordinary remote shortcut keeps its existing transport budget.
            let timestamp = target == .keyboard ? KeyboardBridge.now : KeyboardBridge.timestamp(since: context.recognizedAt)
            return { [waiting] in
                if let stopped = waiting?.wait(for: context, until: deadline) { return stopped }
                guard target.accepts(focus()) else { return .cancelled }
                guard DispatchTime.now() < deadline else { return .timedOut }
                guard KeyboardBridge.isFresh(timestamp) else { return .timedOut }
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
            if reason == .hoverTransfer && active.target == .focused { return }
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
    typealias Register = @Sendable (@escaping @Sendable () -> Void) -> Int32?
    private let token = OSAllocatedUnfairLock<Int32?>(initialState: nil)
    private let register: Register
    private let unregister: @Sendable (Int32) -> Void
    private let read: @Sendable (Int32) -> DeviceFocus?
    private let onChange = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    @MainActor private var retry = RetryDelay()

    @MainActor
    init(register: @escaping Register = DeviceFocusMonitor.subscribe,
         unregister: @escaping @Sendable (Int32) -> Void = { notify_cancel($0) },
         read: @escaping @Sendable (Int32) -> DeviceFocus? = DeviceFocus.read,
         now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.register = register
        self.unregister = unregister
        self.read = read
        poll(at: now)
    }

    private static func subscribe(_ callback: @escaping @Sendable () -> Void) -> Int32? {
        var value: Int32 = -1
        let status = notify_register_dispatch(DeviceFocus.name(uid: getuid()), &value, .global(qos: .userInteractive)) { _ in
            callback()
        }
        return status == NOTIFY_STATUS_OK && value >= 0 ? value : nil
    }

    deinit { if let value = token.withLock({ $0 }) { unregister(value) } }

    func current() -> DeviceFocus? {
        token.withLock { value in value.flatMap(read) }
    }

    func pointerIsLocal() -> Bool { current()?.pointerIsRemote == false }

    /// Reuse the status timer. Never wait for registration on an input thread.
    /// Deliver loss before reacquiring the token, even on a fast reconnect.
    @MainActor
    func poll(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard retry.canAttempt(at: now) else { return }
        // Recover a missed notification or a transient unreadable sample
        // without replacing a working subscription. The observer deduplicates.
        if current() != nil { refresh(); return }
        if let stale = token.withLock({ value in defer { value = nil }; return value }) {
            refresh()
            unregister(stale)
        }
        guard let fresh = register({ [weak self] in self?.refresh() }) else {
            retry.failed(at: now)
            return
        }
        guard read(fresh) != nil else {
            unregister(fresh)
            retry.failed(at: now)
            return
        }
        token.withLock { $0 = fresh }
        retry.reset()
        refresh()
    }

    func observe(pipeline: TouchPipeline, hover: DeviceHover? = nil,
                 onChange didChange: @escaping @Sendable (DeviceFocus.Change) -> Void) {
        let callback = Self.observer(for: pipeline, hover: hover, didChange: didChange) { [weak self] in self?.current() }
        onChange.withLock { $0 = callback }
        callback()
    }

    func refresh() { onChange.withLock { $0 }?() }

    static func observer(for pipeline: TouchPipeline, hover: DeviceHover? = nil,
                         didChange: @escaping @Sendable (DeviceFocus.Change) -> Void = { _ in },
                         read: @escaping @Sendable () -> DeviceFocus?) -> @Sendable () -> Void {
        let previous = OSAllocatedUnfairLock<DeviceFocus?>(initialState: nil)
        // Hover reads from this monitor and the monitor owns this callback.
        // Keep both consumers weak so a retired monitor releases its token.
        return { [weak pipeline, weak hover] in
            guard let pipeline else { return }
            // Read and deliver in order even if startup, wake and a notification overlap.
            previous.withLock { [hover] old in
                let state = read()
                guard state != old else { return }
                let transition = DeviceFocus.Change(previous: old, current: state)
                // Unknown ownership on either side cancels every pending action.
                let change: ShortcutSender.Invalidation
                let followsPointer = hover?.enabled == true
                if followsPointer && transition.keyboardFollowed {
                    change = .hoverTransfer
                } else if transition.keyboardFollowed && state?.pointerIsRemote == true {
                    change = .keyboardFollowedPointer
                } else if !followsPointer && old?.keyboardIsRemote == state?.keyboardIsRemote {
                    change = .pointerOnly
                } else {
                    change = .all
                }
                old = state
                pipeline.deviceFocusChanged(pointerIsRemote: state?.pointerIsRemote, invalidation: change)
                hover?.observe(state)
                didChange(transition)
            }
        }
    }
}
