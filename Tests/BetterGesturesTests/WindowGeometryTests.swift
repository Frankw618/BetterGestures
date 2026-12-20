import ApplicationServices
import WindowFocusKit
import CoreGraphics
import Testing
@testable import BetterGestures

struct WindowGeometryTests {
    @Test(arguments: [false, true])
    func aFailedUnnumberedProofCanRecoverOnceWhenTheActivatedSurfaceReceivesFocus(recovers: Bool) {
        var geometry = WindowGeometryProof<Int>.unread
        var reads = 0
        func resolve() -> Int? { reads += 1; return reads == 1 || !recovers ? nil : 2 }
        func matches(_ element: Int) -> Bool { geometry.matches(element, resolve: resolve) }
        #expect(!matches(1))
        #expect(!matches(2))
        geometry.activationAttempted(on: 2) // The activated sheet, not the mother window raised for it.
        #expect(!matches(1))
        #expect(reads == 1)
        #expect(matches(2) == recovers)
        #expect(!matches(1))
        geometry.activationAttempted(on: 2)
        #expect(matches(2) == recovers)
        #expect(reads == 2)
    }

    @Test func activationDoesNotReplaceAnAlreadyProvenUnnumberedIdentity() {
        var geometry = WindowGeometryProof<Int>.unread
        let first = geometry.matches(4) { 4 }
        #expect(first)
        geometry.activationAttempted(on: 2)
        let other = geometry.matches(2) { Issue.record("A proven identity must stay pinned"); return 2 }
        #expect(!other)
        let original = geometry.matches(4) { Issue.record("The original surface is already known"); return nil }
        #expect(original)
    }

    @Test func aDifferentAXObjectCannotInheritTheSinglePostActivationProof() {
        var geometry = WindowGeometryProof<Int>.unread
        let first = geometry.matches(1) { nil }
        #expect(!first)
        geometry.activationAttempted(on: 2)
        let changed = geometry.matches(2) { 3 }
        let laterSibling = geometry.matches(3) { Issue.record("The retry is exhausted"); return 3 }
        #expect(!changed && !laterSibling)
    }

    private typealias Window = PendingWindowShortcut.Window

    private let target = Window(id: 20, pid: 123)
    private let sibling = Window(id: 21, pid: 123)
    private let otherApp = Window(id: 30, pid: 456)
    private let frame = CGRect(x: -600, y: 75, width: 540, height: 420)
    private let otherFrame = CGRect(x: -500, y: 140, width: 560, height: 400)

    @Test func aSuccessfulAXHitOnASameProcessSiblingCannotAuthorizeTheTarget() {
        // The panel accepts the AppKit hit but the app's AX tree points to its main window.
        let cases: [(pid_t, CGWindowID, WindowIdentityMatch?)] = [
            (target.pid, target.id, .numbered), (target.pid, sibling.id, nil), (otherApp.pid, target.id, nil)
        ]
        for (owner, number, expected) in cases {
            #expect(WindowGeometry.match(target, ownerPID: owner, windowNumber: .value(number)) {
                Issue.record("A reported window identity must not be overridden by geometry")
                return true
            } == expected)
        }
    }

    @Test func missingAXWindowNumberRequiresFreshUniqueGeometry() {
        var matching = true
        let verify = { WindowGeometry.match(target, ownerPID: target.pid, windowNumber: .unavailable(.noValue)) { matching } }
        #expect(verify() == .uniqueGeometry)
        matching = false
        #expect(verify() == nil)
    }

    @Test func onlyExplicitlyAbsentNumbersMayUseGeometry() {
        for reason: WindowReadFailure in [.noValue, .unsupported, .invalidValue, .timedOut,
            .axError(AXError.cannotComplete.rawValue), .axError(AXError.apiDisabled.rawValue),
            .axError(AXError.invalidUIElement.rawValue), .axError(AXError.failure.rawValue)] {
            let fallback = reason == .noValue || reason == .unsupported
            var reads = 0
            let match = WindowGeometry.match(target, ownerPID: target.pid, windowNumber: .unavailable(reason)) {
                reads += 1
                return true
            }
            #expect(match == (fallback ? .uniqueGeometry : nil))
            #expect(reads == (fallback ? 1 : 0))
            #expect(WindowGeometry.match(target, ownerPID: target.pid, windowNumber: .unavailable(reason),
                                         requiringNumber: true) {
                Issue.record("A numbered proof cannot degrade to geometry")
                return true
            } == nil)
        }
    }

    private func uniqueAXIndex(for target: Window, in windows: [WindowGeometry], axFrames: [CGRect?]) -> Int? {
        WindowGeometry.surface(for: target, requiringUniqueGeometry: true, canContinue: { true },
                               geometry: { windows }, axSurfaces: { .candidates(Array(axFrames.indices)) },
                               frameOf: { axFrames[$0] }, validate: { .init(element: $0, kind: .window) })?.element
    }

    @Test func selectsTheExactAXWindowEvenIfAnotherWindowIsFirst() {
        let windows = [
            WindowGeometry(window: otherApp, frame: frame),
            WindowGeometry(window: sibling, frame: otherFrame),
            WindowGeometry(window: target, frame: frame),
        ]
        #expect(uniqueAXIndex(for: target, in: windows, axFrames: [otherFrame, frame]) == 1)
    }

    @Test func identicalSameOwnerWindowServerFramesAreAmbiguousEvenWithOneAXWindow() {
        let windows = [WindowGeometry(window: target, frame: frame), WindowGeometry(window: sibling, frame: frame)]
        #expect(uniqueAXIndex(for: target, in: windows, axFrames: [frame]) == nil)
    }

    @Test func conflictingRecordsForThePinnedIDCannotIdentifyItsGeometry() {
        let windows = [WindowGeometry(window: target, frame: frame), WindowGeometry(window: target, frame: otherFrame)]
        #expect(uniqueAXIndex(for: target, in: windows, axFrames: [frame]) == nil)
    }

    @Test func ambiguousOrUnreadableAXSiblingsPreventAMatch() {
        let windows = [WindowGeometry(window: target, frame: frame)]
        #expect(uniqueAXIndex(for: target, in: windows, axFrames: [frame, frame]) == nil)
        #expect(uniqueAXIndex(for: target, in: windows, axFrames: [nil, frame]) == nil)
    }

    @Test func replacementOrReassignedWindowCannotInheritTheGesture() {
        for replacement in [sibling, Window(id: target.id, pid: otherApp.pid)] {
            let windows = [WindowGeometry(window: replacement, frame: frame)]
            #expect(uniqueAXIndex(for: target, in: windows, axFrames: [frame]) == nil)
        }
    }

    @Test func evenASubpointMoveBetweenSnapshotsRequiresNewMatchingGeometry() {
        let windows = [WindowGeometry(window: target, frame: frame)]
        let movedFrame = frame.offsetBy(dx: 0.25, dy: 0)
        #expect(uniqueAXIndex(for: target, in: windows, axFrames: [movedFrame]) == nil)
    }

    @Test func emptyOrUnboundedTargetGeometryCannotIdentifyAWindow() {
        let empty = CGRect(x: 0, y: 0, width: 0, height: 120)
        let nonfinite = CGRect(x: CGFloat.infinity, y: 0, width: 100, height: 100)
        for invalid in [empty, nonfinite] {
            let windows = [WindowGeometry(window: target, frame: invalid)]
            #expect(uniqueAXIndex(for: target, in: windows, axFrames: [invalid]) == nil)
        }
    }

    @Test func ambiguousWindowServerFramesSkipTheAXWindowList() {
        let windows = [WindowGeometry(window: target, frame: frame), WindowGeometry(window: sibling, frame: frame)]
        var listReads = 0
        let match = WindowGeometry.surface(for: target, requiringUniqueGeometry: true, canContinue: { true },
            geometry: { windows }, axSurfaces: { listReads += 1; return .candidates([0]) },
            frameOf: { _ in frame }, validate: { .init(element: $0, kind: .window) })
        #expect(match == nil)
        #expect(listReads == 0)
    }

    @Test func unnumberedLookupRechecksGeometryAfterEnumeratingAXWindows() {
        let stable = [WindowGeometry(window: target, frame: frame)]
        let moved = [WindowGeometry(window: target, frame: otherFrame)]
        let ambiguous = stable + [WindowGeometry(window: sibling, frame: frame)]
        for later in [stable, moved, ambiguous, []] {
            var calls: [String] = []
            let finalAXFrame = later.first?.frame ?? frame
            let match = WindowGeometry.surface(for: target, requiringUniqueGeometry: true, canContinue: { true },
                geometry: {
                    let first = calls.isEmpty
                    calls.append("CG")
                    return first ? stable : later
                },
                axSurfaces: { calls.append("AXWindows"); return .candidates([1]) },
                frameOf: { _ in calls.append("AXFrame"); return finalAXFrame },
                validate: { calls.append("identity"); return .init(element: $0, kind: .window) })
            let unique = later.count == 1
            #expect((match != nil) == unique)
            #expect(calls == (unique ? ["CG", "AXWindows", "CG", "AXFrame", "identity"] : ["CG", "AXWindows", "CG"]))
        }
    }

    @Test func inverseLookupUsesItsFirstGeometryOnlyBeforeEnumeratingAXWindows() {
        let initial = [WindowGeometry(window: target, frame: frame)]
        let ambiguous = initial + [WindowGeometry(window: sibling, frame: frame)]
        for after in [initial, ambiguous, []] {
            var calls = [String]()
            func inventory() -> [WindowGeometry] {
                calls.append("CG")
                return calls.count == 1 ? initial : after
            }
            let result = WindowGeometry.surface(for: target, requiringUniqueGeometry: true,
                initialGeometry: inventory(), canContinue: { true }, geometry: inventory,
                axSurfaces: { calls.append("AX"); return .candidates([1]) },
                frameOf: { _ in frame }, validate: { .init(element: $0, kind: .window) })
            #expect(calls == ["CG", "AX", "CG"])
            #expect((result != nil) == (after.count == 1))
        }
        let invalid = WindowGeometry.surface(for: target, requiringUniqueGeometry: true,
            initialGeometry: ambiguous, canContinue: { true }, geometry: {
                Issue.record("Ambiguous initial evidence must stop the lookup"); return initial
            }, axSurfaces: { Issue.record("No AX read expected"); return .candidates([1]) },
            frameOf: { _ in frame }, validate: { .init(element: $0, kind: .window) })
        #expect(invalid == nil)
    }

    @Test func numberedActivationLookupSkipsGeometryEvenIfThereAreSameFrameSiblings() {
        let match = WindowGeometry.surface(for: target, requiringUniqueGeometry: false, canContinue: { true },
            geometry: { Issue.record("A numbered target does not need geometry"); return [] },
            axSurfaces: { .numbered(WindowSurface(element: 1, kind: .sheet)) },
            frameOf: { _ in Issue.record("Unexpected frame read"); return nil },
            validate: { _ in Issue.record("Unexpected geometry match"); return nil })
        #expect(match?.element == 1)
        #expect(match?.kind == .sheet)
    }

    @Test func stopsReadingCandidatesAsSoonAsAMatchBecomesImpossible() {
        let windows = [WindowGeometry(window: target, frame: frame)]
        for frames: [CGRect?] in [[nil, frame, otherFrame], [frame, frame, otherFrame]] {
            var read: [Int] = []
            let match = WindowGeometry.surface(for: target, requiringUniqueGeometry: true, canContinue: { true },
                                               geometry: { windows }, axSurfaces: { .candidates(Array(frames.indices)) }, frameOf: {
                read.append($0)
                return frames[$0]
            }, validate: { .init(element: $0, kind: .window) })
            #expect(match == nil)
            let expectedReads = frames[0] == nil ? [0] : [0, 1]
            #expect(read == expectedReads)
        }
    }

    @Test func aSlowAXReadCannotStartMoreWorkOrReturnALateMatch() {
        let windows = [WindowGeometry(window: target, frame: frame)]
        // Expire while reading the matching candidate. Even if it was the last one,
        // the completed read cannot authorize an expired shortcut.
        for frames in [[frame, otherFrame], [frame]] {
            var read: [Int] = []
            let match = WindowGeometry.surface(for: target, requiringUniqueGeometry: true, canContinue: { read.isEmpty },
                                               geometry: { windows }, axSurfaces: { .candidates(Array(frames.indices)) }, frameOf: {
                read.append($0)
                return frames[$0]
            }, validate: { .init(element: $0, kind: .window) })
            #expect(match == nil)
            #expect(read == [0])
        }
    }
}
