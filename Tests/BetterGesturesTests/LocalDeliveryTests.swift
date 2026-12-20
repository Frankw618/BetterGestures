import CoreGraphics
import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

/// The remote ownership notification can trail the actual handoff. Use only
/// in-memory clicks, keystrokes and device states, even on the failing path.
struct LocalDeliveryTests {
    @Test func pointerLeavesDuringFinalHit() {
        let read = OSAllocatedUnfairLock(initialState: 0)
        let posted = OSAllocatedUnfairLock(initialState: 0)
        let click = CommandClickSender(stack: { _ in [.init(id: 11, pid: 10)] }, capture: { _, _ in {
            read.withLock { $0 += 1 }
            return .init(window: 11, foregroundPID: 10, foregroundBundleID: "allowed")
        } }, trusted: { true }, foreground: { (10,"allowed") },
        inputStamp: { .init(leftDown: 0, rightDown: 0, otherDown: 0, keyDown: 0) },
        website: { _, _, _ in .ordinary },
        postPair: { _, _ in posted.withLock { $0 += 1 }; return true })
        let sender = UniversalKeyboard(focus: { read.withLock { $0 >= 2 ? .pointer : [] } },
                                       send: { _, _, _, _ in Issue.record("Unexpected remote event"); return .posted })
            .route(.init(router: .init(coordinator: .init(), click: click, point: { .zero })))
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 10,
                                    requiresOriginalForeground: true, isCurrent: { true })
        let result = sender.prepare(.commandClick, context, .now() + .seconds(1))()
        #expect(read.withLock { $0 } == 2)
        #expect(posted.withLock { $0 } == 0)
        #expect(result == .cancelled)
    }

    @Test(arguments: [2, 3])
    func invalidationDuringKeyboardOwnershipRead(invalidAt: Int) {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let posted = OSAllocatedUnfairLock(initialState: 0)
        let sender = UniversalKeyboard(focus: { reads.withLock { $0 += 1 }; return [] },
                                       send: { _, _, _, _ in Issue.record("Unexpected remote event"); return .posted })
            .route(.init(router: .init(coordinator: .init(), point: {
                Issue.record("A direct chord must not query the pointer"); return nil
            }, postGlobal: { _ in posted.withLock { $0 += 1 } })))
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: nil, requiresOriginalForeground: false) {
            reads.withLock { $0 < invalidAt }
        }
        let result = sender.prepare(.shortcut(.commandW), context, .distantFuture)()
        #expect(posted.withLock { $0 } == 0)
        #expect(result == .cancelled)
    }

    @Test(arguments: [true, false])
    func pointerLeavesDuringFocusedVerification(modifierPosted: Bool) {
        let local = OSAllocatedUnfairLock(initialState: true)
        let posted = OSAllocatedUnfairLock(initialState: [CGEventType]())
        let sender = UniversalKeyboard(focus: { local.withLock { $0 ? [] : .pointer } },
                                       send: { _, _, _, _ in Issue.record("Unexpected remote event"); return .posted })
            .route(.init(prepare: { _, context, deadline in {
                ShortcutRouter.postFocusedShortcut(.commandW, check: .init(context, deadline), heldFlags: { [] },
                    focus: { _, _ in true }, verifyRoute: {
                        if !modifierPosted { local.withLock { $0 = false } }
                        return true
                    }, trusted: { true }, keyboard: { _ in
                        .init(keyIsPhysicallyDown: false, sessionFlags: .maskCommand, hardwareFlags: [])
                    }, post: { event in
                        let type = event.type
                        posted.withLock { $0.append(type) }
                        local.withLock { $0 = false }
                    })
            } }, invalidate: {}))
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: nil,
                                    requiresOriginalForeground: false, isCurrent: { true })
        let result = sender.prepare(.focusedShortcut(.commandW), context, .now() + .seconds(1))()
        #expect(posted.withLock { $0 } == (modifierPosted ? [.flagsChanged, .flagsChanged] : []))
        #expect(result == .cancelled)
    }
}
