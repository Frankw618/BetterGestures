import Foundation

/// an event the recognizer produced for one frame. `rejected` shows up in the debug log, for tuning.
public enum RecognitionEvent: Sendable, Equatable {
    case recognized(Gesture)
    case rejected(Gesture, reason: RejectionReason)
}

/// why a gesture wasn't recognized. turned into text by the ui layer.
/// distances are normalized, times are seconds; `limit` is the threshold that was exceeded.
public enum RejectionReason: Sendable, Equatable {
    /// an unexpected extra finger landed during a tiptap.
    case extraFingerLanded
    /// The corner contact supporting a four-contact interpretation moved, lifted or became ambiguous.
    case cornerContactChanged
    case anchorLifted
    case anchorMoved(Double, limit: Double)
    case tapperMoved(Double, limit: Double)
    /// the tap or tiptap took too long.
    case tooLong(Double, limit: Double)
    /// tapping fingers are on both sides of the resting fingers; direction is unclear.
    case tappersOnBothSides
    /// a finger moved too far during a tap.
    case moved(Double, limit: Double)
}

/// thresholds. distances are normalized (trackpad width/height = 1), times are seconds.
public struct RecognizerTuning: Sendable, Equatable, Codable {
    /// 3/4/5-finger tap: max time from the first finger landing to the last one lifting.
    public var tapMaxDuration = 0.35
    /// 3/4/5-finger tap: max distance any finger moves from where it landed.
    public var tapMaxMovement = 0.03
    /// double tap: max gap between the end of the first tap and the start of the second.
    /// if a double tap is mapped, the single tap is delayed by this much.
    public var doubleTapWindow = 0.25
    /// hold: how long the fingers have to stay still to trigger.
    public var holdDuration = 0.5
    /// hold: max movement of any finger.
    public var holdMaxMovement = 0.03
    /// tiptap: the resting finger(s) must stay within the movement tolerance this long before the other lands.
    /// tells it apart from fingers tapping together (e.g. the system's secondary click).
    public var tipTapAnchorMinHold = 0.15
    /// tiptap: max movement around a resting position before and during the tap.
    public var tipTapAnchorMaxMovement = 0.02
    /// Measured lift-off deflection on a two-anchor tap. Scale down with stricter tuning.
    var tipTapAnchorLiftOffLimit: Double {
        tipTapAnchorMaxMovement + min(0.0075, tipTapAnchorMaxMovement * 0.375)
    }
    /// tiptap: max time the tapping finger(s) stay down.
    public var tipTapMaxDuration = 0.30
    /// tiptap: max movement of the tapping finger(s).
    public var tipTapMaxMovement = 0.03
    /// two-finger tiptap: the second tapping finger has to land at most this long after the first.
    public var tipTapPairWindow = 0.08

    public init() {}

    public enum Field: String, CodingKey, CaseIterable, Sendable {
        case tapMaxDuration, tapMaxMovement, doubleTapWindow, holdDuration, holdMaxMovement
        case tipTapAnchorMinHold, tipTapAnchorMaxMovement, tipTapMaxDuration, tipTapMaxMovement, tipTapPairWindow

        public enum Unit { case duration, distance }
        public var unit: Unit {
            switch self {
            case .tapMaxDuration, .doubleTapWindow, .holdDuration, .tipTapAnchorMinHold, .tipTapMaxDuration, .tipTapPairWindow: .duration
            case .tapMaxMovement, .holdMaxMovement, .tipTapAnchorMaxMovement, .tipTapMaxMovement: .distance
            }
        }

        /// Convenient editing ranges. A hand-edited file may legitimately use a value outside them.
        public var sliderRange: ClosedRange<Double> {
            switch self {
            case .tapMaxDuration: 0.1...1
            case .doubleTapWindow: 0.1...0.6
            case .holdDuration: 0.2...1.5
            case .tipTapAnchorMinHold: 0...0.5
            case .tipTapMaxDuration: 0.1...0.8
            case .tipTapPairWindow: 0.02...0.2
            case .tapMaxMovement, .holdMaxMovement, .tipTapAnchorMaxMovement, .tipTapMaxMovement: 0.005...0.1
            }
        }

        public var keyPath: WritableKeyPath<RecognizerTuning, Double> {
            switch self {
            case .tapMaxDuration: \.tapMaxDuration
            case .tapMaxMovement: \.tapMaxMovement
            case .doubleTapWindow: \.doubleTapWindow
            case .holdDuration: \.holdDuration
            case .holdMaxMovement: \.holdMaxMovement
            case .tipTapAnchorMinHold: \.tipTapAnchorMinHold
            case .tipTapAnchorMaxMovement: \.tipTapAnchorMaxMovement
            case .tipTapMaxDuration: \.tipTapMaxDuration
            case .tipTapMaxMovement: \.tipTapMaxMovement
            case .tipTapPairWindow: \.tipTapPairWindow
            }
        }

        public func accepts(_ value: Double) -> Bool {
            guard value.isFinite, value >= 0 else { return false }
            if unit == .duration {
                // Leave one second of headroom for clock conversion and the flush timer's tolerance.
                return (value + 1) * 1_000_000_000 < Double(Int64.max)
            }
            return true
        }
    }

    /// Missing fields keep their defaults, so the config can hold only the thresholds that changed.
    public init(from decoder: any Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: Field.self)
        for field in Field.allCases {
            guard let value = try container.decodeIfPresent(Double.self, forKey: field) else { continue }
            guard field.accepts(value) else {
                throw DecodingError.dataCorruptedError(forKey: field, in: container, debugDescription: "Invalid recognition threshold.")
            }
            self[keyPath: field.keyPath] = value
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Field.self)
        for field in Field.allCases { try container.encode(self[keyPath: field.keyPath], forKey: field) }
    }
}

/// pure state machine that turns touch frames into gestures. each device is tracked separately.
///
/// only contacts in the `making`/`touching` phase count as "down"; `starting`/`hovering`
/// (approaching finger, palm edge) and `breaking`/`lingering`/`leaving` (lifting finger) don't.
/// a contact that's missing from a frame counts as lifted too.
///
/// A touch session runs from the first press through the final lift. An assigned TipTap or hold
/// consumes the session so it cannot also produce a tap.
public struct GestureRecognizer: Sendable {
    public var tuning: RecognizerTuning
    /// The app supplies exactly its mapped gestures. Standalone recognition defaults to immediate single taps.
    public var enabledGestures: Set<Gesture> {
        didSet {
            if enabledGestures != oldValue {
                hasTipTaps = Self.includesTipTaps(enabledGestures)
                reset()
            }
        }
    }
    private var hasTipTaps: Bool
    private var devices: [UInt64: DeviceState] = [:]

    public init(tuning: RecognizerTuning = RecognizerTuning(),
                enabledGestures: Set<Gesture> = Set(Gesture.allCases).subtracting(Gesture.doubleTaps)) {
        self.tuning = tuning
        self.enabledGestures = enabledGestures
        hasTipTaps = Self.includesTipTaps(enabledGestures)
    }

    private static func includesTipTaps(_ gestures: Set<Gesture>) -> Bool {
        gestures.contains { if case .tipTap = $0.kind { true } else { false } }
    }

    public mutating func reset(preservingContactsOn retained: Set<UInt64> = []) {
        guard !retained.isEmpty else { devices.removeAll(); return }
        // A native drag can transfer focus away from Settings. Keep only the surviving
        // fingers' resting times and positions. No decision can cross that focus change.
        devices = devices.filter { retained.contains($0.key) }.mapValues { previous in
            var state = DeviceState()
            state.contacts = previous.contacts
            state.previousFrameID = previous.previousFrameID
            state.previousFrameTime = previous.previousFrameTime
            state.previousRawPress = previous.previousRawPress
            state.previousPalm = previous.previousPalm
            state.awaitingRawLift = previous.awaitingRawLift
            state.blockClickUntilLift = previous.blockClickUntilLift
            // The very next frame can be the final lift. Keep the open session so this
            // lift clears its suppression before a new, unrelated tap starts.
            state.sessionStart = previous.sessionStart
            state.sessionConsumed = !state.contacts.isEmpty
            return state
        }
    }

    /// A lifted tap waiting for a second tap cannot move with the user to another app.
    public mutating func discardPendingTaps() {
        for id in devices.keys {
            devices[id]?.pendingTap = nil
            devices[id]?.deferredSingles.removeAll()
        }
    }

    /// The filter confirmed that the previous solitary contact was a palm. Its time and
    /// movement do not belong to the new fingertips. An earlier genuine tap can still pair.
    public mutating func discardSolitaryPalm(_ contactID: Int, on deviceID: UInt64) {
        guard let state = devices[deviceID], state.contacts.count == 1, state.contacts[contactID] != nil else { return }
        devices[deviceID] = DeviceState(pendingTap: state.pendingTap, deferredSingles: state.deferredSingles)
    }

    /// The edge rested alone before the first fingertip arrived. A later fingertip supplied the
    /// missing corroboration. Rebase only that known prefix and retain the real finger's entire path.
    public mutating func confirmPreexistingPalm(_ palm: Int, firstFinger: Int, on deviceID: UInt64) {
        guard var state = devices[deviceID], state.contacts.count == 2, state.contacts[palm] != nil,
              let first = state.contacts[firstFinger], state.sessionMaxFingers == 2,
              !state.sessionConsumed, !state.rejectedThreeFingerTipTap else {
            discardOverlappingPalm(palm, on: deviceID)
            return
        }
        state.contacts.removeValue(forKey: palm)
        state.tipTap = nil
        state.tracker = nil
        state.sessionStart = first.landTime
        state.sessionMaxFingers = 1
        state.sessionMaxMovement = first.maxDisplacement
        devices[deviceID] = state
    }

    /// A newly confirmed edge contact was tracked alongside genuine fingers. Changing its role
    /// cannot finish a tap. Preserve the other contacts' resting times for fresh TipTaps.
    public mutating func discardOverlappingPalm(_ contactID: Int, on deviceID: UInt64) {
        guard var state = devices[deviceID], state.contacts.removeValue(forKey: contactID) != nil else { return }
        if state.contacts.isEmpty {
            devices[deviceID] = DeviceState(pendingTap: state.pendingTap, deferredSingles: state.deferredSingles)
            return
        }
        if var candidate = state.tipTap, candidate.palm?.id == contactID {
            // Its fingertip roles were already established around this exact excluded edge contact.
            candidate.palm = nil
            state.tipTap = candidate
        } else {
            state.tipTap = nil
        }
        state.tracker = nil
        state.sessionConsumed = true
        devices[deviceID] = state
    }

    public mutating func process(_ frame: TouchFrame, physicalButtonHeld: Bool = false) -> [RecognitionEvent] {
        guard !enabledGestures.isEmpty else { return [] }
        return devices[frame.deviceID, default: DeviceState()].process(
            frame, tuning: tuning, enabled: enabledGestures, hasTipTaps: hasTipTaps, physicalButtonHeld: physicalButtonHeld
        )
    }

    /// Project the latest processed frame for Live. This extra exclusion applies only to the current TipTap.
    public func tipTapFrame(for frame: TouchFrame) -> TouchFrame {
        guard frame.builtIn, frame.ignoredPalmID == nil, let palm = devices[frame.deviceID]?.tipTap?.palm,
              frame.pressedTouches.contains(where: { $0.id == palm.id })
        else { return frame }
        return frame.ignoringPalm(palm.id)
    }

    /// when a pending single tap expires (device clock) if the second tap never came. the trackpad
    /// stops sending frames once fingers lift, so `flush` has to be called at that time.
    /// no timer while a session is in progress: that session's frames settle the pending tap.
    public func pendingDeadlines() -> [UInt64: Double] {
        devices.compactMapValues { state in
            let pair = state.sessionStart == nil ? state.pendingTap.map { $0.end + tuning.doubleTapWindow } : nil
            guard let single = state.deferredSingles.first?.deadline else { return pair }
            return pair.map { min($0, single) } ?? single
        }
    }

    /// A physical press cancels the current candidate. Only a mapped physical click produces a click event.
    /// A pending single tap can precede it. Once the physical button is released, a fresh fingertip
    /// may start another TipTap while the anchors remain down.
    public mutating func click(deviceID: UInt64) -> [RecognitionEvent] {
        devices[deviceID]?.click(enabled: enabledGestures) ?? []
    }

    /// A native drag can first be observed after its button went down. Cancel any candidate
    /// that overlaps the drag, without recognizing a second click.
    public mutating func physicalDrag(deviceID: UInt64) {
        devices[deviceID]?.cancelForButton()
    }

    /// reports a pending single tap whose time is up. `time` is on the device clock.
    public mutating func flush(deviceID: UInt64, time: Double) -> [RecognitionEvent] {
        devices[deviceID]?.flush(time: time, tuning: tuning) ?? []
    }
}

private struct Contact: Sendable {
    let landTime: Double
    let landX: Double
    let landY: Double
    var x: Double
    var y: Double
    /// A co-located hardware ID change cannot turn this contact into a new tapping finger.
    var wasTipTapPalm = false
    var maxDisplacement = 0.0
    /// A moving finger can become a TipTap anchor again once it settles around a new position.
    var restingSince: Double
    private var restX: Double
    private var restY: Double

    init(time: Double, x: Double, y: Double) {
        landTime = time
        landX = x
        landY = y
        self.x = x
        self.y = y
        restingSince = time
        restX = x
        restY = y
    }

    mutating func move(x: Double, y: Double, time: Double, anchorTolerance: Double) -> Double {
        guard x != self.x || y != self.y else { return maxDisplacement }
        maxDisplacement = max(maxDisplacement, hypot(x - landX, y - landY))
        // Also catch a jump across the resting position with both endpoints inside its radius.
        if hypot(x - restX, y - restY) > anchorTolerance || hypot(x - self.x, y - self.y) > anchorTolerance {
            restingSince = time
            restX = x
            restY = y
        }
        self.x = x
        self.y = y
        return maxDisplacement
    }
}

private struct ContactPosition: Sendable { let x, y: Double }

/// tiptap candidate: tapping finger(s) landed while the resting one(s) are down, waiting for them to lift.
private struct TipTapCandidate: Sendable {
    var anchorIDs: Set<Int>
    var tapperIDs: Set<Int>
    var liftedTappers: Set<Int> = []
    var startTime: Double
    /// positions of the resting fingers when the tap started.
    var anchorStart: [Int: ContactPosition]
    /// where the tapping fingers landed (x).
    var tapperX: [Int: Double]
    /// A distant corner excluded only from this two-anchor TipTap, from the start of its overlap.
    var palm: TouchPoint?

    /// right if every tapping finger is right of the resting ones, left if all are left; nil in between.
    var side: Bool? {
        let anchors = anchorStart.values.map(\.x)
        let tappers = tapperX.values
        if tappers.allSatisfy({ $0 > anchors.max()! }) { return true }
        if tappers.allSatisfy({ $0 < anchors.min()! }) { return false }
        return nil
    }

    /// A between-anchors or split touch can only be rejected. Attribute its diagnostic to
    /// an assigned direction, preferring the nearer one when both are available.
    func mappedGesture(in enabled: Set<Gesture>, tappers: Int? = nil) -> Gesture? {
        let direction = side
        let right = direction ?? (tapperX.values.reduce(0, +) / Double(tapperX.count)
            >= anchorStart.values.map(\.x).reduce(0, +) / Double(anchorStart.count))
        let count = tappers ?? tapperIDs.count
        if let gesture = Self.gesture(anchors: anchorIDs.count, tappers: count, right: right), enabled.contains(gesture) {
            return gesture
        }
        guard direction == nil, let other = Self.gesture(anchors: anchorIDs.count, tappers: count, right: !right),
              enabled.contains(other) else { return nil }
        return other
    }

    static func gesture(anchors: Int, tappers: Int, right: Bool) -> Gesture? {
        switch (anchors, tappers) {
        case (2, 1): Gesture.matching(.tipTap(.twoAnchors, right: right))
        case (1, 2): Gesture.matching(.tipTap(.twoTappers, right: right))
        case (1, 1): Gesture.matching(.tipTap(.oneAnchor, right: right))
        default: nil
        }
    }
}

/// Hold measured from the positions at the moment the last finger lands.
private struct FingerTracker: Sendable {
    let startTime: Double
    let startPositions: [Int: ContactPosition]
    var maxMovement = 0.0
}

/// a single tap held back for a possible double tap.
private struct PendingTap: Sendable {
    var gesture: Gesture
    /// when the first tap ended.
    var end: Double
    var fingers: Int
    /// A double-only mapping silently expires if the second tap never arrives.
    var singleEvent: RecognitionEvent?
}

/// The first tap was complete before a damaged second stroke. Its original delivery time survives.
private struct DeferredSingle: Sendable {
    let deadline: Double
    let event: RecognitionEvent
}

private struct DeviceState: Sendable {
    var contacts: [Int: Contact] = [:]
    var tipTap: TipTapCandidate?
    var tracker: FingerTracker?
    var pendingTap: PendingTap?
    var deferredSingles: [DeferredSingle] = []
    var previousFrameID = 0
    var previousFrameTime = 0.0
    var previousRawPress = false
    var previousPalm = false
    var awaitingRawLift = false
    var blockClickUntilLift = false

    var sessionStart: Double?
    var sessionMaxFingers = 0
    var sessionMaxMovement = 0.0
    /// a non-tap gesture was decided in this session (TipTap or hold).
    var sessionConsumed = false
    /// A rejected three-contact TipTap must not turn into a three-finger tap on lift.
    var rejectedThreeFingerTipTap = false

    mutating func process(_ frame: TouchFrame, tuning: RecognizerTuning, enabled: Set<Gesture>,
                          hasTipTaps: Bool, physicalButtonHeld: Bool) -> [RecognitionEvent] {
        let now = frame.timestamp
        let active = frame.pressedTouches
        let activeIDs = frame.pressedIDs
        defer {
            previousFrameID = frame.frameID
            previousFrameTime = now
            previousRawPress = frame.hasRawPress
            previousPalm = frame.ignoredPalmID != nil || tipTap?.palm != nil
        }
        let clockChanged = frame.breaksClock(after: previousFrameTime)
        let gap = previousRawPress && frame.skipsFrames(after: previousFrameID)
        if gap || clockChanged || (frame.hasUncertainPalm && !awaitingRawLift) {
            interrupt(frame, tuning: tuning, clockChanged: clockChanged)
        }
        if !frame.hasRawPress {
            if awaitingRawLift { sessionConsumed = false }
            awaitingRawLift = false
            blockClickUntilLift = false
        }
        guard now.isFinite, !awaitingRawLift else { return flushDeferred(at: now) }
        let trackArrivals = hasTipTaps && !physicalButtonHeld
        let landed = trackArrivals ? active.filter { contacts[$0.id] == nil } : []
        let sameContacts = trackArrivals && landed.isEmpty && contacts.count == activeIDs.count
        let lifted: Set<Int> = sameContacts ? [] : Set(contacts.keys.lazy.filter { !activeIDs.contains($0) })

        // A new press after the pairing window releases its pending single first.
        var events = sessionStart == nil && !activeIDs.isEmpty ? flush(time: now, tuning: tuning) : flushDeferred(at: now)
        let gestureEventsStart = events.count

        for t in active {
            let displacement = contacts[t.id, default: Contact(time: now, x: t.x, y: t.y)].move(
                x: t.x, y: t.y, time: now, anchorTolerance: tuning.tipTapAnchorMaxMovement)
            sessionMaxMovement = max(sessionMaxMovement, displacement)
        }

        if physicalButtonHeld {
            cancelForButton()
        } else if hasTipTaps, let event = processTipTap(frame, activeIDs: activeIDs, landed: landed, lifted: lifted,
                                                      tuning: tuning, enabled: enabled) {
            events.append(event)
        }
        if let event = advanceHold(activeIDs: activeIDs, now: now, tuning: tuning, enabled: enabled) {
            events.append(event)
        }

        if !activeIDs.isEmpty {
            if sessionStart == nil { sessionStart = now }
            sessionMaxFingers = max(sessionMaxFingers, activeIDs.count)
        }

        // if this session can't turn into the same tap anymore, release the pending single tap now:
        // don't make it wait for the session to end, and let it come before this frame's gesture.
        if let pending = pendingTap, let start = sessionStart, !activeIDs.isEmpty,
           !canEndAsTap(fingers: pending.fingers) || sessionMaxFingers > pending.fingers || now - start > tuning.tapMaxDuration
            || sessionMaxMovement > tuning.tapMaxMovement {
            pendingTap = nil
            if let event = pending.singleEvent { events.insert(event, at: gestureEventsStart) }
        }

        for id in lifted { contacts[id] = nil }

        if activeIDs.isEmpty, let start = sessionStart {
            let tap = sessionConsumed ? nil : tapResult(duration: now - start, tuning: tuning, enabled: enabled)
            events += resolveTap(tap, sessionStart: start, now: now, tuning: tuning, enabled: enabled)
            sessionStart = nil
            sessionMaxFingers = 0
            sessionMaxMovement = 0
            sessionConsumed = false
            rejectedThreeFingerTipTap = false
        }
        return events
    }

    private mutating func interrupt(_ frame: TouchFrame, tuning: RecognizerTuning, clockChanged: Bool) {
        if clockChanged {
            // A new device clock cannot date an action from the previous epoch.
            deferredSingles.removeAll()
        } else if let pending = pendingTap, let event = pending.singleEvent {
            let single = DeferredSingle(deadline: pending.end + tuning.doubleTapWindow, event: event)
            // Changing the pair window can give a later single an earlier deadline.
            let index = deferredSingles.firstIndex { $0.deadline > single.deadline } ?? deferredSingles.endIndex
            deferredSingles.insert(single, at: index)
        }
        let suspectPalm = awaitingRawLift || frame.hasUncertainPalm || previousPalm || contacts.values.contains(where: \.wasTipTapPalm)
        let restarted = previousRawPress && (clockChanged || frame.restartsSequence(after: previousFrameID))
        let waitForLift = frame.hasRawPress && (suspectPalm || restarted || !frame.timestamp.isFinite)
        let suppress = frame.hasRawPress && (previousRawPress || waitForLift)
        // Ordinary surviving contacts can become fresh anchors after settling; an uncertain
        // palm or an epoch change requires a real all-up before any identities can be reused.
        self = DeviceState(deferredSingles: deferredSingles, awaitingRawLift: waitForLift,
                           blockClickUntilLift: suppress, sessionConsumed: suppress)
    }

    mutating func cancelForButton() {
        tipTap = nil
        if !contacts.isEmpty { sessionConsumed = true }
    }

    mutating func click(enabled: Set<Gesture>) -> [RecognitionEvent] {
        // Even an unassigned native button press owns this touch sequence until release.
        cancelForButton()
        var events: [RecognitionEvent] = []
        if let pending = pendingTap {
            pendingTap = nil
            if let event = pending.singleEvent { events.append(event) }
        }
        if !blockClickUntilLift, !awaitingRawLift, let gesture = Gesture.matching(.click(contacts.count)), enabled.contains(gesture) {
            events.append(.recognized(gesture))
        }
        return events
    }

    mutating func flush(time: Double, tuning: RecognizerTuning) -> [RecognitionEvent] {
        var events = flushDeferred(at: time)
        // a session that started inside the window may still be a double tap; wait for it to end.
        guard let pending = pendingTap, time - pending.end > tuning.doubleTapWindow, sessionStart == nil
        else { return events }
        pendingTap = nil
        if let single = pending.singleEvent { events.append(single) }
        return events
    }

    private mutating func flushDeferred(at time: Double) -> [RecognitionEvent] {
        guard let first = deferredSingles.first, time >= first.deadline else { return [] }
        let count = deferredSingles.prefix { time >= $0.deadline }.count
        let events = deferredSingles.prefix(count).map(\.event)
        deferredSingles.removeFirst(count)
        return events
    }

    // MARK: - tiptap

    private mutating func processTipTap(
        _ frame: TouchFrame, activeIDs: Set<Int>, landed: [TouchPoint], lifted: Set<Int>, tuning: RecognizerTuning, enabled: Set<Gesture>
    ) -> RecognitionEvent? {
        let now = frame.timestamp
        var arrivals = newTipTapArrivals(landed, replacing: lifted, in: frame)
        var next: TipTapCandidate?

        if frame.builtIn, frame.ignoredPalmID == nil, activeIDs.count == 4, !landed.isEmpty,
           let corner = CornerPalmFilter.isolatedEdgeContact(in: frame.pressedTouches) {
            let fingers = activeIDs.subtracting([corner.id])
            let newFingers = landed.filter { $0.id != corner.id }
            if newFingers.isEmpty, let c = tipTap, c.anchorIDs.count == 2, c.tapperIDs.count == 1,
               c.side != nil, c.anchorIDs.union(c.tapperIDs) == fingers, c.palm == nil {
                // An already-formed two-anchor tap gained a fourth, isolated contact.
                tipTap?.palm = corner
                arrivals = []
            } else if newFingers.count == 1,
                      var candidate = makeTipTap(landed: newFingers, activeIDs: fingers, now: now, tuning: tuning, enabled: enabled),
                      candidate.side != nil {
                candidate.palm = corner
                next = candidate
                // The corner may already have been provisionally assigned a finger role.
                // Prefer the newly unambiguous tap; settle any actual lifted tapper normally.
                if let c = tipTap, c.palm == nil, c.tapperIDs.isDisjoint(with: lifted),
                   c.anchorIDs.contains(corner.id) || c.tapperIDs.contains(corner.id) {
                    tipTap = nil
                }
            }
            if tipTap?.palm?.id == corner.id || next != nil { contacts[corner.id]?.wasTipTapPalm = true }
        }

        let event = advanceTipTap(frame, activeIDs: activeIDs, landed: arrivals, lifted: lifted, tuning: tuning, enabled: enabled)
        if tipTap == nil, !arrivals.isEmpty || next != nil {
            tipTap = next ?? makeTipTap(landed: arrivals, activeIDs: activeIDs, now: now, tuning: tuning, enabled: enabled)
        }
        return event
    }

    /// An adjacent, co-located ID replacement of a known palm cannot initiate an opposite tap.
    private mutating func newTipTapArrivals(
        _ landed: [TouchPoint], replacing lifted: Set<Int>, in frame: TouchFrame
    ) -> [TouchPoint] {
        guard !landed.isEmpty, !lifted.isEmpty,
              CornerPalmFilter.isAdjacent(frame, toID: previousFrameID, time: previousFrameTime) else { return landed }
        var arrivals = landed
        for id in lifted {
            guard let old = contacts[id], old.wasTipTapPalm else { continue }
            let replacements = arrivals.filter { CornerPalmFilter.isSameEdgePosition($0, x: old.x, y: old.y) }
            guard replacements.count == 1, let replacement = replacements.first else { continue }
            contacts[replacement.id]?.wasTipTapPalm = true
            arrivals.removeAll { $0.id == replacement.id }
        }
        return arrivals
    }

    /// settles or continues the pending tiptap candidate based on what happened this frame.
    private mutating func advanceTipTap(
        _ frame: TouchFrame, activeIDs: Set<Int>, landed: [TouchPoint], lifted rawLifted: Set<Int>, tuning: RecognizerTuning, enabled: Set<Gesture>
    ) -> RecognitionEvent? {
        guard var c = tipTap else { return nil }
        let now = frame.timestamp
        var lifted = rawLifted
        if let palm = c.palm, !CornerPalmFilter.remainsIsolated(palm, in: frame.pressedTouches) {
            // A stable corner and the sole tapper may lift together, leaving both original anchors.
            guard landed.isEmpty, activeIDs == c.anchorIDs, lifted == c.tapperIDs.union([palm.id]) else {
                return reject(c, enabled: enabled, .cornerContactChanged)
            }
            lifted.remove(palm.id)
        }

        // If all original tappers have lifted, settle their tap before starting the
        // newly landed one. Pairing requires both tappers to be present in one frame.
        if !landed.isEmpty, c.tapperIDs.contains(where: { !c.liftedTappers.contains($0) && !lifted.contains($0) }) {
            // with a single resting finger, a second tapping finger may land right after the first.
            let canPair = c.anchorIDs.count == 1 && c.tapperIDs.count == 1 && landed.count == 1
                && c.liftedTappers.isEmpty && now - c.startTime <= tuning.tipTapPairWindow
            guard canPair else {
                // A third finger joined the two existing contacts too late to pair.
                // A lift and replacement in the same frame does not establish this overlap.
                if landed.count == 1 && lifted.isEmpty, c.mappedGesture(in: enabled) != nil { rejectedThreeFingerTipTap = true }
                return reject(c, enabled: enabled, .extraFingerLanded)
            }
            var pair = c
            pair.tapperIDs.insert(landed[0].id)
            pair.tapperX[landed[0].id] = landed[0].x
            guard pair.mappedGesture(in: enabled) != nil else {
                // A distinct third finger invalidates an already assigned one-finger TipTap.
                if c.mappedGesture(in: enabled) != nil { rejectedThreeFingerTipTap = true }
                return reject(c, enabled: enabled, .extraFingerLanded)
            }
            c = pair
        }
        if !lifted.isDisjoint(with: c.anchorIDs) {
            // One of two anchors can leave with the sole tapper on the same hardware frame.
            // The other original anchor must remain, without a replacement landing.
            guard c.anchorIDs.count == 2, c.tapperIDs.count == 1, landed.isEmpty,
                  lifted.count == 2, c.tapperIDs.isSubset(of: lifted) else {
                return reject(c, enabled: enabled, .anchorLifted)
            }
        }
        var anchorMovement = 0.0
        var hasSteadyAnchor = false
        for (id, p) in c.anchorStart {
            let distance = contacts[id].map { hypot($0.x - p.x, $0.y - p.y) } ?? 0
            anchorMovement = max(anchorMovement, distance)
            if distance <= tuning.tipTapAnchorMaxMovement { hasSteadyAnchor = true }
        }
        if anchorMovement > tuning.tipTapAnchorMaxMovement {
            // One supporting contact can briefly shift as the tapper lifts. All earlier
            // frames passed the normal limit, and the other original anchor must still be steady.
            let isolatedLiftOff = c.anchorIDs.count == 2 && c.tapperIDs.count == 1 && landed.isEmpty
                && lifted == c.tapperIDs && hasSteadyAnchor
            let limit = isolatedLiftOff ? tuning.tipTapAnchorLiftOffLimit : tuning.tipTapAnchorMaxMovement
            if anchorMovement > limit { return reject(c, enabled: enabled, .anchorMoved(anchorMovement, limit: limit)) }
        }
        let tapperMovement = c.tapperIDs.reduce(0.0) { max($0, contacts[$1]?.maxDisplacement ?? 0) }
        if tapperMovement > tuning.tipTapMaxMovement {
            return reject(c, enabled: enabled, .tapperMoved(tapperMovement, limit: tuning.tipTapMaxMovement))
        }

        c.liftedTappers.formUnion(lifted.intersection(c.tapperIDs))
        guard c.liftedTappers == c.tapperIDs else {
            tipTap = c  // tapping finger(s) still down
            return nil
        }
        let duration = now - c.startTime
        if duration > tuning.tipTapMaxDuration {
            return reject(c, enabled: enabled, .tooLong(duration, limit: tuning.tipTapMaxDuration))
        }
        guard c.side != nil else {
            return reject(c, enabled: enabled, .tappersOnBothSides)
        }
        tipTap = nil
        guard let gesture = c.mappedGesture(in: enabled) else { return nil }
        sessionConsumed = true
        return .recognized(gesture)
    }

    private mutating func reject(_ c: TipTapCandidate, enabled: Set<Gesture>, _ reason: RejectionReason) -> RecognitionEvent? {
        tipTap = nil
        guard let gesture = c.mappedGesture(in: enabled) else { return nil }
        if c.anchorIDs.count + c.tapperIDs.count == 3 { rejectedThreeFingerTipTap = true }
        return .rejected(gesture, reason: reason)
    }

    /// starts a tiptap candidate when new finger(s) land while one or two fingers have been down long
    /// enough. if the resting ones weren't down long enough, quietly skip: that happens on every
    /// multi-finger scroll.
    private mutating func makeTipTap(
        landed: [TouchPoint], activeIDs: Set<Int>, now: Double, tuning: RecognizerTuning, enabled: Set<Gesture>
    ) -> TipTapCandidate? {
        let tapperIDs = Set(landed.map(\.id))
        let anchorIDs = activeIDs.subtracting(tapperIDs)
        guard !landed.isEmpty, (1...2).contains(anchorIDs.count), anchorIDs.count + landed.count <= 3,
              anchorIDs.allSatisfy({ now - contacts[$0]!.landTime >= tuning.tipTapAnchorMinHold })
        else { return nil }
        let candidate = TipTapCandidate(
            anchorIDs: anchorIDs, tapperIDs: tapperIDs, startTime: now,
            anchorStart: anchorIDs.reduce(into: [:]) { $0[$1] = .init(x: contacts[$1]!.x, y: contacts[$1]!.y) },
            tapperX: landed.reduce(into: [:]) { $0[$1.id] = $1.x }
        )
        // One arriving tapper can still turn into a mapped two-tapper chord within the pair window.
        let canFormPair = anchorIDs.count == 1 && landed.count == 1
            && candidate.mappedGesture(in: enabled, tappers: 2) != nil
        guard candidate.mappedGesture(in: enabled) != nil || canFormPair else { return nil }
        guard anchorIDs.allSatisfy({ now - contacts[$0]!.restingSince >= tuning.tipTapAnchorMinHold }) else {
            if activeIDs.count == 3 { rejectedThreeFingerTipTap = true }
            return nil
        }
        return candidate
    }

    // MARK: - Hold

    private mutating func advanceHold(activeIDs: Set<Int>, now: Double, tuning: RecognizerTuning,
                                      enabled: Set<Gesture>) -> RecognitionEvent? {
        guard !sessionConsumed, let hold = Gesture.matching(.hold(activeIDs.count)), enabled.contains(hold) else {
            tracker = nil
            return nil
        }
        guard let tracker, tracker.startPositions.count == activeIDs.count,
              tracker.startPositions.keys.allSatisfy(activeIDs.contains) else {
            let starts = activeIDs.reduce(into: [Int: ContactPosition]()) { positions, id in
                let contact = contacts[id]!
                positions[id] = ContactPosition(x: contact.x, y: contact.y)
            }
            self.tracker = FingerTracker(startTime: now, startPositions: starts)
            return nil
        }
        let maxMovement = tracker.startPositions.reduce(tracker.maxMovement) { peak, entry in
            let contact = contacts[entry.key]!
            return max(peak, hypot(contact.x - entry.value.x, contact.y - entry.value.y))
        }
        self.tracker?.maxMovement = maxMovement
        if now - tracker.startTime >= tuning.holdDuration, maxMovement <= tuning.holdMaxMovement {
            sessionConsumed = true
            tipTap = nil  // might have started as two resting + one tapping
            return .recognized(hold)
        }
        return nil
    }

    // MARK: - tap and double tap

    private func canEndAsTap(fingers: Int) -> Bool {
        !sessionConsumed && !(fingers == 3 && rejectedThreeFingerTipTap)
    }

    /// at the end of a session: was it a short, still tap with 3, 4 or 5 fingers?
    private func tapResult(duration: Double, tuning: RecognizerTuning, enabled: Set<Gesture>) -> RecognitionEvent? {
        guard let gesture = Gesture.matching(.tap(sessionMaxFingers)) else { return nil }
        let diagnostic = enabled.contains(gesture) ? gesture : gesture.doubleTap
        guard let diagnostic, enabled.contains(diagnostic) else { return nil }
        if duration > tuning.tapMaxDuration {
            return .rejected(diagnostic, reason: .tooLong(duration, limit: tuning.tapMaxDuration))
        }
        if sessionMaxMovement > tuning.tapMaxMovement {
            return .rejected(diagnostic, reason: .moved(sessionMaxMovement, limit: tuning.tapMaxMovement))
        }
        // Keep duration/movement diagnostics even when a rejected TipTap rules out delivery.
        return canEndAsTap(fingers: sessionMaxFingers) ? .recognized(gesture) : nil
    }

    /// end of session: pairs the tap with a pending single tap (double tap), or holds it back if needed.
    private mutating func resolveTap(
        _ tap: RecognitionEvent?, sessionStart: Double, now: Double, tuning: RecognizerTuning, enabled: Set<Gesture>
    ) -> [RecognitionEvent] {
        var events: [RecognitionEvent] = []
        if let pending = pendingTap {
            pendingTap = nil
            if case .recognized(let gesture)? = tap, gesture == pending.gesture,
               sessionStart - pending.end <= tuning.doubleTapWindow, let double = gesture.doubleTap {
                return [.recognized(double)]
            }
            if let event = pending.singleEvent { events.append(event) }
        }
        if case .recognized(let gesture)? = tap, let double = gesture.doubleTap, enabled.contains(double) {
            pendingTap = PendingTap(gesture: gesture, end: now, fingers: sessionMaxFingers,
                                    singleEvent: enabled.contains(gesture) ? tap : nil)
            return events
        }
        if let tap { events.append(tap) }
        return events
    }
}
