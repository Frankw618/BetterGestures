import AppKit
import os

/// Observe mouse movement only while enabled. The button/drag filter remains
/// untouched. Neither monitor consumes events or listens to keyboard content.
@MainActor
final class HoverFocusController {
    private let focus: OverviewFocus
    private let worker = DispatchQueue(label: "dev.ozberk.BetterGestures.hover", qos: .userInitiated)
    private let generation = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let priority: HoverPriority
    private var dwellRevision: UInt64 = 0
    typealias Install = @MainActor (@escaping @MainActor (NSEvent) -> Void) -> (() -> Void)?
    private let install: Install
    private var uninstall: (() -> Void)?
    private var retry = RetryDelay()
    private var timer: DispatchSourceTimer?
    private var pending = false
    private var dwell = PointerDwell<CGPoint>()
    private var delay = DispatchTimeInterval.never
    private var excluded = Set<String>()
    private var input: CloseWindowEnvironment.InputStamp?
    private let deviceHover: DeviceHover?
    private var interrupted: (dwell: PointerDwell<CGPoint>, initial: DeviceHover.Visit.Stamp, visit: DeviceHover.Visit)?

    init(focus: OverviewFocus, deviceHover: DeviceHover? = nil,
         priority: HoverPriority = HoverPriority(),
         install: @escaping Install = HoverFocusController.installMonitors) {
        self.focus = focus
        self.priority = priority
        self.deviceHover = deviceHover
        self.install = install
    }

    /// False only for an installation failure. Intentional pauses, including
    /// a remote pointer, keep the user's chosen routing policy.
    func configure(enabled: Bool, delay newDelay: DispatchTimeInterval, excluded: Set<String>,
                   now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard enabled else { stop(); return true }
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
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .otherMouseUp,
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
        interrupted = nil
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
        if pending || interrupted != nil { cancel() }
    }

    func stop() {
        cancel()
        uninstall?()
        uninstall = nil
        retry.reset()
        timer?.cancel()
        timer = nil
    }

    func pointerReturned(revision: UInt64) {
        // The first movement on Mac can precede reinstallation of the
        // monitors. Start the same dwell even if the user stops at the edge.
        guard timer != nil, NSEvent.pressedMouseButtons == 0,
              let point = ShortcutRoutingPlatform.point else { return }
        guard revision == priority.current else { return }
        move(to: point, actualMotion: false, revision: revision)
    }

    private func receive(_ event: NSEvent) {
        // NSEvent numbers mouse buttons from zero. Observe both edges of
        // button 8 without consuming either one or masking real clicks.
        if event.type == .otherMouseDown, event.buttonNumber == 7, deviceHover?.returningToMac == true {
            let saved = dwell
            let previous = input
            cancel()
            // Record both edges even if a focused shortcut has retired the dwell.
            let visit = deviceHover?.returnButton(isDown: true, stamp: CloseWindowEnvironment.inputStamp(),
                                                  sender: event.cgEvent.map(TrackpadClickSource.sender(of:)) ?? 0)
            if let previous, let visit, dwellRevision == priority.current {
                interrupted = (saved, previous, visit)
            }
            return
        }
        if event.type == .otherMouseUp {
            guard event.buttonNumber == 7, let deviceHover, deviceHover.returningToMac,
                  let visit = deviceHover.returnButton(isDown: false, stamp: CloseWindowEnvironment.inputStamp(),
                                                       sender: event.cgEvent.map(TrackpadClickSource.sender(of:)) ?? 0),
                  let saved = interrupted, saved.visit === visit, dwellRevision == priority.current
            else { interrupted = nil; return }
            let token = generation.withLock { $0 }
            deviceHover.confirmReturn(visit, since: saved.initial) { [weak self] stamp in
                guard let self, var saved = self.interrupted, saved.visit === visit else { return }
                self.interrupted = nil
                guard let stamp, let timer = self.timer, self.generation.withLock({ $0 == token }),
                      self.dwellRevision == self.priority.current, NSEvent.pressedMouseButtons == 0,
                      let point = ShortcutRoutingPlatform.point, let due = saved.dwell.resume(at: point, now: .now())
                else { return }
                self.dwell = saved.dwell
                self.input = stamp
                self.pending = true
                timer.schedule(deadline: due)
            }
            return
        }
        guard event.type == .mouseMoved else { cancel(); return }
        let movement = event.cgEvent
        // A click's zero-delta modifier restoration is not a new hover.
        if let movement, ShortcutRoutingPlatform.isModifierRestore(movement) { return }
        // An AppKit-only event may lack the underlying Quartz event. Keep
        // the original timestamp in that case, never the callback time.
        let timestamp = movement?.timestamp ?? 0
        let uptime = timestamp > 0 ? timestamp : UInt64(exactly: (event.timestamp * 1e9).rounded(.down))
        guard let uptime, let revision = priority.revision(forMotionAt: uptime),
              let point = movement?.location ?? ShortcutRoutingPlatform.point else { return }
        interrupted = nil
        move(to: point, actualMotion: true, revision: revision)
    }

    private func move(to point: CGPoint, actualMotion: Bool, revision: UInt64) {
        guard let timer, point.x.isFinite, point.y.isFinite else { cancel(); return }
        let now = DispatchTime.now()
        guard let due = dwell.move(to: point, at: now, delay: delay) else { return }
        dwellRevision = revision
        if actualMotion { deviceHover?.pointerMoved(at: now) }
        generation.withLock { $0 &+= 1 }
        input = CloseWindowEnvironment.inputStamp()
        guard !pending else { return }
        pending = true
        timer.schedule(deadline: due)
    }

    private func wake() {
        guard let timer, pending else { return }
        let now = DispatchTime.now()
        let lastMotion = deviceHover?.motion.latest
        switch dwell.wake(at: now, lastMotion: lastMotion) {
        case .idle: pending = false
        case .wait(let next): timer.schedule(deadline: next)
        case .focus(let point):
            pending = false
            let revision = dwellRevision
            guard revision == priority.current, let input,
                  let front = ActionContext.foreground().0, NSEvent.pressedMouseButtons == 0 else { return }
            let token = generation.withLock { $0 }
            let context = ActionContext(excludedBundleIDs: excluded, frontmostPID: front,
                                        requiresOriginalForeground: false, recognizedAt: now) { [generation, priority] in
                revision == priority.current && generation.withLock { $0 == token }
            }
            priority.schedule(context, on: worker) { [weak self, focus] check in
                defer {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation.withLock({ $0 == token }) else { return }
                        self.dwell.finish()
                        self.input = nil
                    }
                }
                guard check.current(), ShortcutRoutingPlatform.point == point,
                      CloseWindowEnvironment.inputStamp() == input else { return }
                focus.hover(at: point, check: check, input: input)
            }
        }
    }
}
