import AppKit
import Testing
import WindowFocusKit
import os
@testable import BetterGestures

struct WebsiteClickTests {
    @Test(arguments: [
        "https://bilibili.com", "https://www.bilibili.com/video/example", "https://live.bilibili.com/",
        "https://SPACE.BILIBILI.COM:443/test?q=other", "http://m.bilibili.com./"
    ])
    func matchesSiteAndSubdomains(_ address: String) throws {
        #expect(WebsiteClick.usesMiddleButton(try #require(URL(string: address))))
    }

    @Test(arguments: [
        "https://bilibili.com.example.org", "https://notbilibili.com/", "https://example.org/?next=bilibili.com",
        "https://bilibili.com@example.org", "https://example.org@www.bilibili.com", "file://bilibili.com/",
        "chrome-extension://www.bilibili.com/", "https://b23.tv/test", "about:blank", "https://bilibili.com../"
    ])
    func unrelatedAndAmbiguousOriginsKeepCommandClick(_ address: String) throws {
        #expect(!WebsiteClick.usesMiddleButton(try #require(URL(string: address))))
    }

    private struct Edge: Sendable {
        let type: CGEventType
        let button: Int64
        let flags: CGEventFlags
        let tag: Int64
        let point: CGPoint
        let tap: CGEventTapLocation
    }

    private func deliver(_ readings: [String?], cancelAfterDown: Bool = false,
                         secondWindow: CGWindowID = 22, excluded: Bool = false) -> (GestureOutcome, [Edge]) {
        let point = CGPoint(x: -100, y: 80)
        let window = WindowIdentity(id: 22, pid: 20)
        let samples = OSAllocatedUnfairLock(initialState: readings)
        let captures = OSAllocatedUnfairLock(initialState: 0)
        let output = OSAllocatedUnfairLock(initialState: [Edge]())
        let active = OSAllocatedUnfairLock(initialState: true)
        let context = ActionContext(excludedBundleIDs: excluded ? ["blocked"] : [],
                                    frontmostPID: 10, requiresOriginalForeground: true,
                                    isCurrent: { active.withLock { $0 } })
        let sender = CommandClickSender(
            stack: { _ in [window] },
            capture: { _, _ in {
                let id = captures.withLock { count in count += 1; return count == 1 ? window.id : secondWindow }
                return .init(window: id, foregroundPID: 10, foregroundBundleID: excluded ? "blocked" : "foreground")
            } },
            trusted: { true }, foreground: { (10, "foreground") },
            inputStamp: { .init(leftDown: 0, rightDown: 0, otherDown: 0, keyDown: 0) },
            website: { hit, target, _ in
                #expect(hit == point)
                #expect(target == window)
                return samples.withLock { remaining in
                    guard !remaining.isEmpty else { Issue.record("Unexpected website read"); return .targetChanged }
                    guard let address = remaining.removeFirst(), let url = URL(string: address) else { return .unavailable() }
                    return .page(url)
                }
            }, waitForWebsite: {}, postPair: { down, up in
                for event in [down, up] {
                    let edge = Edge(type: event.type, button: event.getIntegerValueField(.mouseEventButtonNumber),
                                    flags: event.flags, tag: event.getIntegerValueField(.eventSourceUserData),
                                    point: event.location, tap: ShortcutRoutingPlatform.deliveryTap(for: event))
                    output.withLock { $0.append(edge) }
                    if cancelAfterDown { active.withLock { $0 = false } }
                }
                return true
            })
        let result = sender.prepare(point: { point }, check: .init(context, .now() + .seconds(1)))()
        return (result, output.withLock { $0 })
    }

    @Test(arguments: [true, false])
    func originalHitOwnsOneCompleteUnmodifiedMiddlePair(_ cancel: Bool) {
        let url = "https://www.bilibili.com/video/example"
        let (result, edges) = deliver([url, url], cancelAfterDown: cancel)
        #expect(result == .sent)
        #expect(edges.map(\.type) == [.otherMouseDown, .otherMouseUp])
        for edge in edges {
            #expect(edge.button == Int64(CGMouseButton.center.rawValue))
            #expect(edge.flags.isEmpty)
            #expect(edge.tap == .cgSessionEventTap)
            #expect(edge.tag == CommandClickSender.eventTag)
            #expect(edge.point == CGPoint(x: -100, y: 80))
        }
    }

    @Test func confirmedNonmatchingPagesKeepTheOldAction() {
        for url in ["https://example.org", "https://bilibili.com.example.org"] {
            let (result, edges) = deliver([url])
            #expect(result == .sent)
            #expect(edges.map(\.type) == [.leftMouseDown, .leftMouseUp])
            #expect(edges.allSatisfy { $0.flags == .maskCommand && $0.button == 0 && $0.tap == .cgSessionEventTap })
        }
    }

    @Test func unreadableFirstSampleDoesNotFallBackToCommandClick() {
        let video = "https://www.bilibili.com/video/example"
        let recovered = deliver([nil, video, video])
        #expect(recovered.0 == .sent)
        #expect(recovered.1.map(\.type) == [.otherMouseDown, .otherMouseUp])
        let unreadable = deliver([nil, nil])
        #expect(unreadable.0 == .targetUnavailable)
        #expect(unreadable.1.isEmpty)
        let regular = deliver([nil, "https://example.org"])
        #expect(regular.0 == .sent)
        #expect(regular.1.map(\.type) == [.leftMouseDown, .leftMouseUp])
    }

    @Test func ancestryErrorsAreNotProofOfBrowserControls() throws {
        let video = try #require(URL(string: "https://www.bilibili.com/video/ex"))
        for url: URL? in [nil, video] {
            #expect(WebsiteClick.classify(url: url) { WebAreaSearch.Hit<Int>.browserControl } == .ordinary)
            #expect(WebsiteClick.classify(url: url) { WebAreaSearch.Hit<Int>.unavailable(.noValue) }
                == .unavailable(knownPage: url))
        }
        #expect(WebsiteClick.classify(url: nil) { .webArea(32) } == .unavailable())
        #expect(WebsiteClick.classify(url: video) { .webArea(32) } == .page(video))
        let ordinary = try #require(URL(string: "https://example.org/"))
        let result = WebsiteClick.classify(url: ordinary) { () -> WebAreaSearch.Hit<Int> in
            Issue.record("A nonmatching URL does not need an ancestor walk")
            return .unavailable(.timedOut)
        }
        #expect(result == .page(ordinary))
    }

    @Test func oneRetryIsSharedWithConfirmation() {
        let first = "https://www.bilibili.com/video/A"
        let verified = deliver([first, nil, first])
        #expect(verified.0 == .sent)
        #expect(verified.1.map(\.type) == [.otherMouseDown, .otherMouseUp])
        #expect(deliver([nil, first, nil]).1.isEmpty)
        #expect(deliver([first, nil, first + "B"]).1.isEmpty)
    }

    @Test(arguments: ["cancel", "device", "permission", "key", "mouse", "duringLookup", "page", "changed"])
    func recoveryRevalidatesUserInputAndPage(_ reason: String) throws {
        let url = try #require(URL(string: "https://www.bilibili.com/video/A"))
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let waited = OSAllocatedUnfairLock(initialState: false)
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 10, requiresOriginalForeground: true,
                                    canCommandClick: { reason != "device" || !waited.withLock { $0 } },
                                    isCurrent: { reason != "cancel" || !waited.withLock { $0 } })
        let sender = CommandClickSender(
            stack: { _ in [.init(id: 22, pid: 20)] },
            capture: { _, _ in { .init(window: 22, foregroundPID: 10, foregroundBundleID: "test") } },
            trusted: { reason != "permission" || !waited.withLock { $0 } }, foreground: { (10, "test") },
            inputStamp: {
                let interrupted = waited.withLock { $0 }
                let late = reason == "duringLookup" && reads.withLock { $0 >= 2 }
                return .init(leftDown: reason == "mouse" && interrupted ? 1 : 0, rightDown: 0, otherDown: 0,
                             keyDown: (reason == "key" && interrupted) || late ? 1 : 0)
            },
            website: { _, _, _ in
                let n = reads.withLock { $0 += 1; return $0 }
                if reason == "changed" { return .targetChanged }
                if n == 1 { return .unavailable(knownPage: url) }
                return reason == "page" ? .ordinary : .page(url)
            },
            waitForWebsite: { waited.withLock { $0 = true } },
            postPair: { _, _ in Issue.record("Issued stale click after \(reason)"); return false })
        let result = sender.prepare(point: { .zero }, check: .init(context, .now() + .seconds(1)))()
        #expect(result != .sent)
        #expect(waited.withLock { $0 } == (reason != "changed"))
        #expect(reads.withLock { $0 } <= 3)
    }

    @Test func recoveryStillNeedsACurrentWindowAndTheSameVerifiedPage() {
        let video = "https://www.bilibili.com/video/example"
        for changed in [nil, "https://example.org", video + "2"] {
            let (result, edges) = deliver([nil, video, changed])
            #expect(result != .sent)
            #expect(edges.isEmpty)
        }
        let otherWindow = deliver([nil, video, video], secondWindow: 23)
        #expect(otherWindow.0 == .targetChanged && otherWindow.1.isEmpty)
    }

    @Test func sessionDeliveryRequiresBothTheTagAndTheExactButton() throws {
        for type: CGEventType in [.leftMouseDown, .leftMouseUp] {
            let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type,
                                             mouseCursorPosition: .zero, mouseButton: .left))
            event.flags = .maskCommand
            #expect(ShortcutRoutingPlatform.deliveryTap(for: event) == .cghidEventTap)
            event.setIntegerValueField(.eventSourceUserData, value: CommandClickSender.eventTag)
            #expect(ShortcutRoutingPlatform.deliveryTap(for: event) == .cgSessionEventTap)
            event.flags = []
            #expect(ShortcutRoutingPlatform.deliveryTap(for: event) == .cghidEventTap)
            event.flags = .maskCommand
            event.setIntegerValueField(.mouseEventButtonNumber, value: 2)
            #expect(ShortcutRoutingPlatform.deliveryTap(for: event) == .cghidEventTap)
        }
    }

    @Test func onlyWellFormedTaggedMiddleEventsUseSessionDelivery() throws {
        for type: CGEventType in [.otherMouseDown, .otherMouseUp] {
            let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type,
                                             mouseCursorPosition: .zero, mouseButton: .center))
            event.flags = []
            #expect(ShortcutRoutingPlatform.deliveryTap(for: event) == .cghidEventTap)
            event.setIntegerValueField(.eventSourceUserData, value: CommandClickSender.eventTag)
            #expect(ShortcutRoutingPlatform.deliveryTap(for: event) == .cgSessionEventTap)
            event.flags = .maskCommand
            #expect(ShortcutRoutingPlatform.deliveryTap(for: event) == .cghidEventTap)
            event.flags = []
            event.setIntegerValueField(.mouseEventButtonNumber, value: 3)
            #expect(ShortcutRoutingPlatform.deliveryTap(for: event) == .cghidEventTap)
        }
    }

    @Test func aStaleMiddleClickCannotFallBackOrLeakIntoAnotherWindow() {
        let first = "https://www.bilibili.com/video/A"
        for other: String? in [nil, "https://example.org/", "https://www.bilibili.com/video/B"] {
            let (result, edges) = deliver(other == nil ? [first, nil, nil] : [first, other])
            #expect(result == .targetChanged)
            #expect(edges.isEmpty)
        }
        #expect(deliver([first, first], secondWindow: 23).1.isEmpty)
        #expect(deliver([], excluded: true).1.isEmpty)
    }
}
