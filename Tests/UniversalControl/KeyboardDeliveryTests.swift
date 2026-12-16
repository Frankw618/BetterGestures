import Foundation

// Simulated ownership changes and a monotonic clock drive the actual helper
// logic. This executable never links the Karabiner client or posts input.
@main
struct KeyboardDeliveryTests {
    private final class Trial {
        var time: UInt64 = 0
        let remote: Bool
        var state: DeviceFocus?
        var console = true
        var connected = true
        var allowed = true
        var keyboard = true
        var pointer = true
        var pulseSucceeds = true
        var postSucceeds = true
        var pulses = 0
        var posts: [VirtualChord] = []
        var advance: (Trial) -> Void = { _ in }
        var read: (Trial) -> DeviceFocus? = { $0.state }
        var cancelled: () -> Bool = { false }

        init(remote: Bool = true) {
            self.remote = remote
            state = remote ? .pointer : .keyboard
        }

        func delivery(_ target: KeyboardBridge.Target?) -> KeyboardDelivery {
            KeyboardDelivery(
                currentUser: { self.console }, sessionOpen: { self.connected && !self.cancelled() },
                permitsHandoff: { self.allowed }, focus: { self.read(self) }, start: { true },
                keyboardReady: { self.keyboard }, pointerReady: { self.pointer },
                requestFocus: {
                    precondition(self.state == (self.remote ? .pointer : .keyboard))
                    precondition(self.keyboard && self.pointer && self.allowed)
                    precondition(self.console && self.connected && !self.cancelled())
                    self.pulses += 1
                    self.time += 12_000_000
                    return self.pulseSucceeds
                },
                postChord: { chord, afterFn in
                    precondition(target != nil, "Hover tried to post a chord")
                    if chord.function {
                        self.time += 8_000_000
                        self.advance(self)
                        guard afterFn() else { return false }
                    }
                    precondition(self.connected && self.console && self.state?.contains(.keyboard) == true)
                    precondition(target == .keyboard || self.state == [.keyboard, .pointer])
                    precondition(self.time < KeyboardBridge.lifetime)
                    self.posts.append(chord)
                    return self.postSucceeds
                },
                now: { self.time }, pause: {
                    self.time += 4_000_000
                    self.advance(self)
                })
        }

        func focus(_ expected: Bool, pulses expectedPulses: Int = 0, timestamp: UInt64 = 0, line: UInt = #line) {
            let success = delivery(nil).focusPointer(remote: remote, timestamp: timestamp)
            precondition(success == expected && pulses == expectedPulses && posts.isEmpty,
                         "Unexpected focus at line \(line): \(success), \(pulses) pulses")
        }

        func run(_ expected: KeyboardBridge.Result, target: KeyboardBridge.Target = .handoff,
                 key: UInt16 = 17, modifiers: UInt8 = 8, pulses expectedPulses: Int = 0, posts expectedPosts: Int = 0,
                 line: UInt = #line) {
            let result = delivery(target).post(key: key, modifiers: modifiers, timestamp: 0, target: target)
            precondition(result == expected && pulses == expectedPulses && posts.count == expectedPosts,
                         "Unexpected delivery at line \(line): \(result), \(pulses) pulses, \(posts.count) chords")
            precondition(posts.allSatisfy { $0 == VirtualChord(key: key, modifiers: modifiers) })
        }
    }

    private static func hover(remote: Bool) {
        let source: DeviceFocus = remote ? .pointer : .keyboard
        let destination: DeviceFocus = remote ? [.pointer, .keyboard] : []
        func trial() -> Trial { Trial(remote: remote) }
        let crossings = HoverTransfers()
        precondition(!crossings.begin(200, now: 100))
        precondition(!crossings.begin(10, now: KeyboardBridge.lifetime + 10))
        precondition(crossings.begin(30, now: 30))
        precondition(!crossings.begin(30, now: 31))
        precondition(crossings.begin(40, now: 40))
        precondition(!crossings.current(30))
        crossings.cancel(through: 50)
        crossings.cancel(through: 30)
        precondition(!crossings.current(40) && !crossings.begin(50, now: 55))
        precondition(crossings.begin(60, now: 60))
        crossings.cancel(through: 40)
        precondition(crossings.current(60))

        let success = trial()
        success.advance = { if $0.time >= 32_000_000 { $0.state = destination } }
        success.focus(true, pulses: 1)
        precondition(success.time == 32_000_000 + KeyboardDelivery.settle)
        success.focus(false, pulses: 1) // Already focused, no second pulse.
        for ownership: DeviceFocus? in [nil, [], .keyboard, .pointer, [.pointer, .keyboard]] where ownership != source {
            let t = trial()
            t.state = ownership
            t.focus(false)
            let cold = trial()
            cold.keyboard = false
            cold.advance = { $0.state = ownership; $0.keyboard = true }
            cold.focus(false)
        }
        for flag in [\Trial.console, \.allowed, \.connected, \.keyboard, \.pointer] {
            let denied = trial()
            denied[keyPath: flag] = false
            denied.focus(false)
            let lost = trial()
            lost.advance = { t in
                t.state = destination
                if t.time >= 100_000_000 { t[keyPath: flag] = false }
            }
            lost.focus(false, pulses: 1)
        }
        let cold = trial()
        cold.pointer = false
        cold.advance = { if $0.time >= 40_000_000 { $0.pointer = true } }
        cold.read = { t in
            if t.pointer { crossings.cancel(through: 60) }
            return t.state
        }
        cold.cancelled = { !crossings.current(60) }
        cold.time = 60
        cold.focus(false, timestamp: 60)
        for ownership: DeviceFocus? in [nil, [], .keyboard, .pointer, [.pointer, .keyboard]] where ownership != destination {
            let interrupted = trial()
            interrupted.advance = { t in t.state = t.time < 100_000_000 ? destination : ownership }
            interrupted.focus(false, pulses: 1)
        }
        let refused = trial()
        refused.pulseSucceeds = false
        refused.focus(false, pulses: 1)
        trial().focus(false, pulses: 1) // No transfer confirmation.
        let late = trial()
        late.time = KeyboardBridge.lifetime
        late.focus(false)
        let noSettleBudget = trial()
        noSettleBudget.time = KeyboardBridge.lifetime - KeyboardDelivery.settle
        noSettleBudget.focus(false)
        print("Verified Hover \(source.rawValue) -> \(destination.rawValue), cancellation, one pulse and zero keyboard reports")
    }

    static func main() {
        hover(remote: true)
        hover(remote: false)
        // No side button for local, unknown, keyboard-only or already-focused input.
        for ownership: DeviceFocus? in [nil, [], .keyboard, [.pointer, .keyboard]] {
            let test = Trial()
            test.state = ownership
            test.run(.targetChanged)
        }
        for ownership: DeviceFocus in [.keyboard, [.keyboard, .pointer]] {
            let test = Trial()
            test.state = ownership
            test.allowed = false
            test.pointer = false
            test.run(.posted, target: .keyboard, posts: 1)
            precondition(test.time == 0)
        }
        let focused = Trial()
        focused.state = [.keyboard, .pointer]
        focused.run(.posted, target: .focused, posts: 1)
        precondition(focused.time == 0)
        Trial().run(.targetChanged, target: .keyboard)
        Trial().run(.targetChanged, target: .focused)
        Trial().run(.unsupported, key: 65535)
        let expiredFn = Trial()
        expiredFn.state = .keyboard
        expiredFn.time = 498_000_000
        expiredFn.run(.expired, target: .keyboard, key: 13, modifiers: 24)
        let lostFn = Trial()
        lostFn.state = [.pointer, .keyboard]
        lostFn.advance = { $0.state = .pointer }
        lostFn.run(.targetChanged, target: .focused, key: 13, modifiers: 24)

        let interruptedFn = Trial()
        interruptedFn.advance = { t in t.state = t.time < 200_000_000 ? [.pointer, .keyboard] : .pointer }
        interruptedFn.run(.targetChanged, key: 13, modifiers: 24, pulses: 1)

        let denied = Trial()
        denied.allowed = false
        denied.run(.handoffFailed)
        let cold = Trial()
        cold.pointer = false
        cold.run(.disconnected)
        let stale = Trial()
        stale.time = 312_000_000
        stale.run(.expired)
        let refused = Trial()
        refused.pulseSucceeds = false
        refused.run(.handoffFailed, pulses: 1)
        Trial().run(.handoffFailed, pulses: 1)

        for key: UInt16 in [17, 13, 33, 30, 122] {
            let success = Trial()
            success.advance = { if $0.time >= 32_000_000 { $0.state = [.pointer, .keyboard] } }
            success.run(.posted, key: key, pulses: 1, posts: 1)
            precondition(success.time == 32_000_000 + KeyboardDelivery.settle)
        }
        for ownership: DeviceFocus? in [nil, [], .pointer, .keyboard] {
            let changed = Trial()
            changed.advance = { t in t.state = t.time < 60_000_000 ? [.pointer, .keyboard] : ownership }
            changed.run(.targetChanged, key: 13, pulses: 1)
        }
        for flag in [\Trial.console, \.allowed, \.connected] {
            let cancelled = Trial()
            cancelled.advance = { t in
                t.state = [.pointer, .keyboard]
                if t.time >= 100_000_000 { t[keyPath: flag] = false }
            }
            cancelled.run(.targetChanged, key: 13, pulses: 1)
        }
        for flag in [\Trial.keyboard, \.pointer] {
            let lost = Trial()
            lost.advance = { t in t.state = [.keyboard, .pointer]; t[keyPath: flag] = false }
            lost.run(.disconnected, pulses: 1)
        }
        let late = Trial()
        late.advance = { t in t.state = [.keyboard, .pointer]; t.time = KeyboardBridge.lifetime }
        late.run(.expired, pulses: 1)
        let failedChord = Trial()
        failedChord.advance = { $0.state = [.keyboard, .pointer] }
        failedChord.postSucceeds = false
        failedChord.run(.disconnected, pulses: 1, posts: 1)
        print("Verified handoff eligibility, stable remote focus, cancellation, expiry and one-shot delivery")
    }
}
