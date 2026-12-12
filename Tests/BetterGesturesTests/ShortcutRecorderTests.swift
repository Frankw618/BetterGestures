import AppKit
import GestureCore
import Testing
@testable import BetterGestures

@MainActor
struct ShortcutRecorderTests {
    @MainActor private final class Monitor {
        var window: Int? = 7
        var handler: ShortcutRecorder.EventHandler?
        var installed = 0
        var removed = 0

        func recorder() -> ShortcutRecorder {
            ShortcutRecorder(keyWindow: { self.window }, installMonitor: {
                #expect(self.handler == nil)
                self.handler = $0
                self.installed += 1
                return self.installed
            }, removeMonitor: { _ in
                self.handler = nil
                self.removed += 1
            })
        }
    }

    private func event(_ code: UInt16, flags: NSEvent.ModifierFlags = [], window: Int = 7,
                       type: NSEvent.EventType = .keyDown, repeating: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                                     windowNumber: window, context: nil, characters: "", charactersIgnoringModifiers: "",
                                     isARepeat: repeating, keyCode: code))
    }

    @Test func aKeyHeldBeforeRecordingCannotBecomeANewBinding() throws {
        let monitor = Monitor()
        let recorder = monitor.recorder()
        var keys: [KeyShortcut] = []
        recorder.start(for: .threeFingerTap) { keys.append($0) }
        let handle = try #require(monitor.handler)
        #expect(handle(try event(49, repeating: true)) == nil)
        #expect(keys.isEmpty && recorder.gesture == .threeFingerTap)
        #expect(handle(try event(17, flags: .command)) == nil)
        #expect(keys == [KeyShortcut(modifiers: .command, keyCode: 17)])
        #expect(monitor.removed == 1 && monitor.handler == nil)
    }

    @Test func releasingTheRecorderRemovesTheMonitorEvenIfTheRowDidNotDisappear() {
        let monitor = Monitor()
        weak var released: ShortcutRecorder?
        do {
            let recorder = monitor.recorder()
            released = recorder
            recorder.start(for: .threeFingerTap) { _ in Issue.record("No shortcut entered") }
            #expect(monitor.installed == 1)
        }
        #expect(released == nil)
        #expect(monitor.handler == nil && monitor.removed == 1)
    }

    @Test func switchingRowsCommitsOnlyToTheCurrentRow() throws {
        let monitor = Monitor()
        let recorder = monitor.recorder()
        var results: [KeyShortcut] = []
        recorder.start(for: .threeFingerTap) { _ in Issue.record("The previous row received a shortcut") }
        let stale = try #require(monitor.handler)
        recorder.start(for: .fourFingerTap) { results.append($0) }
        recorder.cancel(for: .threeFingerTap) // a previously visible row disappears
        let physical = try event(13, flags: .command)
        #expect(stale(physical) != nil)
        let active = try #require(monitor.handler)
        #expect(active(try event(55, flags: .command, type: .flagsChanged)) != nil)
        #expect(recorder.heldModifiers == .command)
        #expect(active(physical) == nil)
        #expect(results == [KeyShortcut(modifiers: .command, keyCode: 13)])
        #expect(recorder.gesture == nil && monitor.handler == nil)
        #expect(monitor.installed == 2 && monitor.removed == 2)
    }

    @Test func clickingOutsideTheFieldDisarmsBeforeTheNextKeyAndBothClicksReachTheirControls() throws {
        let monitor = Monitor()
        let recorder = monitor.recorder()
        recorder.start(for: .threeFingerTap, containsClick: { $0.x <= 30 }) { _ in Issue.record("Click-away stored a key") }
        let handler = try #require(monitor.handler)
        for (x, expected) in [(10, true), (50, false)] {
            let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: x, y: 10),
                                                        modifierFlags: [], timestamp: 0, windowNumber: 7,
                                                        context: nil, eventNumber: x, clickCount: 1, pressure: 1))
            #expect(handler(click) === click)
            #expect((recorder.gesture == .threeFingerTap) == expected)
        }
        #expect(handler(try event(53)) != nil)
        #expect(monitor.removed == 1 && monitor.handler == nil)
    }

    @Test func losingTheWindowOrLeavingThePaneCancelsWithoutSwallowingTheNextKey() throws {
        let monitor = Monitor()
        let recorder = monitor.recorder()
        recorder.start(for: .threeFingerTap) { _ in Issue.record("Inactive window received a shortcut") }
        let capture = try #require(monitor.handler)
        monitor.window = 8
        #expect(capture(try event(13, flags: .command, window: 8)) != nil)
        #expect(recorder.gesture == nil)
        recorder.start(for: .fourFingerTap) { _ in Issue.record("Hidden pane received a shortcut") }
        let hidden = try #require(monitor.handler)
        recorder.cancel()
        #expect(hidden(try event(13, window: 8)) != nil)
        var saved: KeyShortcut?
        recorder.start(for: .fiveFingerTap) { saved = $0 }
        let escape = try #require(monitor.handler)
        #expect(escape(try event(53, window: 8)) == nil)
        #expect(saved == KeyShortcut(modifiers: [], keyCode: 53))
        #expect(recorder.gesture == nil && monitor.handler == nil)
    }
}
