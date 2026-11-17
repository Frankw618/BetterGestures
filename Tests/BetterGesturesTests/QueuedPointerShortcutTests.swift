import CoreGraphics
import Dispatch
import Testing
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
        let unidentified = ShortcutSender.clickOwnerDenial(a, excluded: excluded) { pid in
            #expect(pid == a.pid)
            return nil
        }
        #expect(unidentified == .targetUnavailable)
        #expect(ShortcutSender.clickOwnerDenial(a, excluded: excluded) { _ in "excluded.app" } == .excludedApplication)
        #expect(ShortcutSender.clickOwnerDenial(a, excluded: excluded) { _ in "allowed.app" } == nil)
        let unexpectedLookup: (pid_t) -> String? = { _ in Issue.record("No owner lookup was needed"); return nil }
        #expect(ShortcutSender.clickOwnerDenial(nil, excluded: excluded, bundleID: unexpectedLookup) == nil)
        #expect(ShortcutSender.clickOwnerDenial(a, excluded: [], bundleID: unexpectedLookup) == nil)
    }

    @Test func rapidClosesKeepTheirOriginalWindowAsTabsAndWindowsDisappear() {
        var stack = [a, b]
        var posted: [Window] = []
        func send(_ pending: PendingWindowShortcut) -> Bool {
            pending.perform(currentWindows: stack, hitWindow: { stack.first?.id }, focus: { $0 },
                            isFocused: { $0 == stack.first }, post: { posted.append($0); return true })
        }

        // Four separate gestures initially pointed at A. Closing each of its first two
        // tabs leaves the same window in place; closing its last tab reveals B.
        let queued = (0..<4).map { _ in
            PendingWindowShortcut(windows: stack, deadline: .distantFuture, intendedWindow: a.id)
        }
        for gesture in queued.prefix(3) { #expect(send(gesture)) }
        stack = [b]
        #expect(!send(queued[3]))
        let fresh = PendingWindowShortcut(windows: stack, deadline: .distantFuture, intendedWindow: b.id)
        #expect(send(fresh))
        #expect(posted == [a, a, a, b])
    }

    @Test func queuedShortcutDoesNotCloseAReplacementWindow() {
        let pending = PendingWindowShortcut(windows: [a, b], deadline: .distantFuture, intendedWindow: a.id)
        for newStack in [[b, a], [b]] {
            var focused = false
            var posted = false
            let sent = pending.perform(currentWindows: newStack, hitWindow: { b.id },
                                       focus: { focused = true; return $0 },
                                       isFocused: { _ in true },
                                       post: { _ in posted = true; return true })
            #expect(!sent)
            #expect(!focused)
            #expect(!posted)
        }
    }

    @Test func permitsTheSameWindowBeneathAClickThroughOverlay() {
        let stack = [overlay, a, b]
        let pending = PendingWindowShortcut(windows: stack, deadline: .distantFuture, intendedWindow: a.id)
        var posted: Window?
        let sent = pending.perform(currentWindows: stack, hitWindow: { a.id }, focus: { $0 },
                                   isFocused: { _ in true },
                                   post: { posted = $0; return true })
        #expect(sent)
        #expect(posted == a)
    }

    @Test func replacementBeforeAppKitCaptureIsDetectedByTheGestureTimeStack() {
        // AppKit first runs after A disappeared. B is now the interactive hit, but it was
        // behind A at gesture time, so the queued action must not open or close its tab.
        let pending = PendingWindowShortcut(windows: [a, b], deadline: .distantFuture, intendedWindow: b.id)
        var focused = false
        #expect(!pending.perform(currentWindows: [b], hitWindow: { b.id },
                                 focus: { focused = true; return $0 },
                                 isFocused: { _ in true }, post: { _ in true }))
        #expect(!focused)
    }

    @Test func windowCoveredDuringFocusDoesNotReceiveTheShortcut() {
        let pending = PendingWindowShortcut(windows: [a, b], deadline: .distantFuture, intendedWindow: a.id)
        var hitID = a.id
        var posted = false
        let sent = pending.perform(currentWindows: [a, b], hitWindow: { hitID },
                                   focus: { hitID = b.id; return $0 },
                                   isFocused: { _ in true },
                                   post: { _ in posted = true; return true })
        #expect(!sent)
        #expect(!posted)
    }

    @Test func windowCoveredDuringFinalFocusCheckDoesNotReceiveTheShortcut() {
        let stack = [overlay, a]
        let pending = PendingWindowShortcut(windows: stack, deadline: .distantFuture, intendedWindow: a.id)
        var hitID = a.id
        var posted = false
        let sent = pending.perform(currentWindows: stack, hitWindow: { hitID }, focus: { $0 },
                                   isFocused: { _ in
                                       // The panel starts receiving clicks while AX checks the still-focused window.
                                       hitID = overlay.id
                                       return true
                                   }, post: { _ in posted = true; return true })
        #expect(!sent)
        #expect(!posted)
    }

    @Test func losingFocusCancelsEvenIfThePointerStillHitsTheSameWindow() {
        let pending = PendingWindowShortcut(windows: [a, b], deadline: .distantFuture, intendedWindow: a.id)
        var posted = false
        let sent = pending.perform(currentWindows: [a, b], hitWindow: { a.id }, focus: { $0 },
                                   isFocused: { _ in false }, post: { _ in posted = true; return true })
        #expect(!sent)
        #expect(!posted)
    }

    @Test func changedMouseHitWithUnchangedGeometryCancelsTheShortcut() {
        let stack = [overlay, a, b]
        let pending = PendingWindowShortcut(windows: stack, deadline: .distantFuture, intendedWindow: a.id)
        // A formerly click-through panel now consumes clicks. Its geometry and z-order stayed identical.
        var posted = false
        #expect(!pending.perform(currentWindows: stack, hitWindow: { overlay.id }, focus: { $0 },
                                 isFocused: { _ in true },
                                 post: { _ in posted = true; return true }))
        #expect(!posted)
    }

    @Test func expiredShortcutDoesNotFocusAWindow() {
        let pending = PendingWindowShortcut(windows: [a], deadline: .now() - .seconds(1), intendedWindow: a.id)
        var focused = false
        #expect(!pending.perform(currentWindows: [a], hitWindow: { a.id },
                                 focus: { focused = true; return $0 },
                                 isFocused: { _ in true }, post: { _ in true }))
        #expect(!focused)
    }
}
