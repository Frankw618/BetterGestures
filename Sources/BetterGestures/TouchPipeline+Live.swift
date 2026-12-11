import CoreGraphics
import Foundation
import GestureCore

struct LiveSnapshot: Sendable {
    var frames: [UInt64: TouchFrame] = [:]
    var heldButtons: [UInt64: Set<CGMouseButton>] = [:]
    var tipTapOnlyPalmIDs: [UInt64: Int] = [:]
}

/// Serialized by the pipeline lock. Only changed display values schedule a main-thread
/// delivery; a burst has one pending update and reads the latest complete snapshot.
final class LiveFrameDelivery {
    typealias Receiver = @MainActor @Sendable (LiveSnapshot) -> Void

    let id = UUID()
    private let receive: Receiver
    private let deliver: @MainActor @Sendable (UUID) -> Void
    private var snapshot: LiveSnapshot
    private var scheduled = false
    private var nextDelivery = DispatchTime.now()

    init(initial: LiveSnapshot, receive: @escaping Receiver,
         deliver: @escaping @MainActor @Sendable (UUID) -> Void) {
        snapshot = initial
        self.receive = receive
        self.deliver = deliver
    }

    func update(device: UInt64, frame: TouchFrame?, tipTapOnlyPalm: Int?, buttons: Set<CGMouseButton>?) {
        if snapshot.tipTapOnlyPalmIDs[device] == tipTapOnlyPalm, snapshot.heldButtons[device] == buttons,
           Self.looksTheSame(snapshot.frames[device], frame) { return }
        snapshot.frames[device] = frame
        snapshot.tipTapOnlyPalmIDs[device] = tipTapOnlyPalm
        snapshot.heldButtons[device] = buttons
        notify()
    }

    private static func looksTheSame(_ a: TouchFrame?, _ b: TouchFrame?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (.some(a), .some(b)):
            return a.ignoredPalmID == b.ignoredPalmID && a.touches.elementsEqual(b.touches, by: looksTheSame)
        default: return false
        }
    }

    private static func looksTheSame(_ a: TouchPoint, _ b: TouchPoint) -> Bool {
        a.id == b.id && a.phase.isPressed == b.phase.isPressed && a.x == b.x && a.y == b.y &&
            (!a.phase.isPressed || (a.vx == b.vx && a.vy == b.vy))
    }

    func replace(with value: LiveSnapshot) {
        snapshot = value
        notify()
    }

    private func notify() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: nextDelivery) { [deliver, id] in deliver(id) }
    }

    func take() -> (LiveSnapshot, Receiver) {
        scheduled = false
        nextDelivery = .now() + .nanoseconds(16_666_667)
        return (snapshot, receive)
    }
}
