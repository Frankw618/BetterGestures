import GestureCore
import Testing

struct PreviewSessionResetTests {
    @Test(arguments: [false, true])
    func aFreshTapWorksWhenOldContactsLiftImmediatelyBeforeOrAfterFocusChanges(liftBeforeReset: Bool) {
        var recognizer = GestureRecognizer(enabledGestures: [.threeFingerTap])
        let fingers = (1...3).map { TouchPoint(id: $0, phase: .touching, x: Double($0) * 0.2, y: 0.6) }
        func frame(_ time: Double, _ points: [TouchPoint]) -> TouchFrame {
            TouchFrame(timestamp: time, deviceID: 7, builtIn: true, touches: points)
        }

        _ = recognizer.process(frame(1, fingers))
        if liftBeforeReset { _ = recognizer.process(frame(1.04, [])) }
        recognizer.reset(preservingContactsOn: [7])
        if !liftBeforeReset {
            let oldLift = recognizer.process(frame(1.04, []), physicalButtonHeld: true)
            #expect(oldLift.isEmpty)
        }

        _ = recognizer.process(frame(2, fingers))
        let freshTap = recognizer.process(frame(2.05, []))
        #expect(freshTap == [.recognized(.threeFingerTap)])
    }
}
