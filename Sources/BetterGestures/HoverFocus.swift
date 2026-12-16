import AppKit
import os

/// The deadline follows the last real movement. A timer already in flight can
/// wake early and rearm once, without creating a work item per mouse event.
struct HoverDwell {
    enum Wake: Equatable {
        case idle
        case wait(DispatchTime)
        case focus(CGPoint)
    }

    private var lastPoint: CGPoint?
    private var deadline: DispatchTime?

    mutating func move(to point: CGPoint, at now: DispatchTime, delay: DispatchTimeInterval) -> Bool {
        guard point != lastPoint else { return false }
        lastPoint = point
        deadline = now + delay
        return true
    }

    mutating func wake(at now: DispatchTime) -> Wake {
        guard let deadline, let lastPoint else { return .idle }
        guard now >= deadline else { return .wait(deadline) }
        self.deadline = nil
        return .focus(lastPoint)
    }

    mutating func cancel() { self = Self() }
}

/// Observe mouse movement only while enabled. The button/drag filter remains
/// untouched. Neither monitor consumes events or listens to keyboard content.
@MainActor
final class HoverFocusController {
    private let focus: OverviewFocus
    private let worker = DispatchQueue(label: "dev.ozberk.BetterGestures.hover", qos: .userInitiated)
    private let generation = OSAllocatedUnfairLock(initialState: UInt64(0))
    private var global: Any?
    private var local: Any?
    private var timer: DispatchSourceTimer?
    private var pending = false
    private var dwell = HoverDwell()
    private var delay = DispatchTimeInterval.never
    private var excluded = Set<String>()
    private var input: CloseWindowEnvironment.InputStamp?

    init(focus: OverviewFocus) { self.focus = focus }

    func configure(enabled: Bool, hundredths: Int, excluded: Set<String>) {
        guard enabled else { stop(); return }
        let newDelay = DispatchTimeInterval.milliseconds(hundredths * 10)
        if delay != newDelay || self.excluded != excluded {
            cancel()
            delay = newDelay
            self.excluded = excluded
        }
        guard timer == nil else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                          .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                          .scrollWheel, .beginGesture, .magnify, .rotate, .swipe]
        global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.receive(event) }
        }
        local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.receive(event) }
            return event
        }
        guard global != nil, local != nil else { stop(); return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.wake() } }
        timer = source
        source.resume()
    }

    func cancel() {
        guard timer != nil else { return }
        if pending { timer?.schedule(deadline: .distantFuture) }
        pending = false
        input = nil
        dwell.cancel()
        generation.withLock { $0 &+= 1 }
    }

    func foregroundChanged() {
        // A shortcut or a click during the delay supersedes that hover. Once
        // activation begins, its own foreground notification must not prevent
        // raising the exact window. The live route rejects any other owner.
        if pending { cancel() }
    }

    func stop() {
        cancel()
        if let global { NSEvent.removeMonitor(global) }
        if let local { NSEvent.removeMonitor(local) }
        global = nil
        local = nil
        timer?.cancel()
        timer = nil
    }

    private func receive(_ event: NSEvent) {
        guard let timer else { return }
        guard event.type == .mouseMoved, let point = event.cgEvent?.location ?? ShortcutRoutingPlatform.point,
              point.x.isFinite, point.y.isFinite else { cancel(); return }
        let now = DispatchTime.now()
        guard dwell.move(to: point, at: now, delay: delay) else { return }
        generation.withLock { $0 &+= 1 }
        input = CloseWindowEnvironment.inputStamp()
        guard !pending else { return }
        pending = true
        timer.schedule(deadline: now + delay)
    }

    private func wake() {
        guard let timer, pending else { return }
        let now = DispatchTime.now()
        switch dwell.wake(at: now) {
        case .idle: pending = false
        case .wait(let next): timer.schedule(deadline: next)
        case .focus(let point):
            pending = false
            guard let input, let front = ActionContext.foreground().0, NSEvent.pressedMouseButtons == 0 else { return }
            let token = generation.withLock { $0 }
            let context = ActionContext(excludedBundleIDs: excluded, frontmostPID: front,
                                        requiresOriginalForeground: false, recognizedAt: now) { [generation] in
                generation.withLock { $0 == token }
            }
            let check = DispatchCheck(context, now + .milliseconds(250))
            worker.async { [focus] in
                guard check.current(), ShortcutRoutingPlatform.point == point else { return }
                focus.hover(at: point, check: check, input: input)
            }
        }
    }
}
