import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

/// The only event sinks below are counters and value arrays.
struct UniversalKeyboardTests {
    private func context() -> ActionContext {
        .init(excludedBundleIDs: [], frontmostPID: nil, requiresOriginalForeground: false, isCurrent: { true })
    }

    @Test(arguments: [UInt64(0), 1, 2, 3],
          ["cmd+w", "cmd+t", "cmd+[", "cmd+]", "focus+cmd+w", "cmd+shift+t", "focus+ctrl+opt+tab", "cmd+click"])
    func usesDeviceFocusBeforeAnyMacWindowCapture(bits: UInt64, binding: String) throws {
        let action = try GestureAction(parsing: binding)
        let local = OSAllocatedUnfairLock(initialState: [GestureAction]())
        let reports = OSAllocatedUnfairLock(initialState: [VirtualChord]())
        let targets = OSAllocatedUnfairLock(initialState: [KeyboardBridge.Target]())
        let routing = UniversalKeyboard(focus: { .init(rawValue: bits) }, send: { key, flags, _, target in
            targets.withLock { $0.append(target) }
            guard let report = VirtualChord(key: key, modifiers: flags) else { return .unsupported }
            reports.withLock { $0.append(report) }
            return .posted
        })
        let sender = routing.route(.init(prepare: { item, _, _ in
            local.withLock { $0.append(item) }
            return { .sent }
        }, invalidate: {}))
        let outcome = sender.prepare(action, context(), .now() + .seconds(1))()
        // Columns: both local, keyboard away, pointer away, both away.
        let outcomes: [GestureOutcome]
        switch action {
        case .shortcut: outcomes = [.sent, .remotePosted, .sent, .remotePosted]
        case .focusedShortcut: outcomes = [.sent, .sent, .remotePosted, .remotePosted]
        case .commandClick: outcomes = [.sent, .sent, .remoteUnsupported, .remoteUnsupported]
        }
        let expected = outcomes[Int(bits)]
        let expectedTargets: [KeyboardBridge.Target]
        switch action {
        case .shortcut: expectedTargets = [1, 3].contains(bits) ? [.keyboard] : []
        case .focusedShortcut: expectedTargets = bits == 2 ? [.handoff] : bits == 3 ? [.focused] : []
        case .commandClick: expectedTargets = []
        }
        #expect(targets.withLock { $0 } == expectedTargets)
        #expect(outcome == expected)
        #expect(local.withLock { $0 } == (expected == .sent ? [action] : []))
        #expect(reports.withLock { $0.count } == (expected == .remotePosted ? 1 : 0))
    }

    @Test func mapsNamedPhysicalPositionsAndAllModifierCombinations() throws {
        let expected: [String: UInt16] = [
            "w": 0x1a, "t": 0x17, "[": 0x2f, "]": 0x30, "tab": 0x2b, "escape": 0x29, "return": 0x28,
            "a": 4, "z": 29, "1": 30, "0": 39, "delete": 0x2a, "forwarddelete": 0x4c, "space": 0x2c,
            "f1": 0x3a, "f12": 0x45, "keycode:90": 0x6f, "keycode:76": 0x58, "keycode:89": 0x5f,
            "up": 0x52, "down": 0x51, "left": 0x50, "right": 0x4f, "keycode:93": 0x89
        ]
        for (name, target) in expected {
            let shortcut = try KeyShortcut(parsing: name)
            #expect(VirtualChord(key: shortcut.keyCode, modifiers: 0)?.usage == target)
        }
        for code in KeyShortcut.keyNames.keys {
            for mask in UInt8(0)..<32 {
                let flags = KeyShortcut.Modifiers(rawValue: mask)
                let report = try #require(VirtualChord(key: code, modifiers: UniversalKeyboard.modifiers(flags)))
                #expect(report.function == flags.contains(.function))
                #expect((report.usbModifiers & 1 != 0) == flags.contains(.control))
                #expect((report.usbModifiers & 2 != 0) == flags.contains(.shift))
                #expect((report.usbModifiers & 4 != 0) == flags.contains(.option))
                #expect((report.usbModifiers & 8 != 0) == flags.contains(.command))
            }
        }
        for unsupported: UInt16 in [55, 63, 127, 128, 256, 65535] {
            #expect(VirtualChord(key: unsupported, modifiers: 0) == nil)
        }
        #expect(VirtualChord(key: 0, modifiers: 32) == nil)
    }

    @Test(arguments: [KeyboardBridge.Result.disconnected, .targetChanged, .expired, .unsupported, .handoffFailed])
    func noLocalRetryAfterRemoteFailure(failure: KeyboardBridge.Result) {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let router = UniversalKeyboard(focus: { [.pointer, .keyboard] }, send: { _, _, _, _ in
            attempts.withLock { $0 += 1 }
            return failure
        })
        let sender = router.route(.init(prepare: { _, _, _ in
            Issue.record("An iPad action was redirected to a Mac window")
            return { .sent }
        }, invalidate: {}))
        for action in [GestureAction.shortcut(.commandW), .focusedShortcut(.commandW)] {
            let outcome = sender.prepare(action, context(), .now() + 1)()
            #expect(!outcome.sentShortcut)
        }
        #expect(attempts.withLock { $0 } == 2)
    }

    @Test func handoffFailureOrOwnershipChangeNeverPostsToMac() {
        let state = OSAllocatedUnfairLock<DeviceFocus?>(initialState: .pointer)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let sender = UniversalKeyboard(focus: { state.withLock { $0 } }, send: { _, _, _, target in
            #expect(target == .handoff)
            attempts.withLock { $0 += 1 }
            return .handoffFailed
        }).route(.init(prepare: { _, _, _ in
            Issue.record("Incorrect local close")
            return { .sent }
        }, invalidate: {}))
        let action = GestureAction.focusedShortcut(.commandW)
        for next: DeviceFocus? in [[], .keyboard, [.keyboard,.pointer], nil] {
            state.withLock { $0 = .pointer }
            let execute = sender.prepare(action, context(), .now() + 1)
            state.withLock { $0 = next }
            #expect(execute() == .cancelled)
        }
        state.withLock { $0 = .pointer }
        #expect(sender.prepare(action, context(), .now() - .seconds(1))() == .timedOut)
        let old = ActionContext(excludedBundleIDs: [], frontmostPID: nil, requiresOriginalForeground: false,
                                recognizedAt: .now() - .seconds(1), isCurrent: { true })
        #expect(sender.prepare(action, old, .distantFuture)() == .timedOut)
        #expect(sender.prepare(action, context(), .now() + 1)() == .remoteHandoffFailed)
        #expect(attempts.withLock { $0 } == 1)
    }

    @Test func expectedKeyboardTransferCompletesItsGestureOnce() throws {
        let focus = OSAllocatedUnfairLock<DeviceFocus?>(initialState: .pointer)
        let read: @Sendable () -> DeviceFocus? = { focus.withLock { $0 } }
        let notify = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let calls = OSAllocatedUnfairLock(initialState: [KeyboardBridge.Target]())
        let sender = UniversalKeyboard(focus: read, send: { _, _, _, target in
            calls.withLock { $0.append(target) }
            if target == .handoff {
                focus.withLock { $0 = [.keyboard, .pointer] }
                notify.withLock { $0 }?()
            }
            return .posted
        }).route(.init(prepare: { _, _, _ in
            Issue.record("Unexpected Mac capture"); return { .sent }
        }, invalidate: {}))
        let pipeline = TouchPipeline(sender: sender, hardwareButtonDown: { _ in false })
        let done = DispatchSemaphore(value: 0)
        let outcomes = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
        pipeline.setEventHandler { event in
            outcomes.withLock { $0.append(event.outcome) }
            if event.outcome != .pending { done.signal() }
        }
        let observe = DeviceFocusMonitor.observer(for: pipeline, read: read)
        notify.withLock { $0 = observe }
        observe()
        let capture = try prepareTipTap(pipeline, action: .focusedShortcut(.commandW))
        capture()
        try #require(done.wait(timeout: .now() + 2) == .success)
        #expect(outcomes.withLock { $0 } == [.pending, .remotePosted])
        #expect(sender.prepare(.focusedShortcut(.commandW), context(), .now() + 1)() == .remotePosted)
        #expect(calls.withLock { $0 } == [.handoff, .focused])
    }

    @Test func aDeviceChangeDiscardsPreparedRemoteKeys() {
        let focus = OSAllocatedUnfairLock<DeviceFocus?>(initialState: [.pointer, .keyboard])
        let router = UniversalKeyboard(focus: { focus.withLock { $0 } }, send: { _, _, _, _ in
            Issue.record("Stale remote key"); return .posted
        })
        let sender = router.route(.init(prepare: { _, _, _ in
            Issue.record("Accidental Mac input"); return { .sent }
        }, invalidate: {}))
        let execute = sender.prepare(.shortcut(.commandW), context(), .distantFuture)
        focus.withLock { $0 = [] }
        #expect(execute() == .cancelled)
        focus.withLock { $0 = nil }
        #expect(sender.prepare(.focusedShortcut(.commandW), context(), .distantFuture)() == .deviceUnknown)
    }

    @Test func onlyFocusedRemoteKeysRequireThePointerToStayRemote() {
        let focus = OSAllocatedUnfairLock<DeviceFocus?>(initialState: [.keyboard, .pointer])
        let posts = OSAllocatedUnfairLock(initialState: 0)
        let router = UniversalKeyboard(focus: { focus.withLock { $0 } }, send: { _, _, _, _ in
            posts.withLock { $0 += 1 }
            return .posted
        })
        let sender = router.route(.init(prepare: { _, _, _ in
            Issue.record("Unexpected local delivery"); return { .sent }
        }, invalidate: {}))
        let direct = sender.prepare(.shortcut(.commandW), context(), .distantFuture)
        let focused = sender.prepare(.focusedShortcut(.commandW), context(), .distantFuture)
        focus.withLock { $0 = .keyboard }
        #expect(direct() == .remotePosted)
        #expect(focused() == .cancelled)
        #expect(posts.withLock { $0 } == 1)
    }

    private func prepareTipTap(_ pipeline: TouchPipeline, action: GestureAction) throws -> TouchPipeline.Work {
        pipeline.apply(.init(enabled: true, bindings: [.twoAnchorTipTapLeft: action],
                             optimizeThreeFingerDrag: true, nativeThreeFingerDragEnabled: true))
        let anchors = [TouchPoint(id: 1, phase: .touching, x: 0.4, y: 0.5),
                       TouchPoint(id: 2, phase: .touching, x: 0.5, y: 0.5)]
        let tap = TouchPoint(id: 3, phase: .touching, x: 0.2, y: 0.5)
        pipeline.handle(.init(timestamp: 1, touches: anchors))
        pipeline.handle(.init(timestamp: 1.3, touches: anchors + [tap]))
        return try #require(pipeline.prepare(.init(timestamp: 1.35, touches: anchors)))
    }

    @Test(arguments: [
        ("cmd+w", 2, [2], GestureOutcome.sent),
        ("cmd+w", 0, [2], .sent), ("cmd+t", 2, [0], .sent),
        ("cmd+w", 0, [2, 0], .sent),
        ("cmd+w", 3, [1], .remotePosted), ("cmd+w", 1, [3], .remotePosted),
        ("cmd+w", 2, [3], .cancelled), ("cmd+w", 3, [2], .cancelled),
        ("cmd+w", 2, [3, 2], .cancelled), ("cmd+w", 2, [nil, 2], .cancelled),
        ("focus+cmd+w", 0, [2], .cancelled), ("focus+cmd+w", 2, [2], .remotePosted),
        ("focus+cmd+w", 2, [3], .cancelled), ("focus+cmd+w", 3, [1, 3], .cancelled), ("cmd+click", 0, [2], .cancelled)
    ] as [(String, UInt64, [UInt64?], GestureOutcome)])
    func deliveryBetweenRecognitionAndCapture(binding: String, before: UInt64, changes: [UInt64?],
                                             expected: GestureOutcome) throws {
        let focus = OSAllocatedUnfairLock<DeviceFocus?>(initialState: DeviceFocus(rawValue: before))
        let read: @Sendable () -> DeviceFocus? = { focus.withLock { $0 } }
        let local = OSAllocatedUnfairLock(initialState: [GestureAction]())
        let remote = OSAllocatedUnfairLock(initialState: 0)
        let sender = UniversalKeyboard(focus: read, send: { _, _, _, _ in
            remote.withLock { $0 += 1 }
            return .posted
        }).route(.init(prepare: { item, _, _ in
            return { local.withLock { $0.append(item) }; return .sent }
        }, invalidate: {}))
        let pipeline = TouchPipeline(sender: sender, hardwareButtonDown: { _ in false })
        let finished = DispatchSemaphore(value: 0)
        let outcomes = OSAllocatedUnfairLock(initialState: [GestureOutcome]())
        pipeline.setEventHandler { event in
            outcomes.withLock { $0.append(event.outcome) }
            if event.outcome != .pending { finished.signal() }
        }
        let observe = DeviceFocusMonitor.observer(for: pipeline, read: read)
        observe()
        let action = try GestureAction(parsing: binding)
        let capture = try prepareTipTap(pipeline, action: action)
        for changed in changes {
            focus.withLock { $0 = changed.map(DeviceFocus.init(rawValue:)) }
            observe()
        }
        capture()
        try #require(finished.wait(timeout: .now() + 2) == .success)
        #expect(outcomes.withLock { $0 } == [.pending, expected])
        #expect(local.withLock { $0 } == (expected == .sent ? [action] : []))
        #expect(remote.withLock { $0 } == (expected == .remotePosted ? 1 : 0))
    }

    @Test(arguments: ["cmd+w", "focus+cmd+w", "cmd+opt+shift+f7", "ctrl+fn+left", "keycode:89"])
    func realTipTapUsesTheConfiguredChord(binding: String) throws {
        let action = try GestureAction(parsing: binding)
        let completed = DispatchSemaphore(value: 0)
        let reports = OSAllocatedUnfairLock(initialState: [VirtualChord]())
        let events = OSAllocatedUnfairLock(initialState: [GestureEvent]())
        let router = UniversalKeyboard(focus: { [.keyboard, .pointer] }, send: { code, flags, _, _ in
            guard let chord = VirtualChord(key: code, modifiers: flags) else { return .unsupported }
            reports.withLock { $0.append(chord) }
            return .posted
        })
        let sender = router.route(.init(prepare: { _, _, _ in
            Issue.record("Unexpected Mac capture"); return { .sent }
        }, invalidate: {}))
        let pipeline = TouchPipeline(sender: sender, hardwareButtonDown: { _ in false })
        pipeline.setEventHandler { event in
            events.withLock { $0.append(event) }
            if event.outcome != .pending { completed.signal() }
        }
        let observe = DeviceFocusMonitor.observer(for: pipeline) { [.keyboard, .pointer] }
        observe()
        let capture = try prepareTipTap(pipeline, action: action)
        capture()
        try #require(completed.wait(timeout: .now() + 2) == .success)
        let chord = try KeyShortcut(parsing: binding.replacingOccurrences(of: "focus+", with: ""))
        let expected = try #require(VirtualChord(key: chord.keyCode, modifiers: UniversalKeyboard.modifiers(chord.modifiers)))
        #expect(reports.withLock { $0 } == [expected])
        #expect(events.withLock { $0.map(\.outcome) } == [.pending, .remotePosted])
        #expect(events.withLock { $0.filter(\.requestsHapticFeedback).count } == 1)
    }
}
