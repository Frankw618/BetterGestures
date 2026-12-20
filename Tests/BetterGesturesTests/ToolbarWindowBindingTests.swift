import ApplicationServices
import WindowFocusKit
import Testing
@testable import BetterGestures

struct ToolbarWindowBindingTests {
    private typealias Window = PendingWindowShortcut.Window
    private let hit = Window(id: 7, pid: 10)
    private let host = Window(id: 9, pid: 10)
    private let sibling = Window(id: 11, pid: 10)

    @Test func toolbarCanStartFromAKeylessAppButCannotPostUntilItsHostOwnsFocus() throws {
        let binding = try #require(ToolbarWindowBinding(hit: hit, host: host, point: .zero, original: [hit, host]))
        #expect(binding.allowsFocus(key: nil, originalKey: nil, unchanged: true, requireHost: false))
        #expect(!binding.allowsFocus(key: nil, originalKey: nil, unchanged: false, requireHost: false))
        #expect(!binding.allowsFocus(key: sibling, originalKey: nil, unchanged: true, requireHost: false))
        #expect(!binding.allowsFocus(key: nil, originalKey: nil, unchanged: true, requireHost: true))
        #expect(binding.allowsFocus(key: host, originalKey: nil, unchanged: true, requireHost: true))
    }

    @Test func inventoryKeepsThePointOrderAndHostsOutsideThePoint() throws {
        let point = CGPoint(x: 30, y: 30)
        let atPoint = CGRect(x: 10, y: 10, width: 50, height: 50)
        let away = CGRect(x: 10, y: 60, width: 300, height: 200)
        let unknownBounds = Window(id: 12, pid: 20)
        let missingFrame: NSDictionary = [kCGWindowNumber as String: unknownBounds.id, kCGWindowOwnerPID as String: unknownBounds.pid]
        let inventory = try #require(PendingWindowShortcut.Inventory(at: point, records: [
            hit.windowRecord(frame: atPoint), host.windowRecord(frame: away), [:], missingFrame, sibling.windowRecord(frame: atPoint)
        ]))
        #expect(inventory.covering == [hit, sibling])
        #expect(inventory.visible == Set([hit, host, sibling, unknownBounds]))
    }

    private final class Tree {
        var roles = [0: kAXStaticTextRole, 1: kAXRadioButtonRole, 2: kAXToolbarRole,
                     3: kAXGroupRole, 4: kAXWindowRole]
        var numbers: [Int: CGWindowID] = [0: 7, 1: 7, 2: 7, 3: 9, 4: 9]
        var parents = [0: 1, 1: 2, 2: 3, 3: 4]
        var topLevel: Int?
        var topFailure = WindowReadFailure.noValue
        var children = [Int: [Int]]()
        var foreignNode: Int?
        var document = true
        var independentSurface = false
        var inventoryChecks = 0
        var current = true
        var expiresAfterInventory = false

        func resolve(_ hit: Window, via declaredGroup: Int? = nil) -> Window? {
            let resolver = ToolbarHostResolver<Int>(
                owner: { $0 == self.foreignNode ? 20 : hit.pid },
                role: { self.roles[$0].map(WindowRead.value) ?? .unavailable(.noValue) },
                number: { self.numbers[$0].map(WindowRead.value) ?? .unavailable(.noValue) },
                parent: { self.parents[$0].map(WindowRead.value) ?? .unavailable(.noValue) },
                topLevel: { _ in self.topLevel.map(WindowRead.value) ?? .unavailable(self.topFailure) },
                children: { self.children[$0].map(WindowRead.value) ?? .unavailable(.noValue) },
                isDocumentWindow: { _ in self.document },
                excludesDirectSurface: {
                    self.inventoryChecks += 1
                    if self.expiresAfterInventory { self.current = false }
                    return !self.independentSurface
                }, canContinue: { self.current })
            return resolver.host(containing: 0, for: hit, via: declaredGroup)
        }
    }

    @Test func toolbarEvidenceCanComeFromTheHitControlOrItsToolbarAncestor() {
        for numberedNode in [0, 2] {
            let tree = Tree()
            tree.numbers = [numberedNode: hit.id, 4: host.id]
            #expect(tree.resolve(hit) == host)
            #expect(tree.inventoryChecks == 1)
        }
    }

    @Test func anIndependentlyAddressablePanelKeepsItsOwnTarget() {
        let tree = Tree()
        tree.independentSurface = true
        #expect(tree.resolve(hit) == nil)
        #expect(tree.inventoryChecks == 1)
    }

    @Test func aDeclaredContainerMustBelongToTheSameParentChain() {
        let tree = Tree()
        #expect(tree.resolve(hit, via: 3) == host)
        #expect(tree.resolve(hit, via: 10) == nil)
        #expect(tree.inventoryChecks == 1)
    }

    @Test func aToolbarParentCannotOverrideAConflictingOrUnreadableTopLevel() {
        let tree = Tree()
        tree.topLevel = 4
        #expect(tree.resolve(hit) == host)
        tree.topLevel = 11
        #expect(tree.resolve(hit) == nil)
        tree.topLevel = nil
        for failure in [WindowReadFailure.timedOut, .invalidValue, .axError(AXError.cannotComplete.rawValue)] {
            tree.topFailure = failure
            #expect(tree.resolve(hit) == nil)
        }
        #expect(tree.inventoryChecks == 1)
    }

    @Test func expiryDuringTheFinalInventoryCheckCannotAuthorizeAHost() {
        let tree = Tree()
        tree.expiresAfterInventory = true
        #expect(tree.resolve(hit) == nil)
        #expect(tree.inventoryChecks == 1)
    }

    @Test func aDetachedTabStripCanShareADeclaredNativeContainerWithItsToolbar() {
        let tree = Tree()
        tree.roles[2] = kAXGroupRole
        tree.numbers[3] = hit.id
        tree.topLevel = 3
        tree.children[3] = [2, 5]
        tree.roles[5] = kAXToolbarRole
        tree.numbers[5] = hit.id
        tree.parents[5] = 3
        #expect(tree.resolve(hit, via: 3) == host)
        let mutations: [(Tree) -> Void] = [
            { $0.topLevel = 2 }, { $0.foreignNode = 5 }, { $0.numbers[5] = 9 }, { $0.parents[5] = 2 },
            { $0.roles[5] = kAXGroupRole }, { $0.children[3] = [2] }, { $0.numbers[3] = nil }
        ]
        for mutate in mutations {
            let variant = Tree()
            variant.roles = tree.roles
            variant.numbers = tree.numbers
            variant.parents = tree.parents
            variant.children = tree.children
            variant.topLevel = tree.topLevel
            mutate(variant)
            #expect(variant.resolve(hit, via: 3) == nil)
            #expect(variant.inventoryChecks == 0)
        }
    }

    @Test(arguments: [kAXSheetRole, kAXDrawerRole, kAXPopoverRole, kAXHelpTagRole, kAXMenuRole, "AXWebArea"])
    func aToolbarCannotCrossAnotherSurface(role: String) {
        let tree = Tree()
        tree.roles[3] = role
        #expect(tree.resolve(hit) == nil)
        #expect(tree.inventoryChecks == 0)
    }

    @Test func aGenuineWindowOrOrdinaryControlSkipsTheInventory() {
        let direct = Tree()
        direct.numbers[4] = hit.id
        #expect(direct.resolve(hit) == nil)
        #expect(direct.inventoryChecks == 0)
        let control = Tree()
        control.roles[2] = kAXGroupRole
        #expect(control.resolve(hit) == nil)
        #expect(control.inventoryChecks == 0)
    }

    @Test func ambiguousOrBrokenIdentityNeverAuthorizesTheHost() {
        let mutations: [(Tree) -> Void] = [
            { $0.numbers = [0: 9, 2: 9, 4: 9] }, { $0.numbers[3] = 11 }, { $0.numbers[4] = nil },
            { $0.parents[2] = 1 }, { $0.parents[2] = nil }, { $0.foreignNode = 1 },
            { $0.document = false }
        ]
        for mutate in mutations {
            let tree = Tree()
            mutate(tree)
            #expect(tree.resolve(hit) == nil)
            #expect(tree.inventoryChecks == 0)
        }
    }

    @Test func windowStackIsPinnedThroughTheHostWhenItCoversThePoint() throws {
        let binding = try #require(ToolbarWindowBinding(hit: hit, host: host, point: .zero,
                                                      original: [hit, sibling, host]))
        #expect(binding.matchesStack([hit, sibling, host, Window(id: 33, pid: 12)]))
        #expect(!binding.matchesStack([hit, host]))
        #expect(!binding.matchesStack([hit, sibling, Window(id: host.id, pid: 12)]))
        #expect(ToolbarWindowBinding(hit: hit, host: host, point: .zero, original: [host, hit]) == nil)
    }

    @Test func detachedToolbarCanExtendBeyondItsHostFrame() throws {
        let binding = try #require(ToolbarWindowBinding(hit: hit, host: host, point: .zero, original: [hit, sibling]))
        #expect(binding.host == host)
        #expect(binding.matchesStack([hit]))
        #expect(binding.matchesStack([hit, host]))
        #expect(!binding.matchesStack([hit, Window(id: host.id, pid: 12)]))
        #expect(!binding.matchesStack([hit, host, host]))
        #expect(!binding.matchesStack([sibling, hit]))
        #expect(!binding.matchesStack([Window(id: hit.id, pid: 12)]))
        #expect(!binding.matchesStack(nil))
    }

    @Test func aQueuedToolbarCannotTransferToASiblingEvenWhenTheSameHelperStaysAtThePoint() throws {
        let stack = [hit, host, sibling]
        let binding = try #require(ToolbarWindowBinding(hit: hit, host: host, point: .zero, original: stack))
        #expect(binding.stillBound(hitNumber: hit.id, readHost: { host }, readStack: { stack }))
        #expect(!binding.stillBound(hitNumber: hit.id, readHost: { sibling }, readStack: { stack }))
        #expect(!binding.stillBound(hitNumber: hit.id, readHost: { nil }, readStack: { stack }))
        #expect(!binding.stillBound(hitNumber: sibling.id, readHost: {
            Issue.record("An unrelated mouse hit cannot acquire the queued gesture")
            return host
        }, readStack: { stack }))
    }

    @Test func duplicateToolbarOrHostNeverSuppliesTwoPossibleRecipients() throws {
        let original = [hit, sibling, host]
        let binding = try #require(ToolbarWindowBinding(hit: hit, host: host, point: .zero, original: original))
        for extra in [hit, host, Window(id: hit.id, pid: 12), Window(id: host.id, pid: 12)] {
            #expect(!binding.matchesStack(original + [extra]))
            #expect(ToolbarWindowBinding(hit: hit, host: host, point: .zero, original: original + [extra]) == nil)
        }
        #expect(binding.matchesStack(original + [sibling]))
    }
}
