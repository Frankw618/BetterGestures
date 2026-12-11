import ApplicationServices
import Foundation

/// AppKit destroys every tab button when two native tabs collapse to one. Reconcile the
/// surviving tab's AX label and an exact swap of previously identified CG and AX windows.
/// Neither a matching frame, a matching title, nor another window of this PID proves a tab.
struct NativeWindowTabPair {
    struct Record {
        let id: CGWindowID
        let frame: CGRect
        let visible: Bool
    }
    struct Inventory {
        let windows: [Record]
        let ax: Set<CGWindowID>
        var visible: Set<CGWindowID> { Set(windows.filter(\.visible).map(\.id)) }
    }

    let candidates: Set<CGWindowID>
    private let target: CGWindowID
    private let frame: CGRect
    private let remainingTitle: String
    private let otherVisible: Set<CGWindowID>
    private let otherAX: Set<CGWindowID>

    init?(target: CGWindowID, windowTitle: String, selectedTitle: String, otherTitle: String, before: Inventory,
          allowFinderFrameTransfer: Bool = false) {
        guard !selectedTitle.isEmpty, !otherTitle.isEmpty, otherTitle != selectedTitle,
              windowTitle == selectedTitle, Set(before.windows.map(\.id)).count == before.windows.count,
              before.ax.contains(target), let old = before.windows.first(where: { $0.id == target && $0.visible }),
              !old.frame.isEmpty else { return nil }
        let sameFrame = before.windows.filter { $0.id != target && $0.frame == old.frame }
        let candidates: Set<CGWindowID>
        // Finder can leave the inactive member at its previous frame until activation. Its
        // successor must already exist offscreen outside AXWindows and MOVE to the old frame
        // as the unique CG/AX replacement. An ambiguous set at the old frame never qualifies.
        if allowFinderFrameTransfer && sameFrame.isEmpty {
            candidates = Set(before.windows.filter { !$0.visible && !before.ax.contains($0.id) }.map(\.id))
            guard !candidates.isEmpty else { return nil }
        } else {
            candidates = Set(sameFrame.map(\.id))
            guard candidates.count == 1, sameFrame.allSatisfy({ !$0.visible }),
                  before.ax.isDisjoint(with: candidates) else { return nil }
        }
        self.target = target
        self.candidates = candidates
        frame = old.frame
        remainingTitle = otherTitle
        otherVisible = before.visible.subtracting([target])
        otherAX = before.ax.subtracting([target])
    }

    func matches(survivor: CGWindowID, title: String, after: Inventory) -> Bool {
        guard title == remainingTitle, candidates.contains(survivor),
              after.visible == otherVisible.union([survivor]), after.ax == otherAX.union([survivor]),
              Set(after.windows.map(\.id)).count == after.windows.count,
              !after.windows.contains(where: { $0.id == target }) else { return false }
        let sameFrame = after.windows.filter { $0.frame == frame }
        guard sameFrame.count == 1, let replacement = sameFrame.first else { return false }
        return replacement.id == survivor && replacement.visible
    }
}

enum CloseWindowPresence {
    case unknown, visible, offscreen, destroyed

    enum ExitDenial: String {
        case notRetired = "presence.notRetired"
        case incompleteVisibleInventory = "presence.incompleteVisibleInventory"
        case unprovenNewWindow = "presence.unprovenNewWindow"
        case ambiguousTabs = "tabs.ambiguous"
    }

    /// A new on-screen window in the same process may be the next native tab. If a
    /// previously identified group lost its AX identity, only an independently keyless
    /// target can establish that the whole group is gone. A retained/offscreen backing
    /// object is never enough to redirect a queued command inside the same application.
    func exitDenial(allowRetained: Bool, retiredFromAX: @autoclosure () -> Bool,
                    visibleBefore: Set<CGWindowID>?, visibleAfter: @autoclosure () -> Set<CGWindowID>?,
                    hadMultipleTabs: Bool, keyless: @autoclosure () -> Bool) -> ExitDenial? {
        guard self == .destroyed || (self == .offscreen && allowRetained && retiredFromAX()) else { return .notRetired }
        guard let visibleBefore, let now = visibleAfter() else { return .incompleteVisibleInventory }
        guard now.isSubset(of: visibleBefore) else { return .unprovenNewWindow }
        return !hadMultipleTabs || keyless() ? nil : .ambiguousTabs
    }

    static func read(_ target: PendingWindowShortcut.Window, records: [NSDictionary]?, all: () -> [NSDictionary]?) -> Self {
        guard let records else { return .unknown }
        if records.isEmpty {
            // Recheck the complete WindowServer inventory, including windows outside this Space.
            // No session, malformed records, and an empty inventory do not prove absence.
            guard let all = all(), !all.isEmpty,
                  all.allSatisfy({ $0[kCGWindowNumber as String] as? CGWindowID != nil }) else { return .unknown }
            let matches = all.filter { $0[kCGWindowNumber as String] as? CGWindowID == target.id }
            if matches.isEmpty { return .destroyed }
            // A retained offscreen window may be absent from the exact query but present in the
            // complete inventory. A conflicting visible record or recycled ID is inconclusive.
            guard matches.count == 1, let record = matches.first else { return .unknown }
            return visibility(of: record, for: target) == .offscreen ? .offscreen : .unknown
        }
        guard records.count == 1, let record = records.first else { return .unknown }
        return visibility(of: record, for: target)
    }

    private static func visibility(of record: NSDictionary, for target: PendingWindowShortcut.Window) -> Self {
        guard record[kCGWindowOwnerPID as String] as? pid_t == target.pid,
              record[kCGWindowNumber as String] as? CGWindowID == target.id else { return .unknown }
        guard let visible = PendingWindowShortcut.Window.visibility(in: record) else { return .unknown }
        return visible ? .visible : .offscreen
    }

}

struct CloseWindowTabs<Element: Hashable> {
    let group: Element
    let tabs: [Element]
    let selected: Element

    func closedSelectedTab(from previous: Self, allowReplacedGroup: Bool = false) -> Bool {
        let survivors = Set(tabs)
        return (group == previous.group || allowReplacedGroup) && previous.tabs.count == tabs.count + 1 &&
            Set(previous.tabs).count == previous.tabs.count && survivors.count == tabs.count &&
            previous.tabs.contains(previous.selected) && !survivors.contains(previous.selected) &&
            survivors.contains(selected) && survivors == Set(previous.tabs).subtracting([previous.selected])
    }
}

/// A toolbar-hosted tab strip can expose no AXTabs. Follow only the observed chrome
/// hierarchy; never descend into a document, sidebar or the contents of a tab button.
enum CloseToolbarTabs {
    static func read<Element: Hashable>(toolbar: Element, children: (Element) -> [Element]?,
                                        role: (Element) -> String?, subrole: (Element) -> String?,
                                        belongsToWindow: (Element) -> Bool, selection: (Element) -> Bool?) -> CloseWindowTabs<Element>? {
        guard let items = children(toolbar) else { return nil }
        var strip: Element?
        for item in items {
            guard let itemRole = role(item) else { return nil }
            guard itemRole == kAXGroupRole else { continue }
            guard let contents = children(item) else { return nil }
            for child in contents {
                guard let childRole = role(child) else { return nil }
                guard childRole == "AXOpaqueProviderGroup" else { continue }
                guard let kind = subrole(child) else { return nil }
                guard kind == "AXOpaqueProviderList" else { continue }
                guard strip == nil else { return nil }
                strip = child
            }
        }
        guard let strip, let tabs = children(strip), !tabs.isEmpty, Set(tabs).count == tabs.count else { return nil }
        var selected: Element?
        for tab in tabs {
            guard role(tab) == kAXRadioButtonRole, subrole(tab) == "AXTabButton",
                  belongsToWindow(tab), let active = selection(tab) else { return nil }
            if active {
                guard selected == nil else { return nil }
                selected = tab
            }
        }
        guard let selected else { return nil }
        return CloseWindowTabs(group: strip, tabs: tabs, selected: selected)
    }
}
