import ApplicationServices
import WindowFocusKit
import GestureCore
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
        var identity = WindowIdentityMatch.uniqueGeometry
        var onScreen = true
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
                elementAttribute: { _, _ in .unavailable(.unsupported) }, hasDirectChild: { _, _ in .unavailable(.unsupported) },
                canContinue: { self.current })
        }

        func evaluate(system: WindowRead<Int> = .unavailable(.noValue),
                      match: ((Int, Bool) -> WindowIdentityMatch?)? = nil) -> WindowFocusResult {
            let targetMatch = match ?? { element, _ in element == 1 ? self.identity : nil }
            return WindowFocus.evaluate(matches: { targetMatch($0.element, false) != nil }, systemFocus: { system }, resolver: resolver,
                applicationFocus: { absence in
                    reader.evaluate(absence: absence, targetMatch: targetMatch, isOnScreen: {
                        reads.append("onScreen")
                        if reads.count == expiresAfterRead { current = false }
                        return onScreen
                    }, sameElement: ==, canContinue: { current })
                })
        }
    }

    @Test(arguments: [WindowReadFailure.unsupported, .noValue])
    func aNumberedKeyWindowDoesNotDependOnTheOwnersWindowList(absence: WindowReadFailure) {
        let evidence = Evidence()
        let target = PendingWindowShortcut.Window(id: 501, pid: 41)
        var enumerations = 0
        let result = evidence.evaluate(system: .unavailable(absence), match: { element, requiringNumber in
            WindowGeometry.match(target, ownerPID: target.pid, windowNumber: .value(element == 1 ? target.id : 502),
                                 requiringNumber: requiringNumber) {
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
        let result = evidence.evaluate(system: .unavailable(absence), match: { _, requiringNumber in
            WindowGeometry.match(target, ownerPID: target.pid, windowNumber: .unavailable(.noValue), requiringNumber: requiringNumber) {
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
        let result = evidence.evaluate(system: .unavailable(absence), match: { _, requiringNumber in
            WindowGeometry.match(target, ownerPID: otherOwner ? 42 : 41, windowNumber: .value(otherOwner ? 501 : 502),
                                 requiringNumber: requiringNumber) {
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

    @Test func geometryCompatibilityEvidenceHasABoundedReadBudget() {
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
    func unnumberedWindowsRequireAStandardSubrole(subrole: String) {
        let evidence = Evidence()
        evidence.subrole = .value(subrole)
        #expect(evidence.evaluate() == .different)
        #expect(evidence.reads.count == 5)
    }

    @Test(arguments: [false, true])
    func modalOrMinimizedWindowsCannotUseGeometryCompatibility(minimized: Bool) {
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
    func geometryFallbackCannotAuthorizeSheetsOrDrawers(role: String, absence: WindowReadFailure) {
        let evidence = Evidence()
        evidence.keyRole = .value(role)
        #expect(evidence.evaluate(system: .unavailable(absence)) == .different)
        #expect(evidence.reads.last == "role")
    }

    @Test(arguments: [kAXWindowRole, kAXSheetRole])
    func aNumberedVisibleSurfaceDoesNotRequireSubroleOrModalMetadata(role: String) {
        let evidence = Evidence()
        evidence.identity = .numbered
        evidence.keyRole = .value(role)
        evidence.modal = .value(true)
        evidence.subrole = .unavailable(.unsupported)
        #expect(evidence.evaluate() == .matched)
        #expect(evidence.reads == ["frontmost", "focusedElement", "focusedWindow", "role", "minimized",
                                  "onScreen", "focusedWindow", "frontmost", "onScreen"])
    }

    @Test(arguments: [WindowReadFailure.unsupported, .noValue], [false, true])
    func missingMinimizedMetadataRequiresPositiveVisibility(reason: WindowReadFailure, visible: Bool) {
        let evidence = Evidence()
        evidence.identity = .numbered
        evidence.minimized = .unavailable(reason)
        evidence.onScreen = visible
        #expect(evidence.evaluate() == (visible ? .matched : .targetUnavailable))
        #expect(evidence.reads.contains("onScreen"))
    }

    @Test(arguments: [WindowReadFailure.invalidValue, .timedOut, .axError(AXError.cannotComplete.rawValue)])
    func failedMinimizedReadsCannotUseVisibility(reason: WindowReadFailure) {
        let evidence = Evidence()
        evidence.identity = .numbered
        evidence.minimized = .unavailable(reason)
        #expect(evidence.evaluate() == .unavailable(reason))
        #expect(evidence.reads.last == "minimized")
    }

    @Test(arguments: [WindowReadFailure.unsupported, .noValue], [kAXWindowRole, kAXSheetRole, kAXDrawerRole, kAXTextFieldRole])
    func onlyNumberedNoValueCanAddSheetFocus(absence: WindowReadFailure, role: String) {
        let evidence = Evidence()
        evidence.identity = .numbered
        evidence.keyRole = .value(role)
        let accepted = role == kAXWindowRole || (absence == .noValue && role == kAXSheetRole)
        #expect(evidence.evaluate(system: .unavailable(absence)) == (accepted ? .matched : .different))
    }

    @Test(arguments: [nil, CGWindowID(502)])
    func aLostOrChangedNumberOnTheSecondReadDoesNotEnumerateWindows(second: CGWindowID?) {
        let evidence = Evidence()
        let target = PendingWindowShortcut.Window(id: 501, pid: 41)
        var observations = 0
        var geometryReads = 0
        let result = evidence.evaluate(match: { _, requiringNumber in
            observations += 1
            return WindowGeometry.match(target, ownerPID: target.pid,
                                        windowNumber: observations == 1 ? .value(target.id) : second.map { .value($0) } ?? .unavailable(.noValue),
                                        requiringNumber: requiringNumber) {
                geometryReads += 1
                return true
            }
        })
        #expect(result == .different)
        #expect(observations == 2 && evidence.reads.last == "focusedWindow")
        #expect(geometryReads == 0)
    }

    @Test(arguments: [false, true])
    func aFocusOrForegroundChangeAfterVisibilityInvalidatesTheNumberedProof(foreground: Bool) {
        let evidence = Evidence()
        evidence.identity = .numbered
        if foreground { evidence.frontmost = [.value(true), .value(false)] }
        else { evidence.focusedWindows = [.value(1), .value(4)] }
        #expect(evidence.evaluate() == .different)
        #expect(evidence.reads.contains("onScreen"))
        #expect(evidence.reads.last == (foreground ? "frontmost" : "focusedWindow"))
    }

    @Test(arguments: 1...9)
    func aLateResultCannotAuthorizeANumberedTarget(read: Int) {
        let evidence = Evidence()
        evidence.identity = .numbered
        evidence.expiresAfterRead = read
        #expect(evidence.evaluate() == .unavailable(.timedOut))
        #expect(evidence.reads.count == read)
    }

    enum Rejection: CaseIterable {
        case sibling, otherOwner, changedNumber, parentOfFocusedSheet, unsupportedSheet, drawer
        case geometryPanel, geometryModal, geometrySheet, ambiguousGeometry
        case changedWindow, changedFrontmost, conflictingAppElement, expired
        case minimized, hidden, failedMinimizedRead, invalidMinimizedValue

        func observe() -> WindowFocusResult {
            let evidence = Evidence()
            evidence.identity = .numbered
            switch self {
            case .sibling, .otherOwner, .changedNumber, .ambiguousGeometry:
                let target = PendingWindowShortcut.Window(id: 501, pid: 41)
                return evidence.evaluate(match: { _, requiringNumber in
                    let owner = self == .otherOwner ? 42 : target.pid
                    var number: CGWindowID? = target.id
                    if self == .sibling || (self == .changedNumber && requiringNumber) { number = 502 }
                    if self == .ambiguousGeometry { number = nil }
                    return WindowGeometry.match(target, ownerPID: owner, windowNumber: number.map { .value($0) } ?? .unavailable(.noValue),
                                                requiringNumber: requiringNumber) { false }
                })
            case .parentOfFocusedSheet:
                evidence.keyRole = .value(kAXSheetRole)
                evidence.focusedWindows = [.value(2)]
            case .unsupportedSheet:
                evidence.keyRole = .value(kAXSheetRole)
                return evidence.evaluate(system: .unavailable(.unsupported))
            case .drawer: evidence.keyRole = .value(kAXDrawerRole)
            case .geometryPanel:
                evidence.identity = .uniqueGeometry
                evidence.subrole = .value(kAXSystemDialogSubrole)
            case .geometryModal:
                evidence.identity = .uniqueGeometry
                evidence.modal = .value(true)
            case .geometrySheet:
                evidence.identity = .uniqueGeometry
                evidence.keyRole = .value(kAXSheetRole)
            case .changedWindow: evidence.focusedWindows = [.value(1), .value(2)]
            case .changedFrontmost: evidence.frontmost = [.value(true), .value(false)]
            case .conflictingAppElement: evidence.focusedElement = .value(2)
            case .expired: evidence.expiresAfterRead = 6
            case .minimized: evidence.minimized = .value(true)
            case .hidden: evidence.onScreen = false
            case .failedMinimizedRead: evidence.minimized = .unavailable(.axError(AXError.cannotComplete.rawValue))
            case .invalidMinimizedValue: evidence.minimized = .unavailable(.invalidValue)
            }
            return evidence.evaluate()
        }
    }

    @Test(arguments: Rejection.allCases)
    func rejectedFocusProducesNoKeyboardEvents(reason: Rejection) throws {
        var posted = 0
        let context = ActionContext(excludedBundleIDs: [], frontmostPID: 41, requiresOriginalForeground: false,
                                    isCurrent: { true })
        let result = try ShortcutRouter.postFocusedShortcut(KeyShortcut(parsing: "cmd+w"),
            check: .init(context, .now() + .seconds(1)), heldFlags: { [] }, focus: { current, _ in
                // Exercise both the original check and the fresh one after a request to raise.
                var polling = true
                return WindowFocus.ensure(isCurrent: { current() && polling }, readFocus: reason.observe,
                                          activate: { true }, wait: { polling = false })
            }, trusted: { true }, foreground: { (41, "receiver") }, post: { _ in posted += 1 })
        #expect(result == .focusFailed && posted == 0)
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
            elementAttribute: { _, _ in .unavailable(.unsupported) }, hasDirectChild: { _, _ in .unavailable(.unsupported) },
            canContinue: { true })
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
