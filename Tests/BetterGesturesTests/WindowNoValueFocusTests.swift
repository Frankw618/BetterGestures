import ApplicationServices
import Testing
@testable import BetterGestures

struct WindowNoValueFocusTests {
    private final class Evidence {
        var frontmost: [WindowRead<Bool>] = [.value(true), .value(true)]
        var focusedElement: WindowRead<Int> = .unavailable(.noValue)
        var focusedWindows: [WindowRead<Int>] = [.value(1), .value(1)]
        var subrole: WindowRead<String> = .value(kAXStandardWindowSubrole)
        var modal: WindowRead<Bool> = .value(false)
        var minimized: WindowRead<Bool> = .value(false)
        var current = true
        var reads: [String] = []
        var failedRead: Int?
        var failure = WindowReadFailure.axError(AXError.cannotComplete.rawValue)
        var expiresAfterRead: Int?

        private func read<Value>(_ name: String, _ result: @autoclosure () -> WindowRead<Value>) -> WindowRead<Value> {
            reads.append(name)
            if reads.count == expiresAfterRead { current = false }
            if reads.count == failedRead { return .unavailable(failure) }
            return result()
        }

        var reader: WindowNoValueFocus<Int> {
            WindowNoValueFocus(frontmost: { self.read("frontmost", self.frontmost.removeFirst()) },
                focusedElement: { self.read("focusedElement", self.focusedElement) },
                focusedWindow: { self.read("focusedWindow", self.focusedWindows.removeFirst()) },
                subrole: { self.read("subrole", self.subrole) }, modal: { self.read("modal", self.modal) },
                minimized: { self.read("minimized", self.minimized) })
        }

        var resolver: WindowSurfaceResolver<Int> {
            WindowSurfaceResolver(role: { element in .value(element == 2 ? kAXSheetRole : kAXWindowRole) },
                elementAttribute: { _, _ in .unavailable(.unsupported) }, sameElement: ==, canContinue: { self.current })
        }

        func evaluate(system: WindowRead<Int> = .unavailable(.noValue), kind: WindowSurfaceKind = .window,
                      legacy: () -> WindowFocusResult = { .unavailable(.unsupported) }) -> WindowFocusResult {
            WindowFocus.evaluate(target: WindowSurface(element: 1, kind: kind), systemFocus: { system },
                resolver: resolver, legacyFocus: legacy,
                noValueFocus: { self.reader.evaluate(target: 1, sameElement: ==, canContinue: { self.current }) })
        }
    }

    @Test func anExactOrdinaryKeyWindowCanBeUsedWhenBothFocusedElementsAreAbsent() {
        let evidence = WindowNoValueFocus(frontmost: { .value(true) },
            focusedElement: { WindowRead<Int>.unavailable(.noValue) }, focusedWindow: { .value(1) },
            subrole: { .value(kAXStandardWindowSubrole) }, modal: { .value(false) }, minimized: { .value(false) })
        let resolver = WindowSurfaceResolver<Int>(role: { _ in .value(kAXWindowRole) },
            elementAttribute: { _, _ in .unavailable(.unsupported) }, sameElement: ==, canContinue: { true })
        let result = WindowFocus.evaluate(target: WindowSurface(element: 1, kind: .window),
            systemFocus: { .unavailable(.noValue) }, resolver: resolver,
            legacyFocus: { Issue.record("Missing focus must not use the unsupported-API fallback"); return .different },
            noValueFocus: { evidence.evaluate(target: 1, sameElement: ==, canContinue: { true }) })
        #expect(result == .matched)
    }

    @Test func compatibilityEvidenceHasABoundedReadBudget() {
        let evidence = Evidence()
        #expect(evidence.evaluate() == .matched)
        #expect(evidence.reads == ["frontmost", "focusedElement", "focusedWindow", "subrole", "modal",
                                  "minimized", "focusedWindow", "frontmost"])
    }

    @Test(arguments: [false, true])
    func aForegroundChangeInvalidatesTheCompatibilityProof(changeOnSecondRead: Bool) {
        let evidence = Evidence()
        evidence.frontmost = changeOnSecondRead ? [.value(true), .value(false)] : [.value(false), .value(true)]
        #expect(evidence.evaluate() == .different)
        #expect(evidence.reads.count == (changeOnSecondRead ? 8 : 1))
    }

    @Test(arguments: [false, true])
    func aDifferentSameProcessWindowInvalidatesTheCompatibilityProof(changeOnSecondRead: Bool) {
        let evidence = Evidence()
        evidence.focusedWindows = changeOnSecondRead ? [.value(1), .value(4)] : [.value(4), .value(1)]
        #expect(evidence.evaluate() == .different)
        #expect(evidence.reads.count == (changeOnSecondRead ? 7 : 3))
    }

    @Test(arguments: [1, 2, 4])
    func anAppFocusedElementCannotBeIgnoredEvenWhenItNamesTheTarget(element: Int) {
        let evidence = Evidence()
        evidence.focusedElement = .value(element)
        #expect(evidence.evaluate() == .different)
        #expect(evidence.reads.count == 2)
    }

    @Test(arguments: [kAXDialogSubrole, kAXSystemDialogSubrole, "AXUnknown"])
    func onlyStandardWindowsUseAbsentFocusCompatibility(subrole: String) {
        let evidence = Evidence()
        evidence.subrole = .value(subrole)
        #expect(evidence.evaluate() == .different)
        #expect(evidence.reads.count == 4)
    }

    @Test(arguments: [false, true])
    func modalOrMinimizedWindowsCannotUseAbsentFocusCompatibility(minimized: Bool) {
        let evidence = Evidence()
        if minimized { evidence.minimized = .value(true) } else { evidence.modal = .value(true) }
        #expect(evidence.evaluate() == .different)
        #expect(evidence.reads.count == (minimized ? 6 : 5))
    }

    @Test(arguments: 1...8,
          [WindowReadFailure.unsupported, .noValue, .invalidValue, .timedOut, .axError(AXError.cannotComplete.rawValue)])
    func failedEvidenceReadsStopWithoutAuthorizingTheTarget(read: Int, failure: WindowReadFailure) {
        let evidence = Evidence()
        evidence.failedRead = read
        evidence.failure = failure
        if read == 2, failure == .noValue {
            #expect(evidence.evaluate() == .matched)
            #expect(evidence.reads.count == 8)
        } else {
            #expect(evidence.evaluate() == .unavailable(failure))
            #expect(evidence.reads.count == read)
        }
    }

    @Test(arguments: 1...8)
    func anExpiredReadCannotAuthorizeOrContinueTheCompatibilityProof(read: Int) {
        let evidence = Evidence()
        evidence.expiresAfterRead = read
        #expect(evidence.evaluate() == .unavailable(.timedOut))
        #expect(evidence.reads.count == read)
    }

    @Test func anAlreadyExpiredProofDoesNotQueryTheApplication() {
        let evidence = Evidence()
        evidence.current = false
        #expect(evidence.evaluate() == .unavailable(.timedOut))
        #expect(evidence.reads.isEmpty)
    }

    @Test(arguments: [WindowSurfaceKind.sheet, .drawer])
    func missingSystemFocusDoesNotAuthorizeSheetsOrDrawers(kind: WindowSurfaceKind) {
        let evidence = Evidence()
        #expect(evidence.evaluate(kind: kind) == .unavailable(.noValue))
        #expect(evidence.reads.isEmpty)
    }

    @Test(arguments: [1, 2, 4])
    func explicitSystemFocusDoesNotReadNoValueCompatibilityEvidence(element: Int) {
        let evidence = Evidence()
        #expect(evidence.evaluate(system: .value(element)) == (element == 1 ? .matched : .different))
        #expect(evidence.reads.isEmpty)
    }

    @Test func failedResolutionOfAnExplicitSystemElementCannotUseEitherFallback() {
        let evidence = Evidence()
        let resolver = WindowSurfaceResolver<Int>(role: { _ in .unavailable(.noValue) },
            elementAttribute: { _, _ in .unavailable(.unsupported) }, sameElement: ==, canContinue: { true })
        let result = WindowFocus.evaluate(target: WindowSurface(element: 1, kind: .window),
            systemFocus: { .value(1) }, resolver: resolver,
            legacyFocus: { Issue.record("An explicit but unreadable system element cannot use legacy focus"); return .matched },
            noValueFocus: { evidence.reader.evaluate(target: 1, sameElement: ==, canContinue: { true }) })
        #expect(result == .unavailable(.noValue))
        #expect(evidence.reads.isEmpty)
    }

    @Test(arguments: [WindowReadFailure.timedOut, .invalidValue, .axError(AXError.cannotComplete.rawValue)])
    func failedSystemFocusDoesNotReadNoValueCompatibilityEvidence(failure: WindowReadFailure) {
        let evidence = Evidence()
        #expect(evidence.evaluate(system: .unavailable(failure)) == .unavailable(failure))
        #expect(evidence.reads.isEmpty)
    }

    @Test func anUnsupportedSystemFocusAPIKeepsItsExistingSeparateFallback() {
        let evidence = Evidence()
        var legacyReads = 0
        #expect(evidence.evaluate(system: .unavailable(.unsupported), legacy: {
            legacyReads += 1
            return .matched
        }) == .matched)
        #expect(legacyReads == 1)
        #expect(evidence.reads.isEmpty)
    }
}
