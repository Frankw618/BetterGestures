import CoreGraphics
import Foundation
import GestureCore

/// The lock orders recognition, mode changes and action reservations. Target capture,
/// shortcut delivery and observer callbacks run outside it. HID checks for missed button
/// events run under the lock, as do the final checks and tagged mouse-up for early release
/// of the original native drag. Resuming that drag requires a matching release confirmation.
final class TouchPipeline: @unchecked Sendable {
    struct Settings: Sendable {
        var enabled = false
        var debug = false
        /// The key Settings window previews the same mapped gestures without posting their actions.
        var previewing = false
        var bindings: [Gesture: GestureAction] = [:]
        var excludedBundleIDs: Set<String> = []
        var tuning = RecognizerTuning()
        var frontmostPID: pid_t?
        var accessibilityTrusted = true
        var frontmostExcluded = false
        var optimizeThreeFingerDrag = false
        var nativeThreeFingerDragEnabled = false
        var overview = OverviewBindings()
        var restoreFocusAfterClose = true
        var hoverEnabled = false

        var gesturesEnabled: Bool { enabled && !frontmostExcluded }
        var needsTouchFrames: Bool { gesturesEnabled || debug }
        var capturesClicks: Bool { gesturesEnabled && accessibilityTrusted }
        var canOptimizeDrag: Bool { capturesClicks && optimizeThreeFingerDrag }

        /// Changing where the same keys go doesn't change the touch or button policy.
        func hasSameInputBindings(as other: Self) -> Bool {
            guard bindings.count == other.bindings.count else { return false }
            return bindings.allSatisfy { gesture, action in
                guard let otherAction = other.bindings[gesture] else { return false }
                switch (action, otherAction) {
                case (.shortcut(let key), .focusedShortcut(let otherKey)),
                     (.focusedShortcut(let key), .shortcut(let otherKey)):
                    return key.sameKeys(as: otherKey)
                default: return action == otherAction
                }
            }
        }
    }

    typealias Event = GestureEvent

    typealias Work = @Sendable () -> Void

    private struct HeldButtons {
        var tokens: [CGMouseButton: UInt64] = [:]
        var awaitingReleaseConfirmation: UInt64?
        var lastProbe = -Double.infinity
    }

    private var heldButtons: [UInt64: HeldButtons] = [:]
    // A rescan retires ownership, not a physical hold. Keep only a veto for
    // that device and button. It cannot authorize a click, release or redrag.
    private var retiredHolds: [TrackpadPress] = []
    private var currentSenders: [UInt64: UInt64]?
    private var stationaryPress: [UInt64: StationaryThreeAnchorPress] = [:]
    private var tracksStationaryPress = false
    private enum ButtonContinuity: Equatable { case live, unavailable, awaitingRelease(left: Bool, right: Bool) }
    private var buttonContinuity = ButtonContinuity.live
    private var dragTracker = NativeDragReleaseTracker()
    private var resumeTracker = NativeDragResumeTracker()
    private var dragSurfaces: [UInt64: CGSize] = [:]
    private var dragReleaseHandler: (@Sendable (TrackpadPress) -> Void)?
    // Pointer ownership changes independently of the user's saved preference.
    private var pointerIsRemote = false
    private var canOptimizeDrag: Bool { settings.canOptimizeDrag && !pointerIsRemote }
    private var setDragPolicy: (@Sendable (Bool) -> Void)?
    private let uptime: @Sendable () -> TimeInterval
    private let hardwareButtonDown: @Sendable (CGMouseButton) -> Bool
    private let pressedMouseButtons: @Sendable () -> Int
    private var nextID: UInt64 = 0
    func latestEventID() -> UInt64 { lock.withLock { nextID } }

    private let lock = NSLock()
    private var liveDisplay: LiveFrameDelivery?
    // Mode changes and input frames share one ordering.
    private var frames: [UInt64: TouchFrame] = [:]
    private var settings = Settings()
    private var drainingDevices = false
    // The Quartz sender lookup is published after the new touch listeners start.
    // During that interval an event from the old lookup cannot claim a new device.
    private var deviceGeneration: UInt64 = 0
    var clickDeviceGeneration: UInt64 { lock.withLock { deviceGeneration } }
    private let logger: DebugLogger
    private var debugFrames: DebugLogger.FrameSession?
    private let dispatcher: GestureActionDispatcher
    var hoverPriority: HoverPriority { dispatcher.hoverPriority }
    private var palmFilter = CornerPalmFilter()
    private var recognizer = GestureRecognizer(enabledGestures: [])
    private let focusOverview: GestureActionDispatcher.CaptureOverview?
    private let preflightOverview: GestureActionDispatcher.PreflightOverview?
    private let overviewQueue: DispatchQueue
    private let focusAtContact: Bool
    private var allowsEarlyOverview = true
    private struct SwipeSession {
        var tracker = OverviewSwipeTracker()
        var preparation: GestureActionDispatcher.OverviewPreparation?
        var contact: OverviewSwipeTracker.Entry?
        var requiresDirection = false

        mutating func blockUntilLift() {
            contact?.cancel()
            contact = nil
            preparation?.cancel()
            preparation = nil
            tracker.blockUntilLift()
        }
    }
    private var swipes: [UInt64: SwipeSession] = [:]
    private var awaitingLift: Set<UInt64> = []
    // An MT rescan may deliver the middle of an existing touch as its first
    // frame. Only an identifiable device and continuing contact can veto it.
    private var drainedFrames: [UInt64: TouchFrame] = [:]
    private var transientIDs: Set<UInt64> = []
    // Switching the key Settings window cancels shortcuts, but an already-started
    // native drag can cross that focus change, including on its very first mouse down.
    private var previewDragDevices: Set<UInt64> = []
    init(actionLifetime: DispatchTimeInterval = GestureActionDispatcher.defaultActionLifetime, logger: DebugLogger = DebugLogger(),
         sender: ShortcutSender = .production,
         focusOverview: GestureActionDispatcher.CaptureOverview? = nil,
         preflightOverview: GestureActionDispatcher.PreflightOverview? = nil,
         overviewQueue: DispatchQueue = .global(qos: .userInteractive),
         focusAtContact: Bool = true,
         hardwareButtonDown: @escaping @Sendable (CGMouseButton) -> Bool = { CGEventSource.buttonState(.hidSystemState, button: $0) },
         pressedMouseButtons: @escaping @Sendable () -> Int = { 0 },
         uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.hardwareButtonDown = hardwareButtonDown
        self.pressedMouseButtons = pressedMouseButtons
        self.focusOverview = focusOverview
        self.preflightOverview = preflightOverview
        self.overviewQueue = overviewQueue
        self.focusAtContact = focusAtContact
        self.uptime = uptime
        self.logger = logger
        dispatcher = GestureActionDispatcher(lifetime: actionLifetime, sender: sender, logger: logger)
    }

    convenience init(actionLifetime: DispatchTimeInterval = GestureActionDispatcher.defaultActionLifetime, logger: DebugLogger = DebugLogger(),
                     captureAction: @escaping GestureActionDispatcher.CaptureAction,
                     hardwareButtonDown: @escaping @Sendable (CGMouseButton) -> Bool = { CGEventSource.buttonState(.hidSystemState, button: $0) },
                     uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.init(actionLifetime: actionLifetime, logger: logger, sender: .init(prepare: captureAction, invalidate: {}),
                  hardwareButtonDown: hardwareButtonDown, uptime: uptime)
    }

    func apply(_ newValue: Settings) {
        lock.lock()
        var finishRedrag: Work?
        defer { lock.unlock(); finishRedrag?() }
        let previewChanged = settings.previewing != newValue.previewing
        if settings.debug != newValue.debug { debugFrames = newValue.debug ? .init() : nil }
        let settingsBindingsChanged = settings.bindings != newValue.bindings
        let inputBindingsChanged = settingsBindingsChanged && !settings.hasSameInputBindings(as: newValue)
        let inputPolicyChanged = settings.gesturesEnabled != newValue.gesturesEnabled || inputBindingsChanged ||
            settings.frontmostExcluded != newValue.frontmostExcluded ||
            settings.excludedBundleIDs != newValue.excludedBundleIDs ||
            settings.accessibilityTrusted != newValue.accessibilityTrusted
        let nextDrag = newValue.canOptimizeDrag && !pointerIsRemote
        let dragChanged = canOptimizeDrag != nextDrag
        let keepNativeDrag = canOptimizeDrag && nextDrag && !inputPolicyChanged
        dispatcher.updateForeground(newValue.frontmostPID)
        if settings.restoreFocusAfterClose != newValue.restoreFocusAfterClose {
            dispatcher.updateCloseReturn(newValue.restoreFocusAfterClose)
        }
        if settings.overview != newValue.overview || inputPolicyChanged || previewChanged {
            resetOverview(whileTouching: newValue.overview.enabled)
        }
        if inputPolicyChanged || dragChanged { finishRedrag = resetDragPolicyLocked(enabled: nextDrag) }
        if inputPolicyChanged || previewChanged || settingsBindingsChanged || settings.hoverEnabled != newValue.hoverEnabled {
            dispatcher.invalidateActions()
        }
        if inputPolicyChanged || previewChanged {
            if !keepNativeDrag { retireHeldButtons() }
            // Frames from a still-held contact must not start a fresh gesture in the new mode.
            let touching = Set(frames.compactMap { device, frame in frame.pressedTouches.isEmpty ? nil : device })
            if keepNativeDrag {
                previewDragDevices.formIntersection(touching)
                previewDragDevices.formUnion(touching.subtracting(awaitingLift).filter { frames[$0]?.builtIn == true })
            }
            awaitingLift = touching
            recognizer.reset(preservingContactsOn: previewDragDevices)
        }
        let allowStationary = newValue.capturesClicks && newValue.nativeThreeFingerDragEnabled &&
            !Gesture.threeAnchorTipTaps.isDisjoint(with: newValue.bindings.keys)
        if inputPolicyChanged || previewChanged || tracksStationaryPress != allowStationary ||
            dragChanged || settings.tuning != newValue.tuning {
            stationaryPress.removeAll()
        }
        tracksStationaryPress = allowStationary
        settings = newValue
        if inputBindingsChanged {
            recognizer.enabledGestures = Set(newValue.bindings.keys)
            // A potential tap, hold, press or three-anchor TipTap retains its
            // full recognition window, including when a fifth contact joins.
            allowsEarlyOverview = !newValue.bindings.keys.contains { gesture in
                switch gesture.kind {
                case .tap(let n), .hold(let n), .click(let n): n >= 4
                case .tipTap(let layout, _): layout == .threeAnchors
                }
            }
        }
        recognizer.tuning = newValue.tuning
        if inputPolicyChanged || previewChanged { reloadLiveLocked() }
    }

    func updateTuning(_ tuning: RecognizerTuning) {
        lock.withLock {
            if recognizer.tuning != tuning { stationaryPress.removeAll() }
            recognizer.tuning = tuning
        }
    }

    func updateOverviewBindings(_ bindings: OverviewBindings) {
        lock.withLock {
            guard settings.overview != bindings else { return }
            resetOverview(whileTouching: bindings.enabled)
            settings.overview = bindings
        }
    }

    func updateFrontmostPID(_ pid: pid_t?) {
        lock.withLock { dispatcher.updateForeground(pid) }
    }

    func deviceFocusChanged(pointerIsRemote remote: Bool?, invalidation: ShortcutSender.Invalidation = .all) {
        let finish: Work? = lock.withLock {
            dispatcher.invalidateActions(invalidation)
            if settings.overview.enabled { resetOverview(whileTouching: true) }
            // A keyboard-only transition or an inconclusive read does not end a drag.
            guard let remote, pointerIsRemote != remote else { return nil }
            pointerIsRemote = remote
            guard settings.canOptimizeDrag else { return nil }
            return resetDragPolicyLocked(enabled: canOptimizeDrag)
        }
        finish?()
    }

    // Publish policy in the same order as settings and device transitions. The
    // filter only sets its flag and schedules any cleanup on the event thread.
    func setDragPolicyHandler(_ handler: @escaping @Sendable (Bool) -> Void) {
        lock.withLock {
            setDragPolicy = handler
            handler(canOptimizeDrag)
        }
    }

    private func resetDragPolicyLocked(enabled: Bool) -> Work? {
        setDragPolicy?(enabled)
        dragTracker = NativeDragReleaseTracker()
        previewDragDevices.removeAll()
        return resetRedragLocked()
    }

    /// Decisions and later delivery outcomes are published in order.
    func setEventHandler(_ handler: @escaping @Sendable (Event) -> Void) {
        dispatcher.setEventHandler(handler)
    }

    func setDragReleaseHandler(_ handler: @escaping @Sendable (TrackpadPress) -> Void) {
        lock.withLock { dragReleaseHandler = handler }
    }

    func setDragSurfaces(_ surfaces: [UInt64: CGSize], transientIDs: Set<UInt64> = [],
                         identifiedDevices: Set<UInt64>? = nil) {
        lock.withLock {
            self.transientIDs = transientIDs
            if !drainedFrames.isEmpty {
                drainedFrames = drainedFrames.filter { id, _ in
                    !transientIDs.contains(id) && identifiedDevices?.contains(id) != false
                }
            }
            if dragSurfaces != surfaces { stationaryPress.removeAll() }
            dragSurfaces = surfaces
        }
    }

    /// A forwarded, nonzero movement still belongs to the drag that already ended.
    /// Only the event tap can issue this request and deliver the next logical press.
    func claimRedrag(_ released: TrackpadPress, _ next: TrackpadPress) -> Bool {
        lock.withLock {
            guard canOptimizeDrag, !drainingDevices, next.generation == deviceGeneration,
                  !awaitingLift.contains(next.device), heldButtons[next.device]?.tokens.isEmpty != false,
                  resumeTracker.claim(released: released, next: next, at: uptime()) else { return false }
            stationaryPress[next.device]?.cancel()
            heldButtons[next.device, default: HeldButtons()].tokens[.left] = next.id
            recognizer.physicalDrag(deviceID: next.device)
            refreshLiveLocked(on: next.device)
            return true
        }
    }

    func redragStillActive(_ press: TrackpadPress) -> Bool {
        lock.withLock {
            canOptimizeDrag && !drainingDevices && resumeTracker.stillActive(press, at: uptime())
        }
    }

    private func resetRedragLocked() -> Work? {
        guard let active = resumeTracker.cancel(), let dragReleaseHandler else { return nil }
        return { dragReleaseHandler(active) }
    }

    /// The event tap owns the native mouse press. Check the touch stream again at the
    /// point where it posts the release, as either the fingers or the setting may have changed.
    func commitDragRelease(_ press: TrackpadPress, post: () -> Bool) -> Bool {
        lock.withLock {
            guard !drainingDevices, press.generation == deviceGeneration, canOptimizeDrag,
                  heldButtons[press.device]?.tokens[.left] == press.id,
                  dragTracker.canRelease(press, at: uptime()) else { return false }
            dragTracker.invalidatePress()
            guard post() else { return false }
            heldButtons[press.device]?.awaitingReleaseConfirmation = press.id
            return true
        }
    }

    func confirmDragRelease(_ press: TrackpadPress) {
        lock.withLock {
            guard press.generation == deviceGeneration, heldButtons[press.device]?.tokens[.left] == press.id else { return }
            if canOptimizeDrag { resumeTracker.confirmRelease(press) }
            clearHeldButton(press)
            // A fresh tap can use the same anchors without restarting their resting clock.
            if previewDragDevices.remove(press.device) != nil, awaitingLift.contains(press.device),
               let frame = frames[press.device], frame.pressedTouches.count <= 2 {
                awaitingLift.remove(press.device)
            }
        }
    }

    /// HID can confirm that a button is down after missed edges, but cannot identify its
    /// device. Keep actual tokens for native pairing and never synthesize a release here.
    func observeButtons(_ observation: TrackpadButtonObservation) {
        lock.withLock {
            let resumed: Bool
            switch observation {
            case .routes(let generation, let senders):
                guard generation == deviceGeneration else { return }
                currentSenders = senders
                // A down sampled during the gap used an old sender map. A
                // changed mapping must not suppress an unrelated new device.
                retiredHolds.removeAll { !matchesPublishedDevice($0) }
                return
            case .unassigned(let press):
                guard press.generation == deviceGeneration, matchesPublishedDevice(press) else { return }
                // Never replace an identified veto with weaker evidence.
                guard !retiredHolds.contains(where: {
                    $0.device == press.device && $0.button == press.button && $0.unassignedNumber == nil
                }) else { return }
                rememberRetired(press)
                // A whole click can occur between two touch frames.
                recognizer.physicalDrag(deviceID: press.device)
                stationaryPress[press.device]?.cancel()
                swipes[press.device]?.blockUntilLift()
                return
            case .interrupted:
                buttonContinuity = .unavailable
                for (device, held) in heldButtons where held.tokens[.left] != nil {
                    stationaryPress[device]?.cancel()
                }
                resumed = false
            case .nativeUp(let button, let sender, let number, let time):
                if !retiredHolds.isEmpty {
                    retiredHolds.removeAll { press in
                        guard press.button == button, let original = press.unassignedNumber,
                              (time ?? .infinity) >= (press.eventUptime ?? 0) else { return false }
                        if !hardwareButtonDown(button) { return true }
                        guard number > 0, number == original else { return false }
                        return sender == press.sender || currentSenders?[sender] == press.device
                    }
                }
                resumed = true
            case .resumed:
                resumed = true
            }
            if unverifiedButtonHeld(streamResumed: resumed) {
                // A missed press may span zero touch frames. Apply the recognizer's existing
                // native-button cancellation immediately, without changing mouse ownership.
                for (id, frame) in frames where !frame.pressedTouches.isEmpty {
                    recognizer.physicalDrag(deviceID: id)
                }
            }
        }
    }

    /// Healthy frames never poll HID here. After observation resumes, follow only the
    /// buttons that were still down at recovery. Subsequent unrelated downs have a live stream.
    private func unverifiedButtonHeld(streamResumed: Bool = false) -> Bool {
        let left: Bool, right: Bool
        switch buttonContinuity {
        case .live:
            return false
        case .unavailable:
            left = hardwareButtonDown(.left)
            right = hardwareButtonDown(.right)
            if !streamResumed { return left || right }
        case let .awaitingRelease(checkLeft, checkRight):
            left = checkLeft && hardwareButtonDown(.left)
            right = checkRight && hardwareButtonDown(.right)
        }
        buttonContinuity = left || right ? .awaitingRelease(left: left, right: right) : .live
        return left || right
    }

    private func clearHeldButton(_ press: TrackpadPress) {
        guard heldButtons[press.device]?.tokens[press.button] == press.id else { return }
        stationaryPress[press.device]?.end(press)
        heldButtons[press.device]?.tokens[press.button] = nil
        if press.button == .left { heldButtons[press.device]?.awaitingReleaseConfirmation = nil }
        if heldButtons[press.device]?.tokens.isEmpty == true { heldButtons[press.device] = nil }
        refreshLiveLocked(on: press.device)
    }

    private func matchesPublishedDevice(_ press: TrackpadPress) -> Bool {
        guard let sender = press.sender, let currentSenders else { return true }
        if let device = currentSenders[sender] { return device == press.device }
        // HID can recover later than touch. Keep the veto until attribution is known.
        return !currentSenders.values.contains(press.device)
    }

    private func rememberRetired(_ press: TrackpadPress) {
        retiredHolds.removeAll { $0.device == press.device && $0.button == press.button }
        retiredHolds.append(press)
    }

    private func retireHeldButtons() {
        for (device, held) in heldButtons {
            for (button, id) in held.tokens {
                // A known down is tied to the device. Only a provisional down
                // during rescan needs its sender checked against the new map.
                rememberRetired(.init(device: device, button: button, id: id, generation: deviceGeneration))
            }
        }
        heldButtons.removeAll()
        retiredHolds.removeAll { !hardwareButtonDown($0.button) }
    }

    private func stillHeldAfterReset(_ frame: TouchFrame) -> Bool {
        guard !retiredHolds.isEmpty else { return false }
        let device = frame.deviceID
        // Exact releases arrive through handlePress. Probe only at contact
        // transitions to recover a missing up without polling every frame.
        if frames[device]?.pressedIDs != frame.pressedIDs {
            retiredHolds.removeAll { $0.device == device && !hardwareButtonDown($0.button) }
        }
        return retiredHolds.contains { $0.device == device }
    }

    /// A matching button-up can arrive after the last touch frame.
    func liveSnapshot() -> LiveSnapshot {
        lock.withLock { makeLiveSnapshotLocked() }
    }

    private func makeLiveSnapshotLocked() -> LiveSnapshot {
        let previewFrames = frames.mapValues { recognizer.tipTapFrame(for: $0) }
        var tipTapOnlyPalmIDs: [UInt64: Int] = [:]
        for (device, preview) in previewFrames where frames[device]?.ignoredPalmID == nil {
            tipTapOnlyPalmIDs[device] = preview.ignoredPalmID
        }
        return LiveSnapshot(frames: previewFrames, heldButtons: heldButtons.mapValues { Set($0.tokens.keys) },
                            tipTapOnlyPalmIDs: tipTapOnlyPalmIDs)
    }

    @MainActor
    func observeLive(_ receive: @escaping LiveFrameDelivery.Receiver) -> (UUID, LiveSnapshot) {
        lock.withLock {
            let initial = makeLiveSnapshotLocked()
            let display = LiveFrameDelivery(initial: initial, receive: receive) { [weak self] token in
                self?.deliverLive(token)
            }
            liveDisplay = display
            return (display.id, initial)
        }
    }

    @MainActor
    func stopObservingLive(_ token: UUID) {
        lock.withLock {
            if liveDisplay?.id == token { liveDisplay = nil }
        }
    }

    @MainActor
    private func deliverLive(_ token: UUID) {
        let delivery = lock.withLock {
            liveDisplay?.id == token ? liveDisplay?.take() : nil
        }
        if let (snapshot, receive) = delivery { receive(snapshot) }
    }

    private func refreshLiveLocked(on device: UInt64) {
        guard let liveDisplay else { return }
        let raw = frames[device]
        let visible = raw.map { recognizer.tipTapFrame(for: $0) }
        liveDisplay.update(device: device, frame: visible, tipTapOnlyPalm: raw?.ignoredPalmID == nil ? visible?.ignoredPalmID : nil,
                           buttons: heldButtons[device].map { Set($0.tokens.keys) })
    }

    private func reloadLiveLocked() {
        guard let liveDisplay else { return }
        liveDisplay.replace(with: makeLiveSnapshotLocked())
    }

    func latestFrames() -> [UInt64: TouchFrame] {
        lock.withLock { frames }
    }

    func handle(_ frame: TouchFrame) {
        prepare(frame)?()
    }

    /// Changing an overview switch must not reset anchors, drag ownership or queued keys.
    private func resetOverview(whileTouching: Bool) {
        for device in swipes.keys { swipes[device]?.blockUntilLift() }
        swipes.removeAll()
        if whileTouching {
            for (device, frame) in frames where !frame.pressedTouches.isEmpty {
                swipes[device, default: .init()].blockUntilLift()
            }
        }
    }

    /// The bridge orders this short state transition by frame arrival. It invokes returned work
    /// immediately on the same callback after dropping its ordering lock.
    func prepare(_ rawFrame: TouchFrame) -> Work? {
        prepare(rawFrame) { _ in }
    }

    func prepare(_ rawFrame: TouchFrame, observeMotion: (TouchFrame) -> Void) -> Work? {
        let started = DispatchTime.now()
        lock.lock()
        guard !drainingDevices else { lock.unlock(); return nil }
        if !drainedFrames.isEmpty, let prior = drainedFrames.removeValue(forKey: rawFrame.deviceID),
           prior.builtIn == rawFrame.builtIn, rawFrame.timestamp >= prior.timestamp,
           rawFrame.pressedTouches.contains(where: { $0.phase == .touching && prior.pressedIDs.contains($0.id) }) {
            awaitingLift.insert(rawFrame.deviceID)
        }
        let unverifiedDown = unverifiedButtonHeld() || stillHeldAfterReset(rawFrame)
        let buttonHeld = physicalButtonHeld(in: rawFrame) || unverifiedDown
        let (frame, transition) = palmFilter.process(rawFrame)
        defer {
            refreshLiveLocked(on: frame.deviceID)
            lock.unlock()
            // Still in bridge order, outside the touch lock. Only a confirmed
            // palm can turn a raw multi-contact frame into pointer movement.
            observeMotion(frame)
        }
        let previous = settings.overview.enabled ? frames[frame.deviceID] : nil
        frames[frame.deviceID] = frame
        let pressed = frame.pressedTouches.count
        if !swipes.isEmpty, pressed == 0 || transition == .previousContactsLifted,
           var previousSwipe = swipes.removeValue(forKey: frame.deviceID) {
            previousSwipe.blockUntilLift()
        }

        switch transition {
        case .confirmedSolitaryPalm(let palm):
            recognizer.discardSolitaryPalm(palm, on: frame.deviceID)
            awaitingLift.remove(frame.deviceID)
        case .previousContactsLifted:
            awaitingLift.remove(frame.deviceID)
        case .confirmedPreexistingPalm(let palm, let firstFinger):
            if !awaitingLift.contains(frame.deviceID) {
                recognizer.confirmPreexistingPalm(palm, firstFinger: firstFinger, on: frame.deviceID)
            }
        case .confirmedOverlappingPalm(let palm):
            if !awaitingLift.contains(frame.deviceID) {
                recognizer.discardOverlappingPalm(palm, on: frame.deviceID)
            }
        case .none: break
        }
        let waiting = awaitingLift.contains(frame.deviceID)
        var permitsHeldTipTap = false
        if tracksStationaryPress && frame.builtIn && !waiting, let size = dragSurfaces[frame.deviceID] {
            stationaryPress[frame.deviceID, default: .init()].receive(frame, at: uptime(), size: size,
                minHold: recognizer.tuning.tipTapAnchorMinHold)
            if buttonHeld, !unverifiedDown, let held = heldButtons[frame.deviceID], held.tokens.count == 1,
               let id = held.tokens[.left], held.awaitingReleaseConfirmation == nil,
               resumeTracker.activePress?.device != frame.deviceID {
                let press = TrackpadPress(device: frame.deviceID, button: .left, id: id, generation: deviceGeneration)
                permitsHeldTipTap = stationaryPress[frame.deviceID]?.permitsTipTap(during: press) == true
            }
        }
        if let debugFrames {
            logger.enqueue(rawFrame, in: debugFrames, context: .init(uptime: uptime(), held: buttonHeld,
                           waitingForLift: waiting, effectiveCount: pressed, generation: deviceGeneration,
                           permitsHeldTipTap: permitsHeldTipTap))
        }
        let trackDrag = canOptimizeDrag && rawFrame.builtIn && (!waiting || previewDragDevices.contains(frame.deviceID))
        var release: TrackpadPress?
        if trackDrag {
            let now = uptime()
            let size = dragSurfaces[frame.deviceID] ?? .zero
            let finishRedrag = resumeTracker.observe(frame, widthMM: size.width, heightMM: size.height, at: now)
            release = finishRedrag ?? dragTracker.observe(frame, at: now)
        }
        if waiting {
            if trackDrag { _ = recognizer.process(frame, physicalButtonHeld: true) }
            if pressed == 0 {
                awaitingLift.remove(frame.deviceID)
                previewDragDevices.remove(frame.deviceID)
            }
            if let release, let dragReleaseHandler { return { dragReleaseHandler(release) } }
            return nil
        }
        var results: [RecognitionEvent] = []
        if transition == .previousContactsLifted {
            // Every preceding ID left in the frame where the new solitary corner arrived.
            let lift = TouchFrame(timestamp: frame.timestamp, deviceID: frame.deviceID, touches: [])
            results = recognizer.process(lift, physicalButtonHeld: buttonHeld)
        }
        let current = recognizer.process(frame, physicalButtonHeld: buttonHeld, permitsStationaryThreeAnchorTap: permitsHeldTipTap)
        if results.isEmpty { results = current } else { results += current }
        var work = prepare(results, started: started)
        if settings.overview.enabled, pressed > 0, let focusOverview, settings.capturesClicks,
           !settings.previewing, !pointerIsRemote,
           pressed >= 3 || swipes[frame.deviceID] != nil {
            let id = frame.deviceID
            var session = swipes[id] ?? SwipeSession()
            // A staggered landing can end an unfinished TipTap. Only a
            // subsequent full vertical swipe may win this ambiguous sequence.
            // A recognized gesture or any other rejection still vetoes it.
            let extraFingers = !results.isEmpty && results.allSatisfy {
                if case .rejected(_, .extraFingerLanded) = $0 { return true }
                return false
            } && (!frame.builtIn || CornerPalmFilter.isolatedEdgeContact(in: frame.pressedTouches) == nil)
            if extraFingers { session.requiresDirection = true }
            let allowEarly = allowsEarlyOverview && !session.requiresDirection
            let landing = OverviewSwipe(destination: .onContact, fingers: pressed, builtIn: frame.builtIn)
            let onContact = focusAtContact && allowEarly && settings.overview.permits(landing)
            // The recognizer can prove a fourth contact is the palm for this
            // TipTap before it is safe to change physical click counting.
            let tipTapPalm = pressed == 4 && frame.builtIn && !session.tracker.interrupted && frame.ignoredPalmID == nil &&
                recognizer.tipTapFrame(for: frame).ignoredPalmID != nil
            if let entry = session.tracker.process(frame, previous: previous, bindings: settings.overview,
                                                   blocked: buttonHeld || (!results.isEmpty && !extraFingers) || tipTapPalm,
                                                   allowEarly: allowEarly && !onContact) {
                recognizer.consumeSwipe(deviceID: id)
                let prepared = session.preparation?.take()
                session.preparation = nil
                if session.contact != nil {
                    // Direction now belongs to macOS. The landing already
                    // made the only focus request for this touch sequence.
                    entry.cancel()
                } else if case .exit = prepared {
                    entry.cancel()
                } else {
                    let capture = if case .ready(let ready) = prepared { ready } else { focusOverview }
                    work = dispatcher.reserveOverview(entry, started: started, excluded: settings.excludedBundleIDs,
                                                      capture: capture)
                }
            } else if !session.tracker.awaitingDirection {
                if session.tracker.interrupted { session.contact?.cancel() }
                session.preparation?.cancel()
                session.preparation = nil
            } else if onContact, session.contact == nil {
                // Both directions have the same target. Capture it immediately,
                // without consuming the touch, posting a key or moving the pointer.
                let prepared = session.preparation?.take()
                session.preparation = nil
                if case .exit = prepared {
                    session.blockUntilLift()
                } else {
                    let entry = OverviewSwipeTracker.Entry(landing)
                    session.contact = entry
                    let capture = if case .ready(let ready) = prepared { ready } else { focusOverview }
                    work = dispatcher.reserveOverview(entry, started: started, excluded: settings.excludedBundleIDs,
                                                      capture: capture)
                }
            } else if session.contact == nil, session.preparation == nil, let preflightOverview {
                let preparation = dispatcher.prepareOverview(started: started, excluded: settings.excludedBundleIDs)
                session.preparation = preparation
                work = { [overviewQueue] in
                    overviewQueue.async { preparation.read(preflightOverview) }
                }
            }
            swipes[id] = session
        }
        if let release, let dragReleaseHandler {
            return { [work] in dragReleaseHandler(release); work?() }
        }
        return work
    }

    /// Reconcile a missed release at a raw lift or fresh touchdown. A physical drag may
    /// continue while all fingertips briefly leave the sensor. Combined HID state can
    /// prove a button is up, but a down from another device cannot claim this gesture.
    private func physicalButtonHeld(in frame: TouchFrame) -> Bool {
        let device = frame.deviceID
        guard var held = heldButtons[device] else { return false }
        let previous = frames[device]
        let shouldProbe: Bool
        if frame.pressedTouches.isEmpty {
            shouldProbe = previous?.touches.contains(where: { $0.phase.isPressed }) == true
        } else {
            shouldProbe = frame.timestamp - held.lastProbe >= 0.1 && frame.pressedTouches.contains { touch in
                previous?.touches.contains(where: { $0.id == touch.id && $0.phase.isPressed }) != true
            }
        }
        if shouldProbe {
            held.lastProbe = frame.timestamp
            // Our HID post can clear the global button before the tagged release reaches the
            // session event tap. Keep the two anchors paused until delivery or a full lift.
            let previousLeft = held.tokens[.left]
            held.tokens = held.tokens.filter { button, id in
                if button == .left, id == resumeTracker.activePress?.id { return true }
                if button == .left, id == held.awaitingReleaseConfirmation, !frame.pressedTouches.isEmpty { return true }
                return hardwareButtonDown(button)
            }
            if let previousLeft, held.tokens[.left] == nil {
                stationaryPress[device]?.end(.init(device: device, button: .left, id: previousLeft, generation: deviceGeneration))
            }
            heldButtons[device] = held.tokens.isEmpty ? nil : held
        }
        return !held.tokens.isEmpty
    }

    func handlePress(_ press: TrackpadPress, _ phase: TrackpadPress.Phase) -> Bool {
        let started = DispatchTime.now()
        let (work, swallow): (Work?, Bool) = lock.withLock {
            let device = press.device
            if phase == .up, !retiredHolds.isEmpty { retiredHolds.removeAll { $0 == press } }
            guard !drainingDevices, press.generation == deviceGeneration else {
                // An obsolete token can only suppress recognition. Never use it
                // as proof of a fresh click or as authority to post a release.
                if phase == .down && matchesPublishedDevice(press) {
                    rememberRetired(press)
                    recognizer.physicalDrag(deviceID: device)
                }
                return (nil, false)
            }
            if phase == .up {
                let orphan = resumeTracker.end(press)
                if canOptimizeDrag { _ = dragTracker.observe(press, phase: phase, at: uptime()) }
                clearHeldButton(press)
                if let orphan, let dragReleaseHandler { return ({ dragReleaseHandler(orphan) }, false) }
                return (nil, false)
            }
            guard settings.capturesClicks else { return (nil, false) }
            if settings.overview.enabled { swipes[device]?.blockUntilLift() }
            let waiting = awaitingLift.contains(device)
            let trackDrag = canOptimizeDrag && frames[device]?.builtIn == true
            if waiting && !(trackDrag && previewDragDevices.contains(device) && press.button == .left) { return (nil, false) }
            if trackDrag {
                if let release = dragTracker.observe(press, phase: phase, at: uptime()),
                   let dragReleaseHandler {
                    return ({ dragReleaseHandler(release) }, false)
                }
            }
            if phase == .drag, heldButtons[device]?.tokens[press.button] == press.id { return (nil, false) }
            if phase == .down, !retiredHolds.isEmpty {
                retiredHolds.removeAll { $0.device == device && $0.button == press.button }
            }
            let freshLeft = phase == .down && press.button == .left && heldButtons[device] == nil
            if press.button == .left, let prior = heldButtons[device]?.tokens[.left], prior != press.id {
                stationaryPress[device]?.end(.init(device: device, button: .left, id: prior, generation: deviceGeneration))
            }
            if !freshLeft { stationaryPress[device]?.cancel() }
            if press.button == .left { heldButtons[device]?.awaitingReleaseConfirmation = nil }
            heldButtons[device, default: HeldButtons()].tokens[press.button] = press.id
            heldButtons[device]?.lastProbe = frames[device]?.timestamp ?? -.infinity
            defer { refreshLiveLocked(on: device) }
            if waiting { return (nil, false) }
            if phase == .drag {
                recognizer.physicalDrag(deviceID: device)
                return (nil, false)
            }
            let results = recognizer.click(deviceID: device)
            let work = prepare(results, started: started, replacing: press)
            guard case .recognized(let gesture)? = results.last, case .click = gesture.kind else {
                if tracksStationaryPress && freshLeft && !retiredHolds.contains(where: { $0.device == device }) &&
                    buttonContinuity == .live && resumeTracker.activePress?.device != device {
                    stationaryPress[device]?.begin(press, at: uptime())
                }
                return (work, false)
            }
            stationaryPress[device]?.cancel()
            if canOptimizeDrag, press.button == .left, frames[device]?.builtIn == true { dragTracker.invalidatePress() }
            return (work, true)
        }
        work?()
        return swallow
    }

    /// Revoke old work before the bridge waits for outstanding window captures. A late callback
    /// from this group of devices must not start a new gesture while the bridge is draining.
    func beginDeviceDrain() {
        let finishRedrag: Work? = lock.withLock {
            guard !drainingDevices else { return nil }
            drainingDevices = true
            resetOverview(whileTouching: false)
            stationaryPress.removeAll()
            dragTracker = NativeDragReleaseTracker()
            retireHeldButtons()
            dispatcher.invalidateActions()
            // A held physical press already has its own retirement and
            // release rules, including fresh TipTaps with resting anchors.
            // If a second scan beats this device's first callback, its
            // previous fingers have not yet been accounted for.
            let touching = frames.filter { id, frame in
                !frame.pressedIDs.isEmpty && !transientIDs.contains(id) && !retiredHolds.contains { $0.device == id }
            }
            drainedFrames.merge(touching) { _, latest in latest }
            frames.removeAll()
            reloadLiveLocked()
            return resetRedragLocked()
        }
        finishRedrag?()
    }

    /// when listening stops or devices are rescanned: fingers left "down" on a device that stopped
    /// sending frames shouldn't affect the next physical click.
    func reset() {
        lock.lock()
        let finishRedrag = resetRedragLocked()
        defer { lock.unlock(); finishRedrag?() }
        drainingDevices = false
        resetOverview(whileTouching: false)
        stationaryPress.removeAll()
        if settings.debug { debugFrames = .init() }
        dragTracker = NativeDragReleaseTracker()
        dragSurfaces.removeAll()
        retireHeldButtons()
        currentSenders = nil
        deviceGeneration &+= 1
        resumeTracker = NativeDragResumeTracker()
        dispatcher.invalidateActions()
        recognizer.reset()
        palmFilter = CornerPalmFilter()
        awaitingLift.removeAll()
        previewDragDevices.removeAll()
        frames.removeAll()
        reloadLiveLocked()
    }

    /// Called only from capture and delivery, after the recognizer unlocks.
    /// A rapid re-drag has a logical down even after the HID button is up.
    private func permitsCommandClick(replacing press: TrackpadPress?) -> Bool {
        // One combined sample covers the middle and all side buttons. Only
        // the two buttons handled by the event tap can ever be replaced.
        guard press?.overlapsUnattributedButton != true, pressedMouseButtons() & ~0b11 == 0 else { return false }
        let left = hardwareButtonDown(.left)
        let right = hardwareButtonDown(.right)
        return lock.withLock {
            guard resumeTracker.activePress == nil,
                  !heldButtons.values.contains(where: { $0.awaitingReleaseConfirmation != nil }) else { return false }
            guard left || right else { return true }
            // A mapped physical click replaces its own swallowed down only.
            guard let press, press.generation == deviceGeneration,
                  heldButtons[press.device]?.tokens[press.button] == press.id,
                  heldButtons.count == 1, heldButtons[press.device]?.tokens.count == 1 else { return false }
            return press.button == .left ? !right : !left
        }
    }

    /// Called under the recognizer lock. Only scheduling and immutable decision data belong here.
    private func prepare(_ results: [RecognitionEvent], started: DispatchTime, replacing press: TrackpadPress? = nil) -> Work? {
        guard !results.isEmpty else { return nil }
        let recognizedAt = DispatchTime.now()
        let date = Date()
        var captures: [Work] = []
        for result in results {
            nextID &+= 1
            let gesture: Gesture
            let outcome: GestureOutcome
            switch result {
            case .rejected(let rejected, let reason):
                gesture = rejected
                outcome = .rejected(reason)
            case .recognized(let recognized):
                gesture = recognized
                if settings.frontmostExcluded { outcome = .excludedApplication }
                else if !settings.enabled { outcome = .disabled }
                else if settings.previewing { outcome = .preview }
                else if !settings.accessibilityTrusted { outcome = .permissionDenied }
                else { outcome = .pending }
            }
            let event = Event(id: nextID, date: date, gesture: gesture, action: settings.bindings[gesture],
                              outcome: outcome, timing: GestureTiming(recognition: GestureTiming.elapsed(started, recognizedAt)))
            dispatcher.publish(event, debug: settings.debug)
            if outcome == .pending, let action = event.action {
                let canClick: (@Sendable () -> Bool)? = if action == .commandClick {
                    { [weak self] in self?.permitsCommandClick(replacing: press) == true }
                } else { nil }
                captures.append(dispatcher.reserve(event, action: action, recognizedAt: recognizedAt,
                                                   excludedBundleIDs: settings.excludedBundleIDs, debug: settings.debug,
                                                   canCommandClick: canClick))
            }
        }
        if captures.count <= 1 { return captures.first }
        return { [captures] in for capture in captures { capture() } }
    }

}
