import ApplicationServices
import WindowFocusKit
import Testing
import os
@testable import BetterGestures

struct WindowFocusTests {
    @Test func coordinatorHandsWindowWorkToMainAndResumesOnItsOwnQueue() async {
        let queue = DispatchQueue(label: "test.local-window-coordinator")
        let main = await withCheckedContinuation { completion in
            queue.async {
                dispatchPrecondition(condition: .notOnQueue(.main))
                let request = MainWindowRequest(deadline: .now() + .seconds(2), isCurrent: { true })
                let ranOnMain = request.onMain { Thread.isMainThread }
                dispatchPrecondition(condition: .onQueue(queue))
                completion.resume(returning: ranOnMain)
            }
        }
        #expect(main == true)
    }

    @MainActor @Test func mainWindowCallsDoNotRequeueOrOutliveTheirDeadline() {
        let direct = MainWindowRequest(deadline: .now() + .seconds(1), isCurrent: { true })
        #expect(direct.onMain { Thread.isMainThread } == true)
        let expired = MainWindowRequest(deadline: .now() - .milliseconds(1), isCurrent: { true })
        let cancelled = MainWindowRequest(deadline: .now() + .seconds(1), isCurrent: { false })
        for request in [expired, cancelled] {
            let result: Bool? = request.onMain {
                Issue.record("A retired request tried to order a window")
                return true
            }
            #expect(result == nil)
            let activated = request.activate(reportWrite: { Issue.record("A retired request claimed a write") }) {
                Issue.record("A retired request tried to prepare a write")
                return .unavailable
            }
            #expect(!activated)
        }
    }

    @MainActor @Test func localWindowNoOpPreservesCloseReturn() {
        let request = MainWindowRequest(deadline: .now() + .seconds(1), isCurrent: { true })
        var reports = 0
        let missing = request.activate(reportWrite: { reports += 1 }) { .unavailable }
        let alreadyKey = request.activate(reportWrite: { reports += 1 }) { .alreadyKey }
        #expect(!missing && alreadyKey)
        #expect(reports == 0)
        let ordered = request.activate(reportWrite: { reports += 1 }) { .makeKey {} }
        #expect(ordered && reports == 1)
    }

    @Test(arguments: [true, false])
    func localActivationReportsOnlyAWriteThatBeatCancellation(cancelFirst: Bool) async {
        let queue = DispatchQueue(label: "test.local-window-cancellation")
        let current = OSAllocatedUnfairLock(initialState: true)
        let cancelAfterRead = OSAllocatedUnfairLock(initialState: false)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let retired = DispatchSemaphore(value: 0)
        @Sendable func cancelAndWait() {
            current.withLock { $0 = false }
            #expect(retired.wait(timeout: .now() + .seconds(2)) == .success)
        }
        let outcome: (Bool, Int) = await withCheckedContinuation { completion in
            queue.async {
                let request = MainWindowRequest(deadline: .now() + .seconds(2)) {
                    let live = current.withLock { $0 }
                    // Simulate preemption after the last successful validity
                    // read but before makeKeyAndOrderFront can start.
                    if live, Thread.isMainThread, cancelAfterRead.withLock({ $0 }) { cancelAndWait() }
                    return live
                }
                var reports = 0
                let result = request.activate(reportWrite: {
                    dispatchPrecondition(condition: .onQueue(queue))
                    reports += 1
                }) {
                    cancelAfterRead.withLock { $0 = cancelFirst }
                    return .makeKey {
                        dispatchPrecondition(condition: .onQueue(.main))
                        writes.withLock { $0 += 1 }
                        // Or lose the request after AppKit has already started.
                        if !cancelFirst { cancelAndWait() }
                    }
                }
                retired.signal()
                let count = reports
                // Read the counts only after the main block has also finished.
                DispatchQueue.main.async { completion.resume(returning: (result, count)) }
            }
        }
        #expect(!outcome.0)
        #expect(outcome.1 == (cancelFirst ? 0 : 1))
        #expect(writes.withLock { $0 } == outcome.1)
    }

    @Test func anUnavailableLocalWindowCannotFallThroughToBackgroundAccessibility() async {
        let passed = await Task.detached {
            let local = PointerWindow(target: .init(id: .max, pid: getpid()),
                                      until: .now() + .seconds(2), canContinue: { true })
            guard !local.isFocused() else { return false }
            return !local.focus(while: { true }, permitsActivation: {
                Issue.record("A missing local window cannot be activated")
                return false
            }, willWrite: { _ in Issue.record("Unexpected local activation") },
               missingSurface: { Issue.record("Local windows never fall back to a remote toolbar") })
        }.value
        #expect(passed)
    }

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

    @Test(arguments: [kAXWindowRole, kAXSheetRole, kAXDrawerRole])
    func aTopLevelGroupInTheResponderChainResolvesOnlyTheNearestSurface(role: String) {
        let tree = Tree()
        tree.roles[5] = .value(kAXGroupRole)
        tree.roles[6] = .value(kAXToolbarRole)
        tree.roles[2] = .value(role)
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(5), kAXWindowAttribute: .value(5),
                            kAXParentAttribute: .value(6)]
        tree.elements[6] = [kAXParentAttribute: .value(5)]
        tree.elements[5] = [kAXParentAttribute: .value(2)]
        tree.elements[2] = [kAXParentAttribute: .value(1)]
        #expect(tree.focusMatches(2) == .matched)
        #expect(tree.focusMatches(1) == .different)
        #expect(!tree.reads.contains("2:\(kAXParentAttribute)"))
    }

    @Test func aSeparateTopLevelGroupCannotAuthorizeItsOwnOrASharedWindow() {
        let tree = Tree()
        tree.roles[5] = .value(kAXGroupRole)
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(5), kAXParentAttribute: .value(1)]
        tree.elements[5] = [kAXParentAttribute: .value(1)]
        #expect(tree.focusMatches(1) == .unavailable(.invalidValue))
        tree.elements[5] = [kAXParentAttribute: .value(4)]
        #expect(tree.focusMatches(1) == .unavailable(.invalidValue))
        #expect(tree.focusMatches(4) == .unavailable(.invalidValue))
    }

    @Test(arguments: [3, 5])
    func brokenTopLevelGroupChainsCannotUseAXWindow(node: Int) {
        let tree = Tree()
        tree.roles[5] = .value(kAXGroupRole)
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(5), kAXParentAttribute: .value(5),
                            kAXWindowAttribute: .value(1)]
        tree.elements[5] = [kAXParentAttribute: .value(1), kAXWindowAttribute: .value(1)]
        tree.children[1] = .value([3, 5])
        for failure in [WindowReadFailure.noValue, .unsupported, .axError(AXError.cannotComplete.rawValue)] {
            tree.elements[node]?[kAXParentAttribute] = .unavailable(failure)
            #expect(tree.focusMatches(1) == .unavailable(failure))
        }
        tree.elements[node]?[kAXParentAttribute] = .value(node)
        #expect(tree.focusMatches(1) == .unavailable(.invalidValue))
        tree.elements[node]?[kAXParentAttribute] = .value(1)
        tree.expireOnRead = "\(node):\(kAXParentAttribute)"
        #expect(tree.focusMatches(1) == .unavailable(.timedOut))
        #expect(!tree.reads.contains(where: { $0.hasSuffix(":\(kAXWindowAttribute)") }))
    }

    @Test(arguments: [kAXApplicationRole, kAXSystemWideRole, kAXMenuRole, kAXMenuBarRole, kAXPopoverRole, kAXHelpTagRole])
    func topLevelGroupProofStopsAtAnApplicationRootOrTransientSurface(role: String) {
        let tree = Tree()
        tree.roles[5] = .value(kAXGroupRole)
        tree.roles[6] = .value(role)
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(5), kAXParentAttribute: .value(5)]
        tree.elements[5] = [kAXParentAttribute: .value(6)]
        tree.elements[6] = [kAXParentAttribute: .value(1)]
        #expect(tree.focusMatches(1) == .unavailable(.invalidValue))
        #expect(!tree.reads.contains("6:\(kAXParentAttribute)"))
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

    @Test func hoverPreservesTheExactKeyPanelOfAnotherAppButStillFocusesItsSibling() {
        let tree = Tree()
        tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(1)]
        let hover = OverviewFocus.Trigger.hover(.zero)
        for target in [1, 4] {
            var activations = 0
            let matched = WindowFocus.ensure(isCurrent: { true },
                initiallyDifferent: hover.forcesAppActivation(foreground: 11, target: 22),
                readFocus: { tree.focusMatches(target) }, activate: {
                    activations += 1
                    tree.elements[3] = [kAXTopLevelUIElementAttribute: .value(target)]
                    return true
                }, beforeRetry: { _ in false }, wait: { Issue.record("Unexpected retry") })
            #expect(matched)
            #expect(activations == (target == 1 ? 0 : 1))
        }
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

    @Test(arguments: [WindowReadFailure.timedOut, .axError(AXError.apiDisabled.rawValue)], [true, false])
    func terminalFocusFailureCannotStartOrContinueActivation(reason: WindowReadFailure, alreadyRequested: Bool) {
        var steps: [WindowFocusResult] = [.unavailable(reason), .matched]
        if alreadyRequested { steps.insert(.different, at: 0) }
        var writes = 0, waits = 0
        let matched = WindowFocus.ensure(isCurrent: { true }, readFocus: { steps.removeFirst() },
            activate: { writes += 1; return true }, wait: { waits += 1 })
        #expect(!matched)
        #expect(writes == (alreadyRequested ? 1 : 0))
        #expect(waits == 0)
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
    func shortSystemQueriesPreserveFailureAndUseAStableProcessTimeout(failure: WindowReadFailure) {
        let timeouts = OSAllocatedUnfairLock(initialState: [Float]())
        let system = WindowSystemQuery { value in timeouts.withLock { $0.append(value) }; return true }
        for _ in 0..<2 {
            let result: WindowRead<Int> = system.read(until: .now() + .milliseconds(120), while: { true }) {
                .unavailable(failure)
            }
            guard case .unavailable(let actual) = result else { Issue.record("Expected read failure"); return }
            #expect(actual == failure)
        }
        #expect(timeouts.withLock { $0 } == [0.15])
    }

    @Test func failingToSetTheSystemBoundPreventsReadingAndAllowsRetry() {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let system = WindowSystemQuery { _ in count.withLock { $0 += 1; return $0 > 1 } }
        let failed = system.read(until: .now() + .seconds(1), while: { true }) {
            Issue.record("An unbounded query cannot start")
            return .value(1)
        }
        guard case .unavailable(.axError(AXError.cannotComplete.rawValue)) = failed else {
            Issue.record("Expected a transport failure"); return
        }
        let retried = system.read(until: .now() + .seconds(1), while: { true }) { .value(2) }
        guard case .value(2) = retried else { Issue.record("Expected successful retry"); return }
        #expect(count.withLock { $0 } == 2)
    }

    @Test(arguments: [120, 500])
    func aSystemReadFinishingAfterCancellationCannotReturnAMatch(milliseconds: Int) {
        let current = OSAllocatedUnfairLock(initialState: true)
        let system = WindowSystemQuery { _ in true }
        let result = system.read(until: .now() + .milliseconds(milliseconds),
                                 while: { current.withLock { $0 } }) {
            current.withLock { $0 = false }
            return .value(1)
        }
        guard case .unavailable(.timedOut) = result else { Issue.record("Late match must expire"); return }
    }

    @Test func aTimedOutReadCannotHoldUpOtherQueriesOrReplaceTheirResult() throws {
        let started = DispatchSemaphore(value: 0)
        let unblock = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let timeouts = OSAllocatedUnfairLock(initialState: [Float]())
        let system = WindowSystemQuery { value in timeouts.withLock { $0.append(value) }; return true }
        defer { unblock.signal() }
        let expired = system.read(until: .now() + .milliseconds(100), while: { true }) {
            started.signal()
            _ = unblock.wait(timeout: .now() + .seconds(2))
            done.signal()
            return .value(1)
        }
        guard case .unavailable(.timedOut) = expired else { Issue.record("The short query must expire"); return }
        try #require(started.wait(timeout: .now()) == .success)
        for budget in [500, 120] {
            let next = system.read(until: .now() + .milliseconds(budget), while: { true }) { .value(2) }
            guard case .value(2) = next else { Issue.record("A stale query blocked its successor"); return }
        }
        #expect(done.wait(timeout: .now()) == .timedOut)
        unblock.signal()
        try #require(done.wait(timeout: .now() + .seconds(1)) == .success)
        #expect(timeouts.withLock { $0 } == [0.15])
    }

    @Test func aLateWorkerOwnsItsSlotUntilItFinishes() throws {
        let system = WindowSystemQuery(shortReadLimit: 1) { _ in true }
        let started = DispatchSemaphore(value: 0)
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        let expired = system.read(until: .now() + .milliseconds(85), while: { true }) {
            started.signal()
            _ = unblock.wait(timeout: .now() + .seconds(2))
            return .value(1)
        }
        guard case .unavailable(.timedOut) = expired else { Issue.record("Expected timeout"); return }
        try #require(started.wait(timeout: .now()) == .success)

        let refused = system.read(until: .now() + .milliseconds(15), while: { true }) {
            Issue.record("An expired caller cannot start work on the occupied slot")
            return .value(2)
        }
        guard case .unavailable(.timedOut) = refused else { Issue.record("Admission exceeded the limit"); return }
        let direct = system.read(until: .now() + .seconds(1), while: { true }) { .value(3) }
        guard case .value(3) = direct else { Issue.record("Long budgets must bypass admission"); return }

        // Drive cancellation from a monotonic clock, independent of unrelated test workers.
        let cancelAt = DispatchTime.now() + .milliseconds(5)
        let cancelled = system.read(until: .now() + .milliseconds(130), while: { .now() < cancelAt }) {
            Issue.record("Cancelled work entered the reader")
            return .value(4)
        }
        guard case .unavailable(.timedOut) = cancelled else { Issue.record("Cancellation was ignored"); return }

        let releaseAt = DispatchTime.now() + .milliseconds(5)
        let released = OSAllocatedUnfairLock(initialState: false)
        let pending = system.read(until: .now() + .milliseconds(130), while: {
            if DispatchTime.now() >= releaseAt {
                released.withLock { once in
                    if !once { once = true; unblock.signal() }
                }
            }
            return true
        }) { .value(5) }
        #expect(released.withLock { $0 })
        guard case .value(5) = pending else { Issue.record("A live waiter should acquire the released slot"); return }
    }

    @Test func nearExpiredRequestsLeaveCapacityForAFreshShortRead() throws {
        let system = WindowSystemQuery(shortReadLimit: 2) { _ in true }
        let started = DispatchSemaphore(value: 0)
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        let first = system.read(until: .now() + .milliseconds(15), while: { true }) {
            started.signal()
            _ = unblock.wait(timeout: .now() + .seconds(2))
            return .value(1)
        }
        guard case .unavailable(.timedOut) = first else { Issue.record("Expected a late read"); return }
        try #require(started.wait(timeout: .now()) == .success)
        let next = system.read(until: .now() + .milliseconds(10), while: { true }) {
            Issue.record("The last slot must remain available for a fresh read")
            return .value(2)
        }
        guard case .unavailable(.timedOut) = next else { Issue.record("Admission exceeded the short budget"); return }
        let fresh = system.read(until: .now() + .milliseconds(100), while: { true }) { .value(3) }
        guard case .value(3) = fresh else { Issue.record("The new query could not acquire the last slot"); return }
    }

    @Test func expiryDuringWindowIdentityReadCannotEstablishFocus() {
        let tree = Tree()
        let result = WindowFocus.evaluate(matches: { _ in tree.current = false; return true },
            systemFocus: { .value(1) }, resolver: tree.resolver,
            applicationFocus: { _ in Issue.record("Unexpected fallback"); return .matched })
        #expect(result == .unavailable(.timedOut))
    }
}
