import Testing
@testable import BetterGestures

struct CloseReturnPolicyTests {
    typealias Policy = CloseReturnPolicy
    let a = Policy.Window(id: 3, pid: 9)
    let b1 = Policy.Window(id: 1, pid: 7)
    let b2 = Policy.Window(id: 2, pid: 7)

    @Test func sameProcessTimeoutCannotSelectTheOriginalSibling() {
        #expect(Policy.decide(target: b2, origin: b1, current: b2, front: 7,
            effect: .unchanged, clicked: false, pressedKey: false, expired: true) == .finish(.unconfirmed))
        #expect(Policy.decide(target: b2, origin: b1, current: b2, front: 7,
            effect: .tabChanged, clicked: false, pressedKey: false, expired: false) == .restore)
    }

    @Test func crossProcessTimeoutCanReturnWhenTargetRemainsKey() {
        #expect(Policy.decide(target: b2, origin: a, current: b2, front: 7,
            effect: .unchanged, clicked: false, pressedKey: false, expired: true) == .restore)
        #expect(Policy.decide(target: b2, origin: a, current: nil, front: 7,
            effect: .unavailable, clicked: false, pressedKey: false, expired: true) == .finish(.unconfirmed))
    }

    @Test func naturalSiblingSelectionMayPrecedeTheCloseEvidence() {
        #expect(Policy.decide(target: b2, origin: a, current: b1, front: 7,
            effect: .unchanged, clicked: false, pressedKey: false, expired: false) == .wait)
        #expect(Policy.decide(target: b2, origin: a, current: b1, front: 7,
            effect: .closed, clicked: false, pressedKey: false, expired: false) == .restore)
        #expect(Policy.decide(target: b2, origin: a, current: b1, front: 7,
            effect: .closed, clicked: true, pressedKey: false, expired: false) == .finish(.userChanged))
        #expect(Policy.decide(target: b2, origin: a, current: b1, front: 7,
            effect: .closed, clicked: false, pressedKey: true, expired: false) == .finish(.userChanged))
    }

    @Test func withdrawnTargetAllowsOnlyACrossProcessReturnToAnUntouchedOrigin() {
        let effect = CloseWindowEnvironment.Effect.withdrawn(keyWindow: b1)
        func decide(_ origin: Policy.Window, current: Policy.Window?, front: Int32?,
                    clicked: Bool = false, pressedKey: Bool = false, expired: Bool = true) -> Policy.Decision {
            Policy.decide(target: b2, origin: origin, current: current, front: front, effect: effect,
                          clicked: clicked, pressedKey: pressedKey, expired: expired)
        }
        #expect(decide(a, current: b1, front: 7, expired: false) == .wait)
        #expect(decide(a, current: b1, front: 7) == .restore)
        #expect(decide(.init(id: 12, pid: 7), current: b1, front: 7) == .finish(.unconfirmed))
        #expect(decide(a, current: b1, front: 7, clicked: true) == .finish(.userChanged))
        #expect(decide(a, current: b1, front: 7, pressedKey: true) == .finish(.userChanged))
        #expect(decide(a, current: b2, front: 7) == .finish(.userChanged))
        #expect(decide(a, current: b1, front: 99) == .finish(.userChanged))
    }

    @Test func aConfirmedAppWithoutAKeyWindowMayReturnAcrossProcessesAfterTheObservationDeadline() {
        #expect(Policy.decide(target: b2, origin: a, current: nil, front: 7, effect: .withdrawn(keyWindow: nil),
            clicked: false, pressedKey: false, expired: true) == .restore)
        #expect(Policy.decide(target: b2, origin: a, current: nil, front: 7, effect: .unavailable,
            clicked: false, pressedKey: false, expired: true) == .finish(.unconfirmed))
    }

    @Test func promptTakesPriorityAndExternalSelectionEndsTheReturn() {
        #expect(Policy.decide(target: b2, origin: a, current: nil, front: 7,
            effect: .dialog, clicked: false, pressedKey: false, expired: true) == .finish(.prompt))
        #expect(Policy.decide(target: b2, origin: a, current: nil, front: 99,
            effect: .closed, clicked: false, pressedKey: false, expired: false) == .finish(.userChanged))
    }
}
