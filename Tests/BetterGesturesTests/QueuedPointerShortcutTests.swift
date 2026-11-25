import CoreGraphics
import Dispatch
import Foundation
import Testing
import os
@testable import BetterGestures

struct QueuedPointerShortcutTests {
    typealias Window = PendingWindowShortcut.Window

    // Overlapping windows in a single application. A PID alone cannot distinguish them.
    let a = Window(id: 20, pid: 123)
    let b = Window(id: 21, pid: 123)
    let overlay = Window(id: 30, pid: 456)

    @Test func mouseHitMustMatchOriginalStackThroughTheBackgroundWindow() {
        let target = PointerClickTarget(window: a.id, foregroundPID: overlay.pid, foregroundBundleID: "test.front")
        #expect(target.matchesStack([overlay, a, b], [overlay, a]))
        #expect(!target.matchesStack([overlay, a], [a]))
        #expect(!target.matchesStack([overlay, a], nil))
        #expect(target != PointerClickTarget(window: b.id, foregroundPID: overlay.pid, foregroundBundleID: "test.front"))
        #expect(target != PointerClickTarget(window: a.id, foregroundPID: a.pid, foregroundBundleID: "test.other"))
    }

    @Test func desktopOrUnlistedMouseTargetRequiresAnUnchangedStack() {
        for id: CGWindowID? in [nil, 1234] {
            let target = PointerClickTarget(window: id, foregroundPID: a.pid, foregroundBundleID: nil)
            #expect(target.matchesStack([], []))
            #expect(target.matchesStack([a, b], [a, b]))
            #expect(!target.matchesStack([a, b], [a]))
            #expect(!target.matchesStack([], nil))
        }
    }

    @Test func listedMouseTargetRequiresAnIdentifiableOwnerWhenExclusionsAreActive() {
        let excluded: Set<String> = ["excluded.app"]
        let unidentified = ShortcutSender.windowOwnerDenial(a, excluded: excluded) { pid in
            #expect(pid == a.pid)
            return nil
        }
        #expect(unidentified == .targetUnavailable)
        #expect(ShortcutSender.windowOwnerDenial(a, excluded: excluded) { _ in "excluded.app" } == .excludedApplication)
        #expect(ShortcutSender.windowOwnerDenial(a, excluded: excluded) { _ in "allowed.app" } == nil)
        let unexpectedLookup: (pid_t) -> String? = { _ in Issue.record("No owner lookup was needed"); return nil }
        #expect(ShortcutSender.windowOwnerDenial(nil, excluded: excluded, bundleID: unexpectedLookup) == nil)
        #expect(ShortcutSender.windowOwnerDenial(a, excluded: [], bundleID: unexpectedLookup) == nil)
    }

    @Test func captureRunsExactlyOneAppKitHitAndFreezesTheOriginalPoint() async throws {
        let point = CGPoint(x: 150, y: 125)
        let counts = OSAllocatedUnfairLock(initialState: (hits: 0, stacks: 0))
        let target = a
        let capture = PendingWindowShortcut.captureTarget(at: point, original: [target], until: .now() + .seconds(2),
            hit: { actual in
                #expect(actual == point)
                counts.withLock { $0.hits += 1 }
                return target.id
            }, stack: { actual in
                #expect(actual == point)
                counts.withLock { $0.stacks += 1 }
                return [target]
            })
        let result = await Task.detached { capture() }.value
        #expect(result == .success(target))
        let (hits, stacks) = counts.withLock { $0 }
        #expect(hits == 1 && stacks == 1)
    }

    @Test func anOffscreenMissingOrReassignedWindowCannotBeRaised() {
        func record(_ window: Window, visible: Bool?) -> NSDictionary {
            var fields: [String: Any] = [kCGWindowNumber as String: window.id, kCGWindowOwnerPID as String: window.pid]
            fields[kCGWindowIsOnscreen as String] = visible
            return fields as NSDictionary
        }
        for records: [NSDictionary]? in [nil, [], [record(b, visible: true)], [record(a, visible: false)],
                                         [record(a, visible: nil)], [record(.init(id: a.id, pid: 777), visible: true)]] {
            let visible = a.isOnScreen { originalID in
                #expect(originalID == a.id)
                return records
            }
            #expect(!visible)
        }
        #expect(a.isOnScreen { _ in [record(a, visible: true)] })
    }

    @Test func aNewlyExposedSiblingCannotInheritTheGestureBeforeAppKitRuns() {
        let result = PendingWindowShortcut.frozenTarget(original: [a, b], hit: b.id, current: [b])
        #expect(result == .failure(.changed))
    }

    @Test func onlyTheStackThroughTheMouseReceivingWindowMattersDuringCapture() {
        let stack = [overlay, a, b]
        #expect(PendingWindowShortcut.frozenTarget(original: stack, hit: a.id, current: [overlay, a]) == .success(a))
        #expect(PendingWindowShortcut.frozenTarget(original: stack, hit: a.id, current: [a, b]) == .failure(.changed))
        let replacement = Window(id: a.id, pid: 777)
        #expect(PendingWindowShortcut.frozenTarget(original: stack, hit: a.id, current: [overlay, replacement, b])
                == .failure(.changed))
    }

    @Test func aMissingInteractiveHitOrUnreadableStackCannotCreateATarget() {
        #expect(PendingWindowShortcut.frozenTarget(original: [a], hit: nil, current: [a]) == .failure(.unavailable))
        #expect(PendingWindowShortcut.frozenTarget(original: [a], hit: a.id, current: nil) == .failure(.unavailable))
        #expect(PendingWindowShortcut.frozenTarget(original: [a], hit: b.id, current: [b]) == .failure(.changed))
    }

    @Test func aQueuedCloseRetainsItsOwnWindowAsTabsAndWindowsDisappear() throws {
        var stack = [a, b]
        let queued = try (0..<4).map { _ in
            try PendingWindowShortcut.frozenTarget(original: stack, hit: a.id, current: stack).get()
        }
        var posted: [Window] = []
        func dispatch(_ window: Window) {
            if WindowFocus.ensure(isCurrent: { true }, readFocus: { stack.first == window ? .matched : .different },
                                  activate: { stack.contains(window) }, wait: {}) {
                posted.append(window)
            }
        }
        for original in queued.prefix(3) { dispatch(original) }
        stack = [b]
        dispatch(try #require(queued.last))
        dispatch(try PendingWindowShortcut.frozenTarget(original: stack, hit: b.id, current: stack).get())
        #expect(posted == [a, a, a, b])
    }
}
