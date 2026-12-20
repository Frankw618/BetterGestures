import CoreGraphics
import WindowFocusKit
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

    @Test func nativeWindowNumberChangeRequiresTheExactSurvivingTabs() {
        let rebuilt = CloseWindowTabs(group: 9, tabs: [11, 13], selected: 13)
        #expect(!rebuilt.closedSelectedTab(from: before))
        #expect(rebuilt.closedSelectedTab(from: before, allowReplacedGroup: true))
        let unrelated = CloseWindowTabs(group: 9, tabs: [21, 23], selected: 23)
        #expect(!unrelated.closedSelectedTab(from: before, allowReplacedGroup: true))
        let selectedSurvived = CloseWindowTabs(group: 9, tabs: [11, 12], selected: 11)
        #expect(!selectedSurvived.closedSelectedTab(from: before, allowReplacedGroup: true))
    }

    @Test func collapsingTwoNativeTabsRequiresAUniqueReplacementInBothInventories() throws {
        typealias Pair = NativeWindowTabPair
        let frame = CGRect(x: 330, y: 73, width: 290, height: 142)
        let otherFrame = CGRect(x: 20, y: 73, width: 290, height: 142)
        let old = Pair.Record(id: 12, frame: frame, visible: true)
        let hidden = Pair.Record(id: 13, frame: frame, visible: false)
        let sibling = Pair.Record(id: 11, frame: otherFrame, visible: true)
        let before = Pair.Inventory(windows: [old, hidden, sibling], ax: [12, 11])
        let pair = try #require(Pair(target: 12, windowTitle: "B", selectedTitle: "B", otherTitle: "C", before: before))
        let replacement = Pair.Record(id: 13, frame: frame, visible: true)
        let after = Pair.Inventory(windows: [replacement, sibling], ax: [13, 11])
        #expect(pair.matches(survivor: 13, title: "C", after: after))
        #expect(!pair.matches(survivor: 13, title: "B", after: after))
        #expect(!pair.matches(survivor: 13, title: "C", after: .init(windows: after.windows, ax: [13])))
        #expect(!pair.matches(survivor: 13, title: "C", after: .init(windows: [replacement], ax: after.ax)))
        #expect(!pair.matches(survivor: 13, title: "C", after: .init(windows: [replacement, sibling, old], ax: after.ax)))
        let confusing = Pair.Inventory(windows: before.windows + [.init(id: 14, frame: frame, visible: false)], ax: before.ax)
        #expect(Pair(target: 12, windowTitle: "B", selectedTitle: "B", otherTitle: "C", before: confusing) == nil)
        #expect(Pair(target: 12, windowTitle: "B", selectedTitle: "B", otherTitle: "B", before: before) == nil)
        #expect(Pair(target: 12, windowTitle: "different", selectedTitle: "B", otherTitle: "C", before: before) == nil)
    }

    @Test func retiringAWindowNumberDoesNotProveItsVisualTabGroupClosed() {
        func exit(_ status: CloseWindowPresence, after: Set<CGWindowID>?, multiple: Bool = false,
                  keyless: Bool = false, retained: Bool = false, retired: Bool = false) -> Bool {
            status.exitDenial(allowRetained: retained, retiredFromAX: retired, visibleBefore: [4, 6],
                              visibleAfter: after, hadMultipleTabs: multiple, keyless: keyless) == nil
        }
        #expect(exit(.destroyed, after: [6]))
        #expect(!exit(.destroyed, after: [6, 8]))
        #expect(!exit(.destroyed, after: nil))
        #expect(!exit(.destroyed, after: [6], multiple: true))
        #expect(exit(.destroyed, after: [], multiple: true, keyless: true))
        #expect(!exit(.offscreen, after: [6], retained: true))
        #expect(!exit(.offscreen, after: [6], retired: true))
        #expect(exit(.offscreen, after: [6], retained: true, retired: true))
        #expect(!exit(.visible, after: [6], retained: true, retired: true))
        #expect(!exit(.unknown, after: [6], retained: true, retired: true))
    }

    @Test func onlyAnOwnedParentChainToTheInventoriedFinderDesktopCanOwnItsKeyboard() {
        func matches(_ role: String = kAXGroupRole, next: Int? = 2, owner: Int? = nil) -> Bool {
            CloseWindowEnvironment.isDesktopResponder(1, desktop: 2,
                owned: { owner != $0 }, role: { _ in role }, parent: { _ in next })
        }
        #expect(matches())
        #expect(!matches(next: nil))
        #expect(!matches(next: 1))
        #expect(!matches(owner: 1))
        #expect(!matches(owner: 2))
        for role in [kAXWindowRole, kAXApplicationRole, kAXSheetRole, kAXDrawerRole] {
            #expect(!matches(role))
        }
    }

    @Test func finderDesktopCanReportIllegalArgumentForItsMissingWindowNumber() {
        #expect(CloseWindowEnvironment.desktopHasNoBackingWindow(.unavailable(.axError(AXError.illegalArgument.rawValue))))
        #expect(!CloseWindowEnvironment.desktopHasNoBackingWindow(.unavailable(.axError(AXError.cannotComplete.rawValue))))
        #expect(!CloseWindowEnvironment.desktopHasNoBackingWindow(.unavailable(.timedOut)))
        #expect(!CloseWindowEnvironment.desktopHasNoBackingWindow(.value(42)))
    }

    @Test func hiddenFinderTabMustMoveIntoTheVacatedFrameAsTheSoleNewVisibleWindow() throws {
        typealias Group = NativeWindowTabPair
        let oldFrame = CGRect(x: 1136, y: 50, width: 580, height: 420)
        let hiddenFrame = CGRect(x: 404, y: 188, width: 920, height: 464)
        let old = Group.Record(id: 48, frame: oldFrame, visible: true)
        let hidden = Group.Record(id: 47, frame: hiddenFrame, visible: false)
        let before = Group.Inventory(windows: [old, hidden], ax: [48])
        let group = try #require(Group(target: 48, windowTitle: "B", selectedTitle: "B", otherTitle: "A", before: before,
            allowFinderFrameTransfer: true))
        let after = Group.Inventory(windows: [.init(id: 47, frame: oldFrame, visible: true)], ax: [47])
        #expect(group.matches(survivor: 47, title: "A", after: after))
        let unmoved = Group.Inventory(windows: [.init(id: 47, frame: hiddenFrame, visible: true)], ax: [47])
        #expect(!group.matches(survivor: 47, title: "A", after: unmoved))
        let unrelated = Group.Inventory(windows: [.init(id: 99, frame: oldFrame, visible: true)], ax: [99])
        #expect(!group.matches(survivor: 99, title: "A", after: unrelated))
        #expect(Group(target: 48, windowTitle: "B", selectedTitle: "B", otherTitle: "A", before: before) == nil)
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

    private let cannotComplete = WindowReadFailure.axError(AXError.cannotComplete.rawValue)

    @Test func newlyListedOriginNeedsExactKeyboardFocusAndIdentity() {
        var waits = 0
        let confirmed = CloseWindowEnvironment.retryOrigin(after: .unlisted, reference: { 24 },
            sameContext: { true }, ownerMatches: { true }, wait: { waits += 1; return true },
            reread: { .value(24) })
        guard case .value(24) = confirmed else { Issue.record("Same visible origin was not recovered"); return }
        #expect(waits == 1)

        for finalOwner: Bool? in [true, false, nil] {
            var reads = 0
            let result = CloseWindowEnvironment.retryOrigin(after: .unlisted, reference: { 24 },
                sameContext: { true }, ownerMatches: { reads == 0 ? true : finalOwner }, wait: { true },
                reread: { reads += 1; return .value(finalOwner == true ? 25 : 24) })
            if case .value = result { Issue.record("An uncertain or changed origin was used") }
            if finalOwner != nil, case .selectionChanged = result { continue }
            #expect(finalOwner == nil)
        }
    }

    @Test func uncertainOriginNeverTurnsIntoAuthorityByWaiting() {
        let conflict = CloseWindowEnvironment.retryOrigin(after: .unlisted, reference: { 24 },
            sameContext: { true }, ownerMatches: { true }, wait: { false },
            reread: { Issue.record("A conflicting listing cannot authorize another read"); return .value(24) })
        guard case .unavailable(.invalidValue) = conflict else {
            Issue.record("Rejected visibility observation was ignored")
            return
        }
        for firstOwner: Bool? in [false, nil] {
            let initial = CloseWindowEnvironment.retryOrigin(after: .unlisted, reference: { 24 },
                sameContext: { true }, ownerMatches: { firstOwner },
                wait: { Issue.record("Do not wait for unknown keyboard ownership"); return true },
                reread: { .value(24) })
            guard case .unavailable = initial else { Issue.record("Unproven owner"); return }
        }
        var waits = 0
        let stillMissing = CloseWindowEnvironment.retryOrigin(after: .unlisted, reference: { 24 },
            sameContext: { true }, ownerMatches: { true }, wait: { waits += 1; return true },
            reread: { .unavailable(cannotComplete) })
        guard case .unavailable = stillMissing else { Issue.record("Missing evidence became visible"); return }
        #expect(waits == 1)
        for unchanged: Bool? in [false, nil] {
            var didWait = false
            let current = CloseWindowEnvironment.retryOrigin(after: .unlisted, reference: { 24 },
                sameContext: { didWait ? unchanged : true }, ownerMatches: { true }, wait: { didWait = true; return true },
                reread: { Issue.record("Input or deadline veto was ignored"); return .value(24) })
            switch (unchanged, current) {
            case (false, .selectionChanged), (nil, .unavailable(.timedOut)): break
            default: Issue.record("Unexpected activation decision")
            }
        }
    }

    @Test func coldOriginRequiresTheSameAppWindowAndAFreshKeyboardOwner() {
        var reads = 0
        let result = CloseWindowEnvironment.retryOrigin(after: .system(cannotComplete), reference: { 24 },
            sameContext: { true }, ownerMatches: { reads == 0 ? nil : true }, wait: { true }) {
            reads += 1
            return reads == 1 ? .unavailable(cannotComplete) : .value(24)
        }
        guard case .value(24) = result else { Issue.record("Cold AX origin should recover once corroborated"); return }
        #expect(reads == 2)
    }

    @Test func transientOriginStopsOnWindowSwitchOwnerConflictOrChangedInput() {
        for (finalWindow, owner, inputOrFocusChanged) in [(25, true, false), (24, false, false), (24, true, true)] {
            var waited = false
            let result = CloseWindowEnvironment.retryOrigin(after: .system(cannotComplete), reference: { 24 },
                sameContext: { !(waited && inputOrFocusChanged) }, ownerMatches: { waited ? owner : true },
                wait: { waited = true; return true }, reread: { .value(finalWindow) })
            guard case .selectionChanged = result else { Issue.record("A changed origin must cancel before target activation"); continue }
        }
        let unresolved = CloseWindowEnvironment.retryOrigin(after: .system(cannotComplete), reference: { 24 },
            sameContext: { true }, ownerMatches: { nil }, wait: { true }, reread: { .value(24) })
        guard case .unavailable = unresolved else { Issue.record("The foreground PID alone cannot identify the keyboard owner"); return }
    }

    @Test func missingOriginAndPermanentAXFailuresDoNotDelayTheClose() {
        for reason in [WindowReadFailure.noValue, .unsupported, .invalidValue, .timedOut, .axError(AXError.apiDisabled.rawValue)] {
            var inspected = false
            _ = CloseWindowEnvironment.retryOrigin(after: .system(reason), reference: { inspected = true; return 24 },
                sameContext: { true }, ownerMatches: { true }, wait: { inspected = true; return true }, reread: { .value(24) })
            #expect(!inspected)
        }
        var waits = 0
        let missing = CloseWindowEnvironment.retryOrigin(after: .system(cannotComplete), reference: { nil as Int? },
            sameContext: { true }, ownerMatches: { true }, wait: { waits += 1; return true }, reread: { .value(24) })
        guard case .unavailable(.noValue) = missing else { Issue.record("Cannot reconstruct an absent original key window"); return }
        #expect(waits == 0)
        let exhausted = CloseWindowEnvironment.retryOrigin(after: .system(cannotComplete), reference: { 24 },
            sameContext: { true }, ownerMatches: { true }, wait: { waits += 1; return true }, reread: { .unavailable(cannotComplete) })
        guard case .unavailable(let reason) = exhausted else { Issue.record("Retries must be bounded"); return }
        #expect(reason == cannotComplete)
        #expect(waits == 2)
    }

    @Test func inputDuringFailedOriginReadCancelsBeforeActivation() {
        var sameContext = true
        let interrupted = CloseWindowEnvironment.retryOrigin(after: .system(cannotComplete), reference: { 24 },
            sameContext: { sameContext }, ownerMatches: { true }, wait: { true }, reread: {
                sameContext = false
                return .unavailable(.noValue)
            })
        guard case .selectionChanged = interrupted else {
            Issue.record("Input during AX read must cancel even if no keyboard window is returned")
            return
        }
    }

    @Test func missingWindowRequiresTwoCompleteInventoriesAndNeverTreatsMinimizingAsDestruction() {
        let target = PendingWindowShortcut.Window(id: 8, pid: 25)
        let offscreen: NSDictionary = [kCGWindowNumber as String: 8, kCGWindowOwnerPID as String: 25]
        let other: NSDictionary = [kCGWindowNumber as String: 9, kCGWindowOwnerPID as String: 25]
        #expect(CloseWindowPresence.read(target, records: [], all: { [other] }) == .destroyed)
        #expect(CloseWindowPresence.read(target, records: [offscreen], all: { [] }) == .offscreen)
        #expect(CloseWindowPresence.read(target, records: [], all: { [offscreen] }) == .offscreen)
        let visible: NSDictionary = [kCGWindowNumber as String: 8, kCGWindowOwnerPID as String: 25, kCGWindowIsOnscreen as String: true]
        #expect(CloseWindowPresence.read(target, records: [], all: { [visible] }) == .unknown)
        let reused: NSDictionary = [kCGWindowNumber as String: 8, kCGWindowOwnerPID as String: 26]
        #expect(CloseWindowPresence.read(target, records: [], all: { [reused] }) == .unknown)
        #expect(CloseWindowPresence.read(target, records: [], all: { [offscreen, offscreen] }) == .unknown)
        #expect(CloseWindowPresence.read(target, records: [], all: { [] }) == .unknown)
        #expect(CloseWindowPresence.read(target, records: nil, all: { [other] }) == .unknown)
        #expect(CloseWindowPresence.read(target, records: [], all: { [NSDictionary()] }) == .unknown)
    }

}
