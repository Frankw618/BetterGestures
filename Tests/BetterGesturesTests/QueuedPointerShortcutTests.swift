import CoreGraphics
import Dispatch
import Foundation
import Testing
import os
@testable import BetterGestures

extension PendingWindowShortcut.Window {
    func windowRecord(visible: Any? = true, frame: CGRect = CGRect(x: 0, y: 0, width: 400, height: 300)) -> NSDictionary {
        var fields: [String: Any] = [
            kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
            kCGWindowBounds as String: frame.dictionaryRepresentation
        ]
        fields[kCGWindowIsOnscreen as String] = visible
        return fields as NSDictionary
    }
}

struct QueuedPointerShortcutTests {
    typealias Window = PendingWindowShortcut.Window

    private func unexpectedKeyboardRead() -> Window? {
        Issue.record("An unchanged input stamp only needs the app's selected window")
        return nil
    }

    @Test func directBackgroundTargetCanStartFromItsUnchangedOriginButNotAThirdWindow() {
        let origin = Window(id: 40, pid: 12)
        let target = Window(id: 50, pid: 13)
        let selection = ShortcutRouter.QueuedWindowSelection(sourcePID: origin.pid, sourceWindow: origin)
        #expect(selection.permits(target: target, front: origin.pid, restored: nil, inputChanged: false, keyboardWindow: unexpectedKeyboardRead) { origin })
        #expect(selection.permits(target: target, front: target.pid, restored: nil, inputChanged: false, keyboardWindow: unexpectedKeyboardRead) { target })
        #expect(!selection.permits(target: target, front: origin.pid, restored: nil, inputChanged: false, keyboardWindow: unexpectedKeyboardRead) {
            Window(id: 41, pid: origin.pid)
        })
        #expect(!selection.permits(target: target, front: target.pid, restored: nil, inputChanged: false, keyboardWindow: unexpectedKeyboardRead) {
            Window(id: 51, pid: target.pid)
        })
        #expect(!selection.permits(target: target, front: 99, restored: nil, inputChanged: false, keyboardWindow: unexpectedKeyboardRead) {
            Issue.record("A third foreground app can be rejected without another AX read")
            return origin
        })
    }

    @Test func directWindowSelectionAllowsOnlyTheExactProvenFocusReturn() {
        let restored = Window(id: 45, pid: 13)
        let selection = ShortcutRouter.QueuedWindowSelection(sourcePID: a.pid, sourceWindow: a)
        #expect(selection.permits(target: b, front: restored.pid, restored: restored, inputChanged: false, keyboardWindow: unexpectedKeyboardRead) { restored })
        #expect(!selection.permits(target: b, front: restored.pid, restored: restored, inputChanged: false, keyboardWindow: unexpectedKeyboardRead) {
            Window(id: 46, pid: restored.pid)
        })
        #expect(!selection.permits(target: b, front: a.pid, restored: nil, inputChanged: false, keyboardWindow: unexpectedKeyboardRead) { nil })
    }

    @Test func newInputInANonactivatingPanelCannotAuthorizeTakingFocusFromIt() {
        let origin = Window(id: 40, pid: 12)
        let target = Window(id: 50, pid: 13)
        let panel = Window(id: 60, pid: 14)
        let selection = ShortcutRouter.QueuedWindowSelection(sourcePID: origin.pid, sourceWindow: origin)
        // The foreground app's selected window stays the same in every case.
        // The click can leave the keyboard with the origin, target or another panel.
        for keyboard in [origin, target, panel, nil] {
            let permitted = selection.permits(target: target, front: origin.pid, restored: nil, inputChanged: true,
                                              keyboardWindow: { keyboard }, selectedWindow: { origin })
            #expect(permitted == (keyboard == origin || keyboard == target))
        }
        let restored = Window(id: 30, pid: 15)
        #expect(selection.permits(target: target, front: restored.pid, restored: restored, inputChanged: true,
                                  keyboardWindow: { restored }, selectedWindow: { origin }))
        #expect(!selection.permits(target: target, front: restored.pid, restored: restored, inputChanged: true,
                                   keyboardWindow: { panel }, selectedWindow: { restored }))
    }

    @Test func missingOriginCannotAuthorizeAnotherAppOrANewKeyboardOwner() {
        let originPID: pid_t = 12
        let target = Window(id: 50, pid: 13)
        let sibling = Window(id: 51, pid: 13)
        let selection = ShortcutRouter.QueuedWindowSelection(sourcePID: originPID, sourceWindow: nil)
        #expect(selection.permits(target: target, front: originPID, restored: nil, inputChanged: false,
                                  keyboardWindow: unexpectedKeyboardRead, selectedWindow: { nil }))
        #expect(!selection.permits(target: target, front: target.pid, restored: nil, inputChanged: false,
                                   keyboardWindow: unexpectedKeyboardRead, selectedWindow: { nil }))
        #expect(!selection.permits(target: target, front: originPID, restored: nil, inputChanged: true,
                                   keyboardWindow: { sibling }, selectedWindow: { target }))
        #expect(selection.permits(target: target, front: originPID, restored: nil, inputChanged: true,
                                  keyboardWindow: { target }, selectedWindow: { nil }))
    }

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
        let unidentified = ActionContext.windowOwnerDenial(a, excluded: excluded) { pid in
            #expect(pid == a.pid)
            return nil
        }
        #expect(unidentified == .targetUnavailable)
        #expect(ActionContext.windowOwnerDenial(a, excluded: excluded) { _ in "excluded.app" } == .excludedApplication)
        #expect(ActionContext.windowOwnerDenial(a, excluded: excluded) { _ in "allowed.app" } == nil)
        let unexpectedLookup: (pid_t) -> String? = { _ in Issue.record("No owner lookup was needed"); return nil }
        #expect(ActionContext.windowOwnerDenial(nil, excluded: excluded, bundleID: unexpectedLookup) == nil)
        #expect(ActionContext.windowOwnerDenial(a, excluded: [], bundleID: unexpectedLookup) == nil)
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
            }, info: { options, relativeTo in
                #expect(options == [.optionOnScreenAboveWindow, .optionIncludingWindow])
                #expect(relativeTo == target.id)
                counts.withLock { $0.stacks += 1 }
                return [target.windowRecord(frame: CGRect(x: point.x, y: point.y, width: 1, height: 1))]
            })
        let result = await Task.detached { capture() }.value
        #expect(result == .success(target))
        let (hits, stacks) = counts.withLock { $0 }
        #expect(hits == 1 && stacks == 1)
    }

    @Test func theRelativeSnapshotComparesCoveringWindowsThroughTheHit() {
        let point = CGPoint(x: 50, y: 50)
        let outside = Window(id: 40, pid: 123).windowRecord(frame: CGRect(x: 200, y: 200, width: 10, height: 10))
        let result = PendingWindowShortcut.verifiedTarget(at: point, original: [overlay, a, b], hit: a.id) { options, relativeTo in
            #expect(options == [.optionOnScreenAboveWindow, .optionIncludingWindow])
            #expect(relativeTo == a.id)
            // The original sibling behind the target is absent from this query.
            return [overlay.windowRecord(), outside, a.windowRecord()]
        }
        #expect(result == .success(a))
    }

    @Test func aChangedRelativeSnapshotCannotBeReauthorizedByAnotherRead() {
        let point = CGPoint(x: 50, y: 50)
        let overlayRecord = overlay.windowRecord()
        let otherOwner = Window(id: a.id, pid: 999)
        let extra = Window(id: 40, pid: 999)
        let changed: [[NSDictionary]] = [
            [], [overlayRecord], [a.windowRecord()], [overlayRecord, otherOwner.windowRecord(visible: "unknown")],
            [overlayRecord, a.windowRecord(visible: false)], [overlayRecord, a.windowRecord(visible: nil)],
            [overlayRecord, a.windowRecord(frame: .zero)], [extra.windowRecord(), overlayRecord, a.windowRecord()],
            [a.windowRecord(visible: "unknown"), overlayRecord]
        ]
        for records in changed {
            let result = PendingWindowShortcut.verifiedTarget(at: point, original: [overlay, a, b], hit: a.id) { options, _ in
                #expect(options == [.optionOnScreenAboveWindow, .optionIncludingWindow])
                return records
            }
            #expect(result == .failure(.changed))
        }
    }

    @Test func anUnreadableRelativeSnapshotFallsBackToTheCompleteOnscreenInventory() {
        let point = CGPoint(x: 50, y: 50)
        let valid = [overlay.windowRecord(), a.windowRecord(), b.windowRecord()]
        let unusable: [[NSDictionary]?] = [nil, [overlay.windowRecord(), a.windowRecord(visible: "unknown")]]
        for relative in unusable {
            for complete: [NSDictionary]? in [valid, [b.windowRecord()], nil] {
                var queries = 0
                let result = PendingWindowShortcut.verifiedTarget(at: point, original: [overlay, a, b], hit: a.id) { options, id in
                    queries += 1
                    if queries == 1 {
                        #expect(options == [.optionOnScreenAboveWindow, .optionIncludingWindow] && id == a.id)
                        return relative
                    }
                    #expect(options == .optionOnScreenOnly && id == kCGNullWindowID)
                    return complete
                }
                #expect(queries == 2)
                if complete == nil { #expect(result == .failure(.unavailable)) }
                else if complete?.count == valid.count { #expect(result == .success(a)) }
                else { #expect(result == .failure(.changed)) }
            }
        }
    }

    @Test func anOffscreenMissingOrReassignedWindowCannotBeRaised() {
        for records: [NSDictionary]? in [nil, [], [b.windowRecord()], [a.windowRecord(visible: false)],
                                         [a.windowRecord(visible: nil)], [Window(id: a.id, pid: 777).windowRecord()]] {
            let visible = a.isOnScreen { originalID in
                #expect(originalID == a.id)
                return records
            }
            #expect(!visible)
        }
        #expect(a.isOnScreen { _ in [a.windowRecord()] })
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
