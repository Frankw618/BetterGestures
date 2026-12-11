import GestureCore
import Testing
import os
@testable import BetterGestures

/// Exercise palm filtering and recognition together. The injected sender only records the
/// selected shortcut. A two-anchor shortcut here stands in for the user's window-close binding.
struct FourContactDeliveryTests {
    enum Bindings: CaseIterable { case both, onlyTwo, onlyThree }

    @Test(arguments: Bindings.allCases, [false, true])
    func cleanFourContactsAndConfirmedPalmNeverBorrowEachOthersAction(_ mapped: Bindings, mirror: Bool) throws {
        let two = try GestureAction(parsing: "f6"), three = try GestureAction(parsing: "f7")
        let actions = OSAllocatedUnfairLock(initialState: [GestureAction]())
        let pipeline = TouchPipeline { action, _, _ in
            actions.withLock { $0.append(action) }
            return { .sent }
        }
        var settings = TouchPipeline.Settings(enabled: true)
        let twoGesture: Gesture = mirror ? .twoAnchorTipTapRight : .twoAnchorTipTapLeft
        let threeGesture: Gesture = mirror ? .threeAnchorTipTapRight : .threeAnchorTipTapLeft
        if mapped != .onlyThree { settings.bindings[twoGesture] = two }
        if mapped != .onlyTwo { settings.bindings[threeGesture] = three }
        settings.bindings[.fourFingerTap] = try .init(parsing: "f8")
        settings.tuning.tipTapAnchorMinHold = 0.10
        pipeline.apply(settings)

        func finger(_ id: Int, _ x: Double, _ y: Double = 0.65) -> TouchPoint {
            TouchPoint(id: id, phase: .touching, x: mirror ? 1 - x : x, y: y)
        }
        let a = finger(1, 0.40), b = finger(2, 0.50), c = finger(3, 0.62), tip = finger(4, 0.24)
        let palm = finger(9, 0.98, 0.04)
        func send(_ t: Double, _ points: [TouchPoint]) {
            pipeline.handle(TouchFrame(timestamp: t, deviceID: 1, builtIn: true, touches: points))
        }
        send(0, [a,b,c])
        send(0.14, [a,b,c,tip])
        send(0.19, [a,b,c])
        send(0.23, [])
        #expect(actions.withLock { $0 } == (mapped == .onlyTwo ? [] : [three]))
        actions.withLock { $0.removeAll() }

        send(1, [palm])
        send(1.21, [palm,a,b])
        send(1.37, [palm,a,b,tip])
        send(1.41, [palm,a,b])
        send(1.46, [])
        #expect(actions.withLock { $0 } == (mapped == .onlyThree ? [] : [two]))
    }

    @Test(arguments: Bindings.allCases)
    func anEdgeFingerLandingWithBothOtherAnchorsCannotRedirectAnAmbiguousFourthTouch(_ mapped: Bindings) throws {
        let events = OSAllocatedUnfairLock(initialState: [GestureAction]())
        let pipeline = TouchPipeline { action, _, _ in
            events.withLock { $0.append(action) }
            return { .sent }
        }
        var settings = TouchPipeline.Settings(enabled: true)
        if mapped != .onlyThree { settings.bindings[.twoAnchorTipTapLeft] = try .init(parsing: "f6") }
        if mapped != .onlyTwo { settings.bindings[.threeAnchorTipTapLeft] = try .init(parsing: "f7") }
        settings.bindings[.fourFingerTap] = try .init(parsing: "f8")
        settings.tuning.tipTapAnchorMinHold = 0.1
        pipeline.apply(settings)
        let edge = TouchPoint(id: 9, phase: .touching, x: 0.98, y: 0.04)
        let a = TouchPoint(id: 1, phase: .touching, x: 0.4, y: 0.65)
        let b = TouchPoint(id: 2, phase: .touching, x: 0.5, y: 0.65)
        let t = TouchPoint(id: 3, phase: .touching, x: 0.24, y: 0.65)
        func send(_ time: Double, _ points: [TouchPoint]) {
            pipeline.handle(TouchFrame(timestamp: time, deviceID: 1, builtIn: true, touches: points))
        }
        send(0, [edge,a,b]); send(0.12, [edge,a,b])
        send(0.14, [edge,a,b,t]); send(0.19, [edge,a,b]); send(0.23, [])
        #expect(events.withLock { $0.isEmpty })
    }
}
