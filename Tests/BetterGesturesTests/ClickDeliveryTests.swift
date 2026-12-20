
import CoreGraphics
import IOKit.hidsystem
import Testing
@testable import BetterGestures

/// Simulated session and HID state. No event is sent to a real tap.
struct ClickDeliveryTests {
    typealias State = ShortcutRoutingPlatform.ClickState

    private func deliver(middle: Bool = false, before: State, after: State,
                         allocate: Bool = true) throws -> [CGEvent] {
        let position = CGPoint(x: 40, y: 25)
        let button: CGMouseButton = middle ? .center : .left
        let types: [CGEventType] = middle ? [.otherMouseDown, .otherMouseUp] : [.leftMouseDown, .leftMouseUp]
        let edges = try types.map { type in
            let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type,
                                            mouseCursorPosition: position, mouseButton: button))
            event.flags = middle ? [] : .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: CommandClickSender.eventTag)
            return event
        }
        var sent = [CGEvent]()
        let result = ShortcutRoutingPlatform.deliverClick(edges[0], edges[1], read: {
            sent.isEmpty ? before : after
        }, makeMotion: {
            allocate ? CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                               mouseCursorPosition: position, mouseButton: .left) : nil
        }, currentPoint: { CGPoint(x: -110, y: 85) }, post: { sent.append($0) })
        #expect(result == allocate)
        if allocate {
            #expect(sent.prefix(2).map(\.type) == types)
            #expect(sent.prefix(2).allSatisfy { $0.flags == (middle ? [] : .maskCommand) && $0.location == position })
            #expect(sent.allSatisfy { ShortcutRoutingPlatform.deliveryTap(for: $0) == .cgSessionEventTap })
        }
        return sent
    }

    @Test func onlyTheButtonPairSharesTheTemporaryCommandFlag() throws {
        let idle = State(session: [], hardware: [], changes: 0)
        let sent = try deliver(before: idle, after: .init(session: .maskCommand, hardware: [], changes: 0))
        try #require(sent.map(\.type) == [.leftMouseDown, .leftMouseUp, .mouseMoved])
        let motion = sent[2]
        #expect(motion.flags.isEmpty)
        #expect(motion.location == CGPoint(x: -110, y: 85))
        #expect(ShortcutRoutingPlatform.isModifierRestore(motion))
        motion.setIntegerValueField(.mouseEventDeltaX, value: 1)
        #expect(!ShortcutRoutingPlatform.isModifierRestore(motion))
        #expect(ShortcutRoutingPlatform.deliveryTap(for: motion) == .cghidEventTap)
        let untagged = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                            mouseCursorPosition: motion.location, mouseButton: .left))
        #expect(!ShortcutRoutingPlatform.isModifierRestore(untagged))
        #expect(ShortcutRoutingPlatform.deliveryTap(for: untagged) == .cghidEventTap)
    }

    @Test(arguments: [true, false])
    func physicalAndRemappedModifiersSurviveTheClick(middle: Bool) throws {
        let right = CGEventFlags(rawValue: UInt64(NX_DEVICERCMDKEYMASK))
        let held: CGEventFlags = [.maskCommand, right]
        let before = State(session: held, hardware: held, changes: 4)
        let seen = middle ? CGEventFlags() : .maskCommand
        let result = try deliver(middle: middle, before: before, after: .init(session: seen, hardware: held, changes: 4))
        #expect(result.count == 3 && result.last?.flags == held)
        let remapped = try deliver(middle: middle, before: .init(session: .maskAlternate, hardware: [], changes: 2),
                                   after: .init(session: seen, hardware: [], changes: 2))
        #expect(remapped.count == 3 && remapped.last?.flags == .maskAlternate)
    }

    @Test func laterHardwareOrSessionInputWins() throws {
        let idle = State(session: [], hardware: [], changes: 7)
        let pressed = try deliver(before: idle, after: .init(session: .maskCommand, hardware: .maskShift, changes: 8))
        #expect(pressed.last?.flags == .maskShift)
        let released = try deliver(before: .init(session: .maskCommand, hardware: .maskCommand, changes: 6), after: idle)
        #expect(released.last?.flags.isEmpty == true)
        let virtual = try deliver(before: idle, after: .init(session: .maskControl, hardware: [], changes: 8))
        #expect(virtual.last?.flags == .maskControl)
    }

    @Test func noExtraEventForAnUnmodifiedMiddleClick() throws {
        let idle = State(session: [], hardware: [], changes: 0)
        let sent = try deliver(middle: true, before: idle, after: idle)
        #expect(sent.map(\.type) == [.otherMouseDown, .otherMouseUp])
    }

    @Test func missingMotionAllocationNeverSendsAPartialClick() throws {
        let idle = State(session: [], hardware: [], changes: 0)
        #expect(try deliver(before: idle, after: idle, allocate: false).isEmpty)
    }
}
