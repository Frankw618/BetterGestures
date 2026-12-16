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
    typealias Install = @MainActor (@escaping @MainActor (NSEvent) -> Void) -> (() -> Void)?
    private let install: Install
    private var uninstall: (() -> Void)?
    private var retry = RetryDelay()
    private var timer: DispatchSourceTimer?
    private var pending = false
    private var dwell = HoverDwell()
    private var delay = DispatchTimeInterval.never
    private var excluded = Set<String>()
    private var input: CloseWindowEnvironment.InputStamp?

    init(focus: OverviewFocus, install: @escaping Install = HoverFocusController.installMonitors) {
        self.focus = focus
        self.install = install
    }

    /// False only for an installation failure. Intentional pauses, including
    /// a remote pointer, keep the user's chosen routing policy.
    func configure(enabled: Bool, hundredths: Int, excluded: Set<String>,
                   now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard enabled else { stop(); return true }
        let newDelay = DispatchTimeInterval.milliseconds(hundredths * 10)
        if delay != newDelay || self.excluded != excluded {
            cancel()
            delay = newDelay
            self.excluded = excluded
        }
        guard timer == nil else { return true }
        guard retry.canAttempt(at: now) else { return false }
        guard let remove = install({ [weak self] event in self?.receive(event) }) else {
            retry.failed(at: now)
            return false
        }
        uninstall = remove
        retry.reset()
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.wake() } }
        timer = source
        source.resume()
        return true
    }

    private static func installMonitors(receive: @escaping @MainActor (NSEvent) -> Void) -> (() -> Void)? {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                          .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                          .scrollWheel, .beginGesture, .magnify, .rotate, .swipe]
        guard let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { event in
            MainActor.assumeIsolated { receive(event) }
        }) else { return nil }
        guard let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            MainActor.assumeIsolated { receive(event) }
            return event
        }) else {
            NSEvent.removeMonitor(global)
            return nil
        }
        return {
            NSEvent.removeMonitor(global)
            NSEvent.removeMonitor(local)
        }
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
        uninstall?()
        uninstall = nil
        retry.reset()
        timer?.cancel()
        timer = nil
    }

    func pointerReturned() {
        // The first movement on Mac can precede reinstallation of the
        // monitors. Start the same dwell even if the user stops at the edge.
        guard timer != nil, NSEvent.pressedMouseButtons == 0,
              let point = ShortcutRoutingPlatform.point else { return }
        move(to: point)
    }

    private func receive(_ event: NSEvent) {
        guard event.type == .mouseMoved, let point = event.cgEvent?.location ?? ShortcutRoutingPlatform.point
        else { cancel(); return }
        move(to: point)
    }

    private func move(to point: CGPoint) {
        guard let timer, point.x.isFinite, point.y.isFinite else { cancel(); return }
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
