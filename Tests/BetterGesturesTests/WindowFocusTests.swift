import ApplicationServices
import Testing
@testable import BetterGestures

struct WindowFocusTests {
    private final class Tree {
        var roles: [Int: WindowRead<String>] = [1: .value(kAXWindowRole), 2: .value(kAXSheetRole),
                                               3: .value(kAXTextFieldRole), 4: .value(kAXWindowRole)]
        var elements: [Int: [String: WindowRead<Int>]] = [:]
        var reads: [String] = []
        var current = true

        var resolver: WindowSurfaceResolver<Int> {
            WindowSurfaceResolver(role: { self.roles[$0] ?? .unavailable(.unsupported) },
                elementAttribute: { element, name in
                    self.reads.append("\(element):\(name)")
                    return self.elements[element]?[name] ?? .unavailable(.unsupported)
                }, canContinue: { self.current })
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
    func aMissingTopLevelCanUseAnExactWindowAttribute(failure: WindowReadFailure) {
        let tree = Tree()
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .unavailable(failure), kAXWindowAttribute: .value(1)]
        guard case .value(let surface) = tree.resolver.surface(containing: 3) else {
            Issue.record("Missing top-level metadata must not hide a window"); return
        }
        #expect(surface.element == 1)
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
        let result = WindowFocus.evaluate(matches: { $0.element == 1 }, isOrdinaryTarget: { true },
            systemFocus: { .value(3) }, resolver: tree.resolver,
            legacyFocus: { Issue.record("A valid system focus must not consult app activation"); return .different })
        var raised = false
        #expect(WindowFocus.ensure(isCurrent: { true }, readFocus: { result },
                                   activate: { raised = true; return true }, wait: {}))
        #expect(result == .matched)
        #expect(!raised)
    }

    @Test func focusedSheetCannotAuthorizeItsMotherEvenWithAStaleAppFocusedWindow() {
        let tree = Tree()
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(2), kAXWindowAttribute: .value(1)]
        let result = WindowFocus.evaluate(matches: { $0.element == 1 }, isOrdinaryTarget: { true },
            systemFocus: { .value(3) }, resolver: tree.resolver,
            legacyFocus: { Issue.record("Explicit sheet focus must override the mother window"); return .matched })
        #expect(result == .different)
        #expect(WindowFocus.evaluate(matches: { $0.element == 2 }, isOrdinaryTarget: { false },
            systemFocus: { .value(3) }, resolver: tree.resolver,
            legacyFocus: { .different }) == .matched)
    }

    @Test func onlyAnUnsupportedSystemFocusInterfaceUsesTheOrdinaryWindowFallback() {
        let tree = Tree()
        var legacyReads = 0
        let legacy = { legacyReads += 1; return WindowFocusResult.matched }
        #expect(WindowFocus.evaluate(matches: { $0.element == 1 }, isOrdinaryTarget: { true },
            systemFocus: { .unavailable(.unsupported) }, resolver: tree.resolver, legacyFocus: legacy) == .matched)
        #expect(legacyReads == 1)
        #expect(WindowFocus.evaluate(matches: { $0.element == 2 }, isOrdinaryTarget: { false },
            systemFocus: { .unavailable(.unsupported) }, resolver: tree.resolver, legacyFocus: legacy)
            == .unavailable(.unsupported))
        #expect(legacyReads == 1)
    }

    @Test(arguments: [WindowReadFailure.noValue, .timedOut, .invalidValue, .axError(AXError.cannotComplete.rawValue)])
    func absentOrFailedSystemFocusDoesNotUseTheAppFallback(failure: WindowReadFailure) {
        let tree = Tree()
        #expect(WindowFocus.evaluate(matches: { $0.element == 1 }, isOrdinaryTarget: { true },
            systemFocus: { .unavailable(failure) }, resolver: tree.resolver,
            legacyFocus: { Issue.record("Only explicitly unsupported reads allow compatibility fallback"); return .matched })
            == .unavailable(failure))
    }

    @Test func aSiblingNeedsARealFocusChangeBeforeSending() {
        let tree = Tree()
        var current = 4
        var activations = 0
        let read = {
            WindowFocus.evaluate(matches: { $0.element == 1 }, isOrdinaryTarget: { true },
                systemFocus: { .value(current) }, resolver: tree.resolver, legacyFocus: { .matched })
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
