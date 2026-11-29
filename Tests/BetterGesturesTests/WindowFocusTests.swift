import ApplicationServices
import Testing
@testable import BetterGestures

struct WindowFocusTests {
    private final class Tree {
        var roles: [Int: WindowRead<String>] = [1: .value(kAXWindowRole), 2: .value(kAXSheetRole),
                                               3: .value(kAXTextFieldRole), 4: .value(kAXWindowRole)]
        var elements: [Int: [String: WindowRead<Int>]] = [:]
        var children: [Int: WindowRead<[Int]>] = [:]
        var reads: [String] = []
        var expireOnRead: String?
        var current = true

        var resolver: WindowSurfaceResolver<Int> {
            WindowSurfaceResolver(role: { self.roles[$0] ?? .unavailable(.unsupported) },
                elementAttribute: { element, name in
                    self.reads.append("\(element):\(name)")
                    if self.reads.last == self.expireOnRead { self.current = false }
                    return self.elements[element]?[name] ?? .unavailable(.unsupported)
                }, hasDirectChild: { window, child in
                    self.reads.append("\(window):\(kAXChildrenAttribute)")
                    switch self.children[window] ?? .unavailable(.unsupported) {
                    case .value(let children): return .value(children.contains(child))
                    case .unavailable(let reason): return .unavailable(reason)
                    }
                }, canContinue: { self.current })
        }

        func focusMatches(_ target: Int) -> WindowFocusResult {
            WindowFocus.evaluate(matches: { $0.element == target }, systemFocus: { .value(3) }, resolver: resolver,
                                 applicationFocus: { _ in Issue.record("Explicit focus cannot use app fallback"); return .matched })
        }
    }

    @Test func topLevelIdentifiesAControlWithoutAnAXWindowAttribute() {
        let tree = Tree()
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(1)]
        guard case .value(let surface) = tree.resolver.surface(containing: 3) else {
            Issue.record("The top-level window must resolve"); return
        }
        #expect(surface.element == 1 && surface.kind == .window)
        #expect(tree.reads == ["3:\(kAXTopLevelUIElementAttribute)"])
    }

    @Test func aSheetIsNeverReplacedByItsContainingWindow() {
        let tree = Tree()
        tree.elements[2] = [kAXTopLevelUIElementAttribute: .value(1), kAXWindowAttribute: .value(1)]
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(2), kAXWindowAttribute: .value(1)]
        for element in [2, 3] {
            guard case .value(let surface) = tree.resolver.surface(containing: element) else {
                Issue.record("The sheet must resolve"); return
            }
            #expect(surface.element == 2 && surface.kind == .sheet)
        }
        #expect(!tree.reads.contains("3:\(kAXWindowAttribute)"))
        #expect(!tree.reads.contains("2:\(kAXWindowAttribute)"))
    }

    @Test(arguments: [WindowReadFailure.unsupported, .noValue])
    func aMissingTopLevelCanUseAWindowThatConfirmsTheMissingParentEdge(failure: WindowReadFailure) {
        let tree = Tree()
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .unavailable(failure), kAXWindowAttribute: .value(1)]
        tree.children[1] = .value([3])
        guard case .value(let surface) = tree.resolver.surface(containing: 3) else {
            Issue.record("Missing top-level metadata must not hide a window"); return
        }
        #expect(surface.element == 1)
    }

    @Test(arguments: [kAXWindowRole, kAXSheetRole, kAXDrawerRole])
    func missingTopLevelUsesTheNearestSurfaceInTheParentChain(role: String) {
        let tree = Tree()
        tree.roles[5] = .value(kAXGroupRole)
        tree.roles[2] = .value(role)
        tree.elements[3] = [kAXParentAttribute: .value(5), kAXWindowAttribute: .value(1)]
        tree.elements[5] = [kAXParentAttribute: .value(2)]
        tree.elements[2] = [kAXParentAttribute: .value(1)]
        #expect(tree.focusMatches(2) == .matched)
        #expect(tree.focusMatches(1) == .different)
        #expect(!tree.reads.contains("3:\(kAXWindowAttribute)"))
    }

    @Test func aContainingWindowCanConfirmAPartialParentChain() {
        let tree = Tree()
        tree.roles[5] = .value(kAXGroupRole)
        tree.elements[3] = [kAXParentAttribute: .value(5), kAXWindowAttribute: .value(1)]
        tree.children[1] = .value([5])
        #expect(tree.focusMatches(1) == .matched)
    }

    @Test(arguments: [kAXSheetRole, kAXDrawerRole])
    func anUnresolvedChildCannotAuthorizeTheMotherOfAnAttachedSurface(role: String) {
        let tree = Tree()
        tree.roles[2] = .value(role)
        tree.elements[3] = [kAXWindowAttribute: .value(1)]
        tree.children[1] = .value([2])
        #expect(tree.focusMatches(1) == .unavailable(.invalidValue))
        tree.children[1] = .unavailable(.unsupported)
        #expect(tree.focusMatches(1) == .unavailable(.unsupported))
    }

    @Test(arguments: [WindowReadFailure.invalidValue, .axError(AXError.cannotComplete.rawValue)])
    func aFailedParentReadCannotFallBackToAWindow(failure: WindowReadFailure) {
        let tree = Tree()
        tree.elements[3] = [kAXParentAttribute: .unavailable(failure), kAXWindowAttribute: .value(1)]
        tree.children[1] = .value([3])
        #expect(tree.focusMatches(1) == .unavailable(failure))
        #expect(!tree.reads.contains("3:\(kAXWindowAttribute)"))
    }

    @Test func cyclesAndExcessiveParentDepthAreRejected() {
        let tree = Tree()
        tree.elements[3] = [kAXParentAttribute: .value(3), kAXWindowAttribute: .value(1)]
        #expect(tree.focusMatches(1) == .unavailable(.invalidValue))
        for id in 3...50 {
            tree.roles[id] = .value(kAXGroupRole)
            tree.elements[id] = [kAXParentAttribute: .value(id + 1), kAXWindowAttribute: .value(1)]
        }
        tree.reads.removeAll()
        #expect(tree.focusMatches(1) == .unavailable(.invalidValue))
        #expect(tree.reads.count == 33 && !tree.reads.contains("3:\(kAXWindowAttribute)"))
    }

    @Test func expiryDuringParentReadCannotAuthorizeAnyContainingWindow() {
        let tree = Tree()
        tree.elements[3] = [kAXParentAttribute: .value(2), kAXWindowAttribute: .value(1)]
        tree.expireOnRead = "3:\(kAXParentAttribute)"
        #expect(tree.focusMatches(2) == .unavailable(.timedOut))
        #expect(tree.reads.last == tree.expireOnRead)
    }

    @Test(arguments: [WindowReadFailure.timedOut, .invalidValue, .axError(AXError.cannotComplete.rawValue)])
    func failedTopLevelReadsCannotFallBackToAPotentiallyStaleWindow(failure: WindowReadFailure) {
        let tree = Tree()
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .unavailable(failure), kAXWindowAttribute: .value(1)]
        guard case .unavailable(let actual) = tree.resolver.surface(containing: 3) else {
            Issue.record("Failed top-level read must not authorize the containing window"); return
        }
        #expect(actual == failure)
        #expect(tree.reads == ["3:\(kAXTopLevelUIElementAttribute)"])
    }

    @Test func aTopLevelThatIsNotASurfaceCannotFallBack() {
        let tree = Tree()
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(3), kAXWindowAttribute: .value(1)]
        guard case .unavailable(.invalidValue) = tree.resolver.surface(containing: 3) else {
            Issue.record("Malformed top-level value must stop resolution"); return
        }
        #expect(tree.reads.count == 1)
    }

    @Test func systemFocusAcceptsTheExactPanelWithoutConsultingTheForegroundApp() {
        let tree = Tree()
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(1)]
        let result = WindowFocus.evaluate(matches: { $0.element == 1 },
            systemFocus: { .value(3) }, resolver: tree.resolver,
            applicationFocus: { _ in Issue.record("A valid system focus must not consult app activation"); return .different })
        var raised = false
        #expect(WindowFocus.ensure(isCurrent: { true }, readFocus: { result },
                                   activate: { raised = true; return true }, wait: {}))
        #expect(result == .matched)
        #expect(!raised)
    }

    @Test func focusedSheetCannotAuthorizeItsMotherEvenWithAStaleAppFocusedWindow() {
        let tree = Tree()
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(2), kAXWindowAttribute: .value(1)]
        let result = WindowFocus.evaluate(matches: { $0.element == 1 },
            systemFocus: { .value(3) }, resolver: tree.resolver,
            applicationFocus: { _ in Issue.record("Explicit sheet focus must override the mother window"); return .matched })
        #expect(result == .different)
        #expect(WindowFocus.evaluate(matches: { $0.element == 2 },
            systemFocus: { .value(3) }, resolver: tree.resolver,
            applicationFocus: { _ in .different }) == .matched)
    }

    @Test(arguments: [WindowReadFailure.unsupported, .noValue])
    func onlyExplicitlyMissingSystemFocusUsesTheApplicationWindow(failure: WindowReadFailure) {
        let tree = Tree()
        var reads: [WindowReadFailure] = []
        let result = WindowFocus.evaluate(matches: { $0.element == 1 },
            systemFocus: { .unavailable(failure) }, resolver: tree.resolver, applicationFocus: { absence in
                reads.append(absence)
                return .matched
            })
        #expect(result == .matched && reads == [failure])
    }

    @Test(arguments: [WindowReadFailure.timedOut, .invalidValue, .axError(AXError.cannotComplete.rawValue)])
    func failedSystemFocusDoesNotUseTheAppFallback(failure: WindowReadFailure) {
        let tree = Tree()
        #expect(WindowFocus.evaluate(matches: { $0.element == 1 },
            systemFocus: { .unavailable(failure) }, resolver: tree.resolver,
            applicationFocus: { _ in Issue.record("Only explicitly missing focus allows compatibility fallback"); return .matched })
            == .unavailable(failure))
    }

    @Test func aSiblingNeedsARealFocusChangeBeforeSending() {
        let tree = Tree()
        var current = 4
        var activations = 0
        let read = {
            WindowFocus.evaluate(matches: { $0.element == 1 },
                systemFocus: { .value(current) }, resolver: tree.resolver, applicationFocus: { _ in .matched })
        }
        #expect(WindowFocus.ensure(isCurrent: { true }, readFocus: read,
            activate: { activations += 1; current = 1; return true }, wait: {}))
        #expect(activations == 1)
    }

    @Test func expirationPreventsResolutionAndActivation() {
        let tree = Tree()
        tree.current = false
        guard case .unavailable(.timedOut) = tree.resolver.surface(containing: 3) else {
            Issue.record("Expired read must stop before querying AX"); return
        }
        #expect(tree.reads.isEmpty)
        #expect(!WindowFocus.ensure(isCurrent: { false }, readFocus: { .matched },
            activate: { Issue.record("Expired gesture cannot activate a window"); return true }, wait: {}))
    }

    @Test(arguments: [WindowReadFailure.noValue, .axError(AXError.cannotComplete.rawValue)])
    func shortSystemQueriesRestoreTheNormalTimeoutEvenWhenTheReadFails(failure: WindowReadFailure) {
        var timeouts: [Float] = []
        let result: WindowRead<Int> = WindowSystemQuery.read(remainingSeconds: 0.035,
            setTimeout: { timeouts.append($0); return true }, isCurrent: { true },
            read: { .unavailable(failure) })
        guard case .unavailable(let actual) = result else { Issue.record("Expected read failure"); return }
        #expect(actual == failure)
        #expect(timeouts == [0.035, 0.15])
    }

    @Test func aSystemReadFinishingAfterTheDeadlineCannotReturnAMatch() {
        var current = true
        var timeouts: [Float] = []
        let result: WindowRead<Int> = WindowSystemQuery.read(remainingSeconds: 0.025,
            setTimeout: { timeouts.append($0); return true }, isCurrent: { current },
            read: { current = false; return .value(1) })
        guard case .unavailable(.timedOut) = result else { Issue.record("Late match must expire"); return }
        #expect(timeouts == [0.025, 0.15])
    }

    @Test func aNormalBudgetAlsoRestoresATimeoutShortenedByAnInnerRead() {
        var timeouts: [Float] = []
        let result: WindowRead<Int> = WindowSystemQuery.read(remainingSeconds: 0.150001,
            setTimeout: { timeouts.append($0); return true }, isCurrent: { true },
            read: { timeouts.append(0.149); return .value(1) })
        guard case .value(1) = result else { Issue.record("Expected the value within budget"); return }
        #expect(timeouts == [0.15, 0.149, 0.15])
    }
}
