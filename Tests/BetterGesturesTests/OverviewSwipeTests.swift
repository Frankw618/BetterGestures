import Foundation
import GestureCore
import Testing
@testable import BetterGestures

struct OverviewSwipeTests {
    private func preferences(_ body: (UserDefaults) throws -> Void) throws {
        let name = "BetterGesturesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test func bothSwitchesStartOffAndPersistIndependently() throws {
        try preferences { defaults in
            let initial = OverviewFocusPreferences(defaults: defaults)
            #expect(!initial.appExpose && !initial.missionControl)
            #expect(!initial.bindings { _, _ in Issue.record("Both switches are off"); return nil }.enabled)
            var settings = initial
            settings.appExpose = true
            settings.saveChanges(from: initial, to: defaults)
            #expect(defaults.object(forKey: "focusOnMissionControl") == nil)
            let first = OverviewFocusPreferences(defaults: defaults)
            #expect(first.appExpose && !first.missionControl)
            settings.missionControl = true
            settings.saveChanges(from: first, to: defaults)
            let both = OverviewFocusPreferences(defaults: defaults)
            #expect(both.appExpose && both.missionControl)
            settings.appExpose = false
            settings.saveChanges(from: both, to: defaults)
            let second = OverviewFocusPreferences(defaults: defaults)
            #expect(!second.appExpose && second.missionControl)
        }
    }

    @Test func liveSystemMappingChangesWithoutRewritingEitherPreference() throws {
        try preferences { defaults in
            var options = OverviewFocusPreferences(defaults: defaults)
            options.appExpose = true
            options.missionControl = true
            var dock = ["showAppExposeGestureEnabled": 1, "showMissionControlGestureEnabled": 1]
            let three = "TrackpadThreeFingerVertSwipeGesture", four = "TrackpadFourFingerVertSwipeGesture"
            var builtIn = [three: 0, four: 2, "TrackpadThreeFingerDrag": 1]
            func read() -> OverviewBindings {
                options.bindings { domain, key in
                    switch domain {
                    case "com.apple.dock": dock[key]
                    case "com.apple.AppleMultitouchTrackpad": builtIn[key]
                    case "com.apple.driver.AppleBluetoothMultitouch.trackpad": key == three ? 2 : 0
                    default: nil
                    }
                }
            }
            let five = OverviewSwipe(destination: .appExpose, fingers: 5, builtIn: true)
            let up = OverviewSwipe(destination: .missionControl, fingers: 4, builtIn: true)
            let down = OverviewSwipe(destination: .appExpose, fingers: 3, builtIn: true)
            #expect(read().permits(five) && read().permits(up) && !read().permits(down))
            #expect(read().permits(.init(destination: .appExpose, fingers: 3, builtIn: false)))
            #expect(!read().permits(.init(destination: .missionControl, fingers: 4, builtIn: false)))
            dock["showAppExposeGestureEnabled"] = 0
            #expect(!read().permits(five) && read().permits(up))
            dock["showMissionControlGestureEnabled"] = 0
            #expect(!read().enabled)
            dock["showAppExposeGestureEnabled"] = 1
            builtIn[three] = 2
            #expect(!read().permits(down))
            builtIn["TrackpadThreeFingerDrag"] = 0
            #expect(read().permits(down) && read().permits(five))
            builtIn[four] = 0
            #expect(read().permits(down) && !read().permits(five))
            builtIn.removeAll()
            #expect(!read().permits(down) && !read().permits(five))
            #expect(options.appExpose && options.missionControl)
        }
    }

    private var all: OverviewBindings {
        .init(appExpose: true, missionControl: true, builtIn: .init(three: true, four: true),
              external: .init(three: false, four: true))
    }

    private func frame(_ index: Int, _ n: Int = 4, y: Double = 0, x: Double = 0, device: UInt64 = 1,
                       builtIn: Bool = true, alter: (inout [TouchPoint]) -> Void = { _ in }) -> TouchFrame {
        var points = (0..<n).map { TouchPoint(id: $0, phase: .touching, x: 0.25 + 0.1 * Double($0) + x, y: 0.5 + y) }
        alter(&points)
        return .init(timestamp: Double(index) / 120, frameID: index, deviceID: device, builtIn: builtIn, touches: points)
    }

    @Test(arguments: [3, 4, 5], [false, true])
    func onlyFourOrFiveContactsCanUseEarlyEntry(fingers: Int, up: Bool) {
        let sign = up ? 1.0 : -1.0
        let start = frame(1, fingers)
        let move = frame(2, fingers, y: sign * 0.0027)
        var tracker = OverviewSwipeTracker()
        _ = tracker.process(start, previous: nil, bindings: all, blocked: false, allowEarly: true)
        let entry = tracker.process(move, previous: start, bindings: all, blocked: false, allowEarly: true)
        #expect((entry != nil) == (fingers >= 4))
        let normal = frame(3, fingers, y: sign * 0.014)
        let later = tracker.process(normal, previous: move, bindings: all, blocked: false, allowEarly: true)
        #expect((later != nil) == (fingers == 3))
        #expect((entry ?? later)?.swipe.destination == (up ? .missionControl : .appExpose))
    }

    @Test(arguments: [4, 5], [false, true])
    func threeVerticalContactsCanLeadButCannotOverrideOpposingMotion(fingers: Int, up: Bool) {
        let sign = up ? 1.0 : -1.0
        let start = frame(1, fingers)
        for lag in [0.0, -0.001, -0.003] {
            let move = frame(2, fingers, y: sign * 0.007) { points in
                for i in 3..<fingers { points[i].y = 0.5 + sign * lag }
            }
            var tracker = OverviewSwipeTracker()
            _ = tracker.process(start, previous: nil, bindings: all, blocked: false, allowEarly: true)
            let entry = tracker.process(move, previous: start, bindings: all, blocked: false, allowEarly: true)
            #expect((entry != nil) == (lag >= -0.0015))
            if let entry { #expect(entry.swipe.destination == (up ? .missionControl : .appExpose)) }
        }
    }

    @Test func earlyEntryRejectsDriftTwoFingerScrollingPinchAndDiagonalMovement() {
        let start = frame(1)
        for next in [frame(2, y: 0.0013), frame(2, y: 0.005, x: 0.003),
                     frame(2, y: 0.007) { $0[0].y = 0.5; $0[1].y = 0.5 },
                     frame(2, y: 0.005) { $0[0].y = 0.498 },
                     frame(2, y: 0.005) { $0[0].x += 0.005; $0[1].x += 0.005 },
                     frame(2, y: 0.0035) { $0[0].y = 0.518 },
                     frame(2, y: 0.004) { $0[0].x -= 0.02; $0[3].x += 0.02 }] {
            var tracker = OverviewSwipeTracker()
            _ = tracker.process(start, previous: nil, bindings: all, blocked: false, allowEarly: true)
            #expect(tracker.process(next, previous: start, bindings: all, blocked: false, allowEarly: true) == nil)
        }
    }

    @Test(arguments: [4, 5], [true, false])
    func velocityCanConfirmDirectionOnArrivalButStillNeedsThreeCoherentFingers(count: Int, up: Bool) {
        let sign = up ? 1.0 : -1.0
        let moving = frame(1, count) { points in
            for i in 0..<3 { points[i].vy = sign * 0.22 }
        }
        var tracker = OverviewSwipeTracker()
        let result = tracker.process(moving, previous: nil, bindings: all, blocked: false, allowEarly: true)
        #expect(result?.swipe.destination == (up ? .missionControl : .appExpose))
        #expect(tracker.process(frame(2, count, y: sign * 0.02), previous: moving,
                                bindings: all, blocked: false, allowEarly: true) == nil)
        for i in 0..<6 {
            var sample = moving, test = OverviewSwipeTracker()
            switch i {
            case 0: sample.touches[0].vy = 0
            case 1: sample.touches[3].vy = -sign * 0.2
            case 2: sample.touches[2].vx = 0.3
            case 3: sample.touches[1].vy = .nan
            case 4: sample.touches[1].vy = sign * 4
            default: break
            }
            #expect(test.process(sample, previous: nil, bindings: all, blocked: false, allowEarly: i != 5) == nil)
        }
    }

    @Test(arguments: [3, 4, 5], [false, true])
    func aSingleEntrySurvivesAnExtraFingerAndCannotReverseOnReturn(fingers: Int, up: Bool) throws {
        var tracker = OverviewSwipeTracker()
        let sign = up ? 1.0 : -1.0
        let start = frame(1, fingers), move = frame(2, fingers, y: sign * 0.014)
        #expect(tracker.process(start, previous: nil, bindings: all, blocked: false) == nil)
        let motion = tracker.process(move, previous: start, bindings: all, blocked: false)
        let entry = try #require(motion)
        #expect(entry.swipe == .init(destination: up ? .missionControl : .appExpose, fingers: fingers, builtIn: true))
        var previous = move
        for (i, n) in [5, 4, 3, 4, 5].enumerated() {
            let reverse = frame(3+i, n, y: -sign * Double(i+1) * 0.04)
            #expect(tracker.process(reverse, previous: previous, bindings: all, blocked: false) == nil)
            previous = reverse
        }
        #expect(tracker.process(frame(8, 0), previous: previous, bindings: all, blocked: false) == nil)
        #expect(!entry.isCurrent)
        #expect(tracker.process(start, previous: nil, bindings: all, blocked: false) == nil)
        #expect(tracker.process(move, previous: start, bindings: all, blocked: false) != nil)
    }

    @Test func aDisabledDirectionCannotBecomeAnEnabledOneDuringTheSameSwipe() {
        var tracker = OverviewSwipeTracker()
        var downOnly = all
        downOnly.missionControl = false
        var previous: TouchFrame?
        for (i, y) in [0.0, 0.03, 0.15, 0.0, -0.08].enumerated() {
            let next = frame(i+1, y: y)
            #expect(tracker.process(next, previous: previous, bindings: downOnly, blocked: false) == nil)
            previous = next
        }
    }

    @Test func aRestingContactBesideTwoScrollingFingersNeverStartsAnOverview() {
        var tracker = OverviewSwipeTracker()
        let start = frame(1, 3)
        let move = frame(2, 3, y: -0.021) { $0[0].y = 0.4998 }
        _ = tracker.process(start, previous: nil, bindings: all, blocked: false)
        #expect(tracker.process(move, previous: start, bindings: all, blocked: false) == nil)
    }

    @Test func changingContactOrderPreservesIdentityBeforeTheSwipeDecision() throws {
        var tracker = OverviewSwipeTracker()
        let first = frame(1)
        let five = frame(2, 5, y: 0.0005)
        let move = frame(3, 5, y: -0.018) { $0.reverse() }
        _ = tracker.process(first, previous: nil, bindings: all, blocked: false)
        _ = tracker.process(five, previous: first, bindings: all, blocked: false)
        let entry = tracker.process(move, previous: five, bindings: all, blocked: false)
        #expect(entry?.swipe == .init(destination: .appExpose, fingers: 5, builtIn: true))
    }

    @Test func unrelatedMovementsAndDiscontinuitiesDoNotRequestFocus() {
        let start = frame(1)
        let rejected = [
            frame(2, y: 0.005),
            frame(2, y: 0.015, x: 0.09),
            frame(2, y: -0.03, x: 0.02),
            frame(2, y: 0.03) { $0[2].y -= 0.09 },
            frame(2) { $0[1].y -= 0.05 },
            frame(2, y: 0.04) { $0[1].id = 85 },
            frame(2, y: -0.04) { $0[1].id = $0[0].id },
            frame(2, y: 0.04) { $0[1].y = .nan },
            frame(4, y: 0.05),
            frame(0, y: 0.05)
        ]
        for next in rejected {
            var tracker = OverviewSwipeTracker()
            _ = tracker.process(start, previous: nil, bindings: all, blocked: false)
            #expect(tracker.process(next, previous: start, bindings: all, blocked: false) == nil)
        }
        for other in [frame(2, x: 0.04), frame(2) { $0[0].y += 0.06; $0[3].y -= 0.06 }] {
            var tracker = OverviewSwipeTracker()
            _ = tracker.process(start, previous: nil, bindings: all, blocked: false)
            _ = tracker.process(other, previous: start, bindings: all, blocked: false)
            #expect(tracker.process(frame(3, y: -0.04), previous: other, bindings: all, blocked: false) == nil)
        }
    }

    @Test func exitsFromBothSystemOverviewsAreProtected() {
        for id in ["mc", "mc.display", "mc.spaces", "appexpose.display", "appExpose"] {
            #expect(OverviewFocus.isOverview(id))
        }
        #expect(!OverviewFocus.isOverview("Dock"))
        #expect(!OverviewFocus.isOverview("mcOther"))
    }
}
