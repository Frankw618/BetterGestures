import CoreGraphics
import Testing
@testable import BetterGestures

struct InputFilterTests {
    private func makeFilter() -> InputFilter {
        let filter = InputFilter(fingerState: { .init(counts: [1: 3]) }, onClick: { true })
        filter.setOptions(.init(captureClicks: true))
        return filter
    }

    @Test func overlappingCapturedButtonsOwnTheirDragsAndReleases() throws {
        let filter = makeFilter()
        let event = try #require(CGEvent(source: nil))
        let sequence: [CGEventType] = [.leftMouseDown, .rightMouseDown, .leftMouseDragged,
                                       .leftMouseUp, .rightMouseDragged, .rightMouseUp]
        #expect(sequence.map { filter.shouldDrop($0, event) } == Array(repeating: true, count: sequence.count))
        #expect(!filter.shouldDrop(.leftMouseUp, event))
        #expect(!filter.shouldDrop(.rightMouseUp, event))
    }

    @Test func ordinaryOrGeneratedClickDoesNotClearOtherButton() throws {
        let filter = makeFilter()
        let event = try #require(CGEvent(source: nil))
        #expect(filter.shouldDrop(.rightMouseDown, event))
        filter.setOptions(.init())
        #expect(!filter.shouldDrop(.leftMouseDown, event))
        #expect(!filter.shouldDrop(.leftMouseUp, event))
        filter.setOptions(.init(captureClicks: true))
        let source = try #require(CGEventSource(stateID: .privateState))
        let generated = try #require(CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                             mouseCursorPosition: .zero, mouseButton: .left))
        generated.setIntegerValueField(.eventSourceUserData, value: ShortcutSender.commandClickEventTag)
        #expect(!filter.shouldDrop(.leftMouseDown, generated))
        #expect(!filter.shouldDrop(.leftMouseUp, generated))
        #expect(filter.shouldDrop(.rightMouseUp, event))
    }

    @Test func disabledTapForgetsBothCapturedButtons() throws {
        let filter = makeFilter()
        let event = try #require(CGEvent(source: nil))
        #expect(filter.shouldDrop(.rightMouseDown, event))
        #expect(filter.shouldDrop(.leftMouseDown, event))
        #expect(!filter.shouldDrop(.tapDisabledByTimeout, event))
        #expect(!filter.shouldDrop(.rightMouseUp, event))
        #expect(!filter.shouldDrop(.leftMouseUp, event))
    }
}
