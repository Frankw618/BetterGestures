import CoreGraphics
import ApplicationServices
import Foundation
import Testing
@testable import BetterGestures

struct CloseWindowEnvironmentTests {
    private let before = CloseWindowTabs(group: 8, tabs: [11, 12, 13], selected: 12)

    private struct Toolbar {
        var children = [2: [8, 9, 10], 8: [14], 9: [16], 16: [19, 20]]
        var roles = [8: kAXGroupRole, 9: kAXGroupRole, 10: kAXButtonRole, 14: kAXMenuButtonRole,
                     16: "AXOpaqueProviderGroup", 19: kAXRadioButtonRole, 20: kAXRadioButtonRole, 21: kAXRadioButtonRole]
        var subroles = [16: "AXOpaqueProviderList", 19: "AXTabButton", 20: "AXTabButton", 21: "AXTabButton"]
        var owned = Set([19, 20, 21])
        var selected = [19: false, 20: true, 21: false]

        func state() -> CloseWindowTabs<Int>? {
            CloseToolbarTabs.read(toolbar: 2, children: { children[$0] }, role: { roles[$0] },
                                  subrole: { subroles[$0] }, belongsToWindow: owned.contains, selection: { selected[$0] })
        }
    }

    @Test(arguments: [[19, 20], [19, 20, 21]])
    func toolbarUsesTheSameStripAndSurvivingTabReferencesAcrossARealRemoval(tabs: [Int]) throws {
        var tree = Toolbar()
        tree.children[16] = tabs
        tree.selected = Dictionary(uniqueKeysWithValues: tabs.map { ($0, $0 == tabs.last) })
        let before = try #require(tree.state())
        #expect(before.group == 16 && before.selected == tabs.last)
        let survivors = Array(tabs.dropLast())
        tree.children[16] = survivors
        tree.selected = Dictionary(uniqueKeysWithValues: survivors.map { ($0, $0 == survivors.last) })
        let after = try #require(tree.state())
        #expect(after.closedSelectedTab(from: before))
    }

    @Test func toolbarRefusesWebContentMixedControlsOrButtonsOwnedByAnotherWindow() {
        var web = Toolbar()
        web.roles[9] = "AXWebArea"
        #expect(web.state() == nil)
        var nested = Toolbar()
        nested.roles[16] = kAXGroupRole
        #expect(nested.state() == nil)
        var mixed = Toolbar()
        mixed.subroles[19] = "AXOtherRadioButton"
        #expect(mixed.state() == nil)
        mixed.subroles[19] = "AXTabButton"
        mixed.roles[19] = kAXButtonRole
        #expect(mixed.state() == nil)
        var foreign = Toolbar()
        foreign.owned.remove(19)
        #expect(foreign.state() == nil)
    }

    @Test func toolbarRequiresOneCompleteListAndOneKnownSelection() {
        var ambiguous = Toolbar()
        ambiguous.children[8] = [17]
        ambiguous.roles[17] = "AXOpaqueProviderGroup"
        ambiguous.subroles[17] = "AXOpaqueProviderList"
        #expect(ambiguous.state() == nil)
        var broken = Toolbar()
        broken.children[8] = nil
        #expect(broken.state() == nil)
        var duplicate = Toolbar()
        duplicate.children[16] = [19, 19, 20]
        #expect(duplicate.state() == nil)
        var ambiguousSelection = Toolbar()
        ambiguousSelection.selected[19] = true
        #expect(ambiguousSelection.state() == nil)
        ambiguousSelection.selected[19] = nil
        #expect(ambiguousSelection.state() == nil)
        ambiguousSelection.selected = [19: false, 20: false]
        #expect(ambiguousSelection.state() == nil)
    }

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
