import CoreGraphics
import Testing
@testable import BetterGestures

struct PointerActionTests {
    @Test func commandClickHoldsCommandAcrossOneClickAtThePointer() throws {
        // A display arranged to the left of the main display has negative global X coordinates.
        let point = CGPoint(x: -682, y: 195)
        let events = try #require(ShortcutSender.commandClickEvents(at: point, heldFlags: []))
        try #require(events.map(\.type) == [.flagsChanged, .leftMouseDown, .leftMouseUp, .flagsChanged])
        #expect(events[0].getIntegerValueField(.keyboardEventKeycode) == 55)
        #expect(events[0].flags == .maskCommand)
        #expect(events[3].getIntegerValueField(.keyboardEventKeycode) == 55)
        #expect(events[3].flags.isEmpty)
        for event in events[1...2] {
            #expect(event.location == point)
            #expect(event.flags == .maskCommand)
            #expect(event.getIntegerValueField(.mouseEventButtonNumber) == Int64(CGMouseButton.left.rawValue))
            #expect(event.getIntegerValueField(.mouseEventClickState) == 1)
            #expect(event.getIntegerValueField(.eventSourceUserData) == ShortcutSender.commandClickEventTag)
        }
    }

    @Test func commandClickLeavesAnAlreadyHeldCommandKeyDown() throws {
        let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: .maskCommand))
        #expect(events.map(\.type) == [.leftMouseDown, .leftMouseUp])
        #expect(events.map(\.flags) == [.maskCommand, .maskCommand])
    }

    @Test func commandClickPreservesOtherModifiersOnTheKeyboard() throws {
        let held: CGEventFlags = [.maskShift, .maskAlphaShift]
        let events = try #require(ShortcutSender.commandClickEvents(at: .zero, heldFlags: held))
        // The action is still a Command-only click, even when Shift is held on the keyboard.
        #expect(events.map(\.flags) == [held.union(.maskCommand), .maskCommand, .maskCommand, held])
    }
}
