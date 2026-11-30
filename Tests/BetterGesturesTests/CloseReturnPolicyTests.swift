import Testing
@testable import BetterGestures

struct CloseReturnPolicyTests {
    typealias Policy = CloseReturnPolicy
    let a = Policy.Window(id: 3, pid: 9)
    let b1 = Policy.Window(id: 1, pid: 7)
    let b2 = Policy.Window(id: 2, pid: 7)

    @Test func sameProcessReturnUsesOnlyTheActiveGesturesSafeHandoff() {
        #expect(Policy.decide(target: b2, origin: b1, current: b2, front: 7,
            effect: .unchanged, clicked: false, pressedKey: false, expired: true) == .finish(.unconfirmed))
        #expect(Policy.decide(target: b2, origin: b1, current: b2, front: 7,
            effect: .tabChanged, clicked: false, pressedKey: false, expired: false) == .restore)
        #expect(Policy.decide(target: b2, origin: b1, current: b1, front: 7,
            effect: .unavailable, clicked: false, pressedKey: false, expired: false) == .finish(.restored))
    }

    @Test func crossAppReturnDoesNotDependOnHowTheTargetHandledW() {
        for key: Policy.Window? in [b1, b2, nil] {
            #expect(Policy.decide(target: b2, origin: a, current: key, front: 7, effect: .unchanged,
                clicked: false, pressedKey: false, crossAppHandoffReady: true,
                confirmedKeyless: key == nil, expired: false) == .restore)
        }
        #expect(Policy.decide(target: b2, origin: a, current: nil, front: 7, effect: .unchanged,
            clicked: false, pressedKey: false, crossAppHandoffReady: true, expired: true) == .finish(.unconfirmed))
        #expect(Policy.decide(target: b2, origin: a, current: b1, front: nil, effect: .unchanged,
            clicked: false, pressedKey: false, crossAppHandoffReady: true, expired: false) == .wait)
    }

    @Test func promptAndUserSelectionTakePriorityOverAnAutomaticReturn() {
        #expect(Policy.decide(target: b2, origin: a, current: b2, front: 7,
            effect: .dialog, clicked: false, pressedKey: false, crossAppHandoffReady: true, expired: true) == .finish(.prompt))
        #expect(Policy.decide(target: b2, origin: a, current: b1, front: 7,
            effect: .unchanged, clicked: true, pressedKey: false, crossAppHandoffReady: true, expired: false) == .finish(.userChanged))
        #expect(Policy.decide(target: b2, origin: a, current: b1, front: 7,
            effect: .unchanged, clicked: false, pressedKey: true, crossAppHandoffReady: true, expired: false) == .finish(.userChanged))
        #expect(Policy.decide(target: b2, origin: a, current: nil, front: 99,
            effect: .closed, clicked: false, pressedKey: false, expired: false) == .finish(.userChanged))
    }
}
