import ApplicationServices
import Testing
@testable import BetterGestures

struct WindowNoValueFocusTests {
    private final class Evidence {
        var frontmost: [WindowRead<Bool>] = [.value(true), .value(true)]
        var focusedElement: WindowRead<Int> = .unavailable(.noValue)
        var focusedWindows: [WindowRead<Int>] = [.value(1), .value(1)]
        var keyRole: WindowRead<String> = .value(kAXWindowRole)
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

        var reader: WindowApplicationFocus<Int> {
            WindowApplicationFocus(frontmost: { self.read("frontmost", self.frontmost.removeFirst()) },
                focusedElement: { self.read("focusedElement", self.focusedElement) },
                focusedWindow: { self.read("focusedWindow", self.focusedWindows.removeFirst()) },
                role: { _ in self.read("role", self.keyRole) },
                subrole: { _ in self.read("subrole", self.subrole) }, modal: { _ in self.read("modal", self.modal) },
                minimized: { _ in self.read("minimized", self.minimized) })
        }

        var resolver: WindowSurfaceResolver<Int> {
            WindowSurfaceResolver(role: { element in .value(element == 2 ? kAXSheetRole : kAXWindowRole) },
                elementAttribute: { _, _ in .unavailable(.unsupported) }, canContinue: { self.current })
        }

        func evaluate(system: WindowRead<Int> = .unavailable(.noValue),
                      matches: (Int) -> Bool = { $0 == 1 }) -> WindowFocusResult {
            WindowFocus.evaluate(matches: { matches($0.element) }, systemFocus: { system }, resolver: resolver,
                applicationFocus: { absence in
                    reader.evaluate(absence: absence, matchesTarget: matches, sameElement: ==, canContinue: { current })
                })
        }
    }

    @Test(arguments: [WindowReadFailure.unsupported, .noValue])
    func aNumberedKeyWindowDoesNotDependOnTheOwnersWindowList(absence: WindowReadFailure) {
        let evidence = Evidence()
        let target = PendingWindowShortcut.Window(id: 501, pid: 41)
        var enumerations = 0
        let result = evidence.evaluate(system: .unavailable(absence), matches: { element in
            WindowGeometry.identifies(target, ownerPID: target.pid, windowNumber: element == 1 ? target.id : 502) {
                enumerations += 1
                return false // This AX server does not implement AXWindows.
            }
        })
        #expect(result == .matched && enumerations == 0)
        #expect(evidence.reads.filter { $0 == "focusedWindow" }.count == (absence == .noValue ? 2 : 1))
    }

    @Test(arguments: [WindowReadFailure.unsupported, .noValue], [false, true])
    func anUnnumberedKeyWindowRequiresUniqueGeometry(absence: WindowReadFailure, unique: Bool) {
        let evidence = Evidence()
        let target = PendingWindowShortcut.Window(id: 501, pid: 41)
        var geometryReads = 0
        let result = evidence.evaluate(system: .unavailable(absence), matches: { _ in
            WindowGeometry.identifies(target, ownerPID: target.pid, windowNumber: nil) {
                geometryReads += 1
                return unique
            }
        })
        #expect(geometryReads == 1)
        #expect(result == (unique ? .matched : .different))
    }

    @Test(arguments: [WindowReadFailure.unsupported, .noValue], [false, true])
    func aMissingWindowListCannotRouteToASiblingOrAnotherOwner(absence: WindowReadFailure, otherOwner: Bool) {
        let target = PendingWindowShortcut.Window(id: 501, pid: 41)
        let evidence = Evidence()
        let result = evidence.evaluate(system: .unavailable(absence), matches: { _ in
            WindowGeometry.identifies(target, ownerPID: otherOwner ? 42 : 41, windowNumber: otherOwner ? 501 : 502) {
                Issue.record("A reported conflicting identity cannot use geometry")
                return true
            }
        })
        #expect(result == .different)
    }

    @Test(arguments: [WindowReadFailure.unsupported, .noValue], [false, true])
    func backgroundFocusOnlyCompletesAfterTheCapturedWindowBecomesKey(absence: WindowReadFailure, isSameProcess: Bool) {
        let evidence = Evidence()
        evidence.frontmost = isSameProcess ? [.value(true), .value(true), .value(true)] : [.value(false), .value(true), .value(true)]
        evidence.focusedWindows = isSameProcess ? [.value(4), .value(1), .value(1)] : [.value(1), .value(1)]
        var activations = 0
        let completed = WindowFocus.ensure(isCurrent: { true }, readFocus: {
            evidence.evaluate(system: .unavailable(absence))
        }, activate: {
            activations += 1
            if !isSameProcess { #expect(evidence.reads == ["frontmost"]) }
            return true
        }, wait: { Issue.record("The second focus observation already identifies the target window") })
        #expect(completed && activations == 1)
    }

    @Test func compatibilityEvidenceHasABoundedReadBudget() {
        let evidence = Evidence()
        #expect(evidence.evaluate() == .matched)
        #expect(evidence.reads == ["frontmost", "focusedElement", "focusedWindow", "role", "subrole", "modal",
                                  "minimized", "focusedWindow", "frontmost"])
    }

    @Test(arguments: [false, true])
    func aForegroundChangeInvalidatesTheCompatibilityProof(changeOnSecondRead: Bool) {
        let evidence = Evidence()
        evidence.frontmost = changeOnSecondRead ? [.value(true), .value(false)] : [.value(false), .value(true)]
        #expect(evidence.evaluate() == .different)
        #expect(evidence.reads.count == (changeOnSecondRead ? 9 : 1))
    }

    @Test(arguments: [false, true])
    func aDifferentSameProcessWindowInvalidatesTheCompatibilityProof(changeOnSecondRead: Bool) {
        let evidence = Evidence()
        evidence.focusedWindows = changeOnSecondRead ? [.value(1), .value(4)] : [.value(4), .value(1)]
        #expect(evidence.evaluate() == .different)
        #expect(evidence.reads.count == (changeOnSecondRead ? 8 : 3))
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
        #expect(evidence.reads.count == 5)
    }

    @Test(arguments: [false, true])
    func modalOrMinimizedWindowsCannotUseAbsentFocusCompatibility(minimized: Bool) {
        let evidence = Evidence()
        if minimized { evidence.minimized = .value(true) } else { evidence.modal = .value(true) }
        #expect(evidence.evaluate() == .different)
        #expect(evidence.reads.count == (minimized ? 7 : 6))
    }

    @Test(arguments: 1...9,
          [WindowReadFailure.unsupported, .noValue, .invalidValue, .timedOut, .axError(AXError.cannotComplete.rawValue)])
    func failedEvidenceReadsStopWithoutAuthorizingTheTarget(read: Int, failure: WindowReadFailure) {
        let evidence = Evidence()
        evidence.failedRead = read
        evidence.failure = failure
        if read == 2, failure == .noValue {
            #expect(evidence.evaluate() == .matched)
            #expect(evidence.reads.count == 9)
        } else {
            #expect(evidence.evaluate() == .unavailable(failure))
            #expect(evidence.reads.count == read)
        }
    }

    @Test(arguments: 1...9)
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

    @Test(arguments: [kAXSheetRole, kAXDrawerRole], [WindowReadFailure.unsupported, .noValue])
    func missingSystemFocusCannotAuthorizeSheetsOrDrawers(role: String, absence: WindowReadFailure) {
        let evidence = Evidence()
        evidence.keyRole = .value(role)
        #expect(evidence.evaluate(system: .unavailable(absence)) == .different)
        #expect(evidence.reads.last == "role")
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
            elementAttribute: { _, _ in .unavailable(.unsupported) }, canContinue: { true })
        let result = WindowFocus.evaluate(matches: { $0.element == 1 }, systemFocus: { .value(1) }, resolver: resolver,
            applicationFocus: { _ in Issue.record("An explicit but unreadable system element cannot use app focus"); return .matched })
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
        evidence.focusedElement = .value(1)
        #expect(evidence.evaluate(system: .unavailable(.unsupported)) == .matched)
        #expect(evidence.reads == ["frontmost", "focusedWindow", "role"])
    }
}
