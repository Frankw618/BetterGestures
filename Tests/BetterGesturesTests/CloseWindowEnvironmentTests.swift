import CoreGraphics
import Foundation
import Testing
@testable import BetterGestures

struct CloseWindowEnvironmentTests {
    private let before = CloseWindowTabs(group: 8, tabs: [11, 12, 13], selected: 12)

    @Test func exactRemovalOfTheFormerSelectionFromTheSameGroupConfirmsClose() {
        let after = CloseWindowTabs(group: 8, tabs: [11, 13], selected: 13)
        #expect(after.closedSelectedTab(from: before))
    }

    @Test func selectionAloneOrAnUnrelatedRemovalDoesNotConfirmClose() {
        let changes = [
            CloseWindowTabs(group: 8, tabs: [11, 12, 13], selected: 11),
            CloseWindowTabs(group: 8, tabs: [11, 12], selected: 11),
            CloseWindowTabs(group: 8, tabs: [11], selected: 11),
        ]
        for change in changes { #expect(!change.closedSelectedTab(from: before)) }
    }

    @Test func replacedOrAmbiguousAccessibilityObjectsCannotConfirmClose() {
        let changes = [
            CloseWindowTabs(group: 9, tabs: [11, 13], selected: 13),
            CloseWindowTabs(group: 8, tabs: [21, 23], selected: 23),
            CloseWindowTabs(group: 8, tabs: [11, 11], selected: 11),
            CloseWindowTabs(group: 8, tabs: [11, 13], selected: 15),
        ]
        for change in changes { #expect(!change.closedSelectedTab(from: before)) }
    }

    @Test func distinguishesPhysicalClicksFromKeyDownChangesIncludingCounterWrap() {
        let first = CloseWindowEnvironment.InputStamp(leftDown: .max, rightDown: 2, otherDown: 3, keyDown: 4)
        let click = CloseWindowEnvironment.InputStamp(leftDown: 0, rightDown: 2, otherDown: 3, keyDown: 4)
        let key = CloseWindowEnvironment.InputStamp(leftDown: 0, rightDown: 2, otherDown: 3, keyDown: 5)
        #expect(click.hasMouseChange(since: first))
        #expect(!click.hasKeyChange(since: first))
        #expect(!key.hasMouseChange(since: click))
        #expect(key.hasKeyChange(since: click))
    }

    @Test func onlyANewSheetAttachedToTheSameFocusedWindowCanConfirmTheClose() {
        let before = CloseWindowSheets(parent: 1, sheets: [])
        let after = CloseWindowSheets(parent: 1, sheets: [3])
        #expect(after.newFocusedSheet(since: before, focused: 3) == 3)
        #expect(after.newFocusedSheet(since: before, focused: 1) == 3)
        #expect(after.newFocusedSheet(since: before, focused: 5) == nil)
        #expect(after.newFocusedSheet(since: after, focused: 3) == nil)
        #expect(after.newFocusedSheet(since: .init(parent: 2, sheets: []), focused: 3) == nil)
        #expect(CloseWindowSheets(parent: 1, sheets: [3, 4]).newFocusedSheet(since: before, focused: 3) == nil)
    }

    @Test func missingWindowRequiresTwoCompleteInventoriesAndNeverTreatsMinimizingAsDestruction() {
        let target = PendingWindowShortcut.Window(id: 8, pid: 25)
        let offscreen: NSDictionary = [kCGWindowNumber as String: 8, kCGWindowOwnerPID as String: 25]
        let other: NSDictionary = [kCGWindowNumber as String: 9, kCGWindowOwnerPID as String: 25]
        #expect(CloseWindowPresence.read(target, records: [], all: { [other] }) == .destroyed)
        #expect(CloseWindowPresence.read(target, records: [offscreen], all: { [] }) == .offscreen)
        #expect(CloseWindowPresence.read(target, records: [], all: { [offscreen] }) == .unknown)
        #expect(CloseWindowPresence.read(target, records: [], all: { [] }) == .unknown)
        #expect(CloseWindowPresence.read(target, records: nil, all: { [other] }) == .unknown)
        #expect(CloseWindowPresence.read(target, records: [], all: { [NSDictionary()] }) == .unknown)
    }
}
