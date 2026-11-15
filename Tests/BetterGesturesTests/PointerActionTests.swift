import CoreGraphics
import Testing
@testable import BetterGestures

struct PointerActionTests {
    @Test func commandClickUsesTheSamePointAndModifiersForPressAndRelease() throws {
        // A display arranged to the left of the main display has negative global X coordinates.
        let point = CGPoint(x: -682, y: 195)
        let events = try #require(ShortcutSender.commandClickEvents(at: point))
        #expect(events.map(\.type) == [.leftMouseDown, .leftMouseUp])
        for event in events {
            #expect(event.location == point)
            #expect(event.flags == .maskCommand)
            #expect(event.getIntegerValueField(.mouseEventButtonNumber) == Int64(CGMouseButton.left.rawValue))
            #expect(event.getIntegerValueField(.mouseEventClickState) == 1)
            #expect(event.getIntegerValueField(.eventSourceUserData) == ShortcutSender.commandClickEventTag)
        }
    }
}
