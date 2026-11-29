import CoreGraphics
import Testing
@testable import BetterGestures

struct WindowGeometryTests {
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
            #expect(WindowGeometry.match(target, ownerPID: owner, windowNumber: number) {
                Issue.record("A reported window identity must not be overridden by geometry")
                return true
            } == expected)
        }
    }

    @Test func missingAXWindowNumberRequiresFreshUniqueGeometry() {
        var matching = true
        let verify = { WindowGeometry.match(target, ownerPID: target.pid, windowNumber: nil) { matching } }
        #expect(verify() == .uniqueGeometry)
        matching = false
        #expect(verify() == nil)
    }

    private func uniqueAXIndex(for target: Window, in windows: [WindowGeometry], axFrames: [CGRect?]) -> Int? {
        WindowGeometry.uniqueAXWindow(for: target, in: windows, canContinue: { true },
                                      axWindows: { Array(axFrames.indices) }, frameOf: { axFrames[$0] })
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
        let match = WindowGeometry.uniqueAXWindow(for: target, in: windows, canContinue: { true },
                                                  axWindows: { listReads += 1; return [0] }, frameOf: { _ in frame })
        #expect(match == nil)
        #expect(listReads == 0)
    }

    @Test func stopsReadingCandidatesAsSoonAsAMatchBecomesImpossible() {
        let windows = [WindowGeometry(window: target, frame: frame)]
        for frames: [CGRect?] in [[nil, frame, otherFrame], [frame, frame, otherFrame]] {
            var read: [Int] = []
            let match = WindowGeometry.uniqueAXWindow(for: target, in: windows, canContinue: { true },
                                                      axWindows: { Array(frames.indices) }, frameOf: {
                read.append($0)
                return frames[$0]
            })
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
            let match = WindowGeometry.uniqueAXWindow(for: target, in: windows, canContinue: { read.isEmpty },
                                                      axWindows: { Array(frames.indices) }, frameOf: {
                read.append($0)
                return frames[$0]
            })
            #expect(match == nil)
            #expect(read == [0])
        }
    }
}
