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

    @Test func queuedShortcutDoesNotCloseAReplacementWindow() {
        let pending = PendingWindowShortcut(windows: [a, b], deadline: .distantFuture, intendedWindow: a.id)
        for newStack in [[b, a], [b]] {
            var focused = false
            var posted = false
            let sent = pending.perform(currentWindows: newStack, hitWindow: { b.id },
                                       focus: { focused = true; return $0 },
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
                                 focus: { focused = true; return $0 }, post: { _ in true }))
        #expect(!focused)
    }

    @Test func windowCoveredDuringFocusDoesNotReceiveTheShortcut() {
        let pending = PendingWindowShortcut(windows: [a, b], deadline: .distantFuture, intendedWindow: a.id)
        var hitID = a.id
        var posted = false
        let sent = pending.perform(currentWindows: [a, b], hitWindow: { hitID },
                                   focus: { hitID = b.id; return $0 },
                                   post: { _ in posted = true; return true })
        #expect(!sent)
        #expect(!posted)
    }

    @Test func changedMouseHitWithUnchangedGeometryCancelsTheShortcut() {
        let stack = [overlay, a, b]
        let pending = PendingWindowShortcut(windows: stack, deadline: .distantFuture, intendedWindow: a.id)
        // A formerly click-through panel now consumes clicks. Its geometry and z-order stayed identical.
        var posted = false
        #expect(!pending.perform(currentWindows: stack, hitWindow: { overlay.id }, focus: { $0 },
                                 post: { _ in posted = true; return true }))
        #expect(!posted)
    }

    @Test func expiredShortcutDoesNotFocusAWindow() {
        let pending = PendingWindowShortcut(windows: [a], deadline: .now() - .seconds(1), intendedWindow: a.id)
        var focused = false
        #expect(!pending.perform(currentWindows: [a], hitWindow: { a.id },
                                 focus: { focused = true; return $0 }, post: { _ in true }))
        #expect(!focused)
    }
}
