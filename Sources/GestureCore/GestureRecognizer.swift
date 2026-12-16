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
    /// The tapping finger did not land outside the resting fingers.
    case tapBetweenAnchors
    /// Four contacts could represent either three anchors or two anchors and an unconfirmed palm.
    case ambiguousPalm
    /// a finger moved too far during a tap.
    case moved(Double, limit: Double)
}

/// thresholds. distances are normalized (trackpad width/height = 1), times are seconds.
public struct RecognizerTuning: Sendable, Equatable, Codable {
    /// 3/4/5-finger tap: max time from the first finger landing to the last one lifting.
    public var tapMaxDuration = 0.35
    /// 3/4/5-finger tap: max distance any finger moves from where it landed.
    public var tapMaxMovement = 0.03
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
    public init() {}

    public enum Field: String, CodingKey, CaseIterable, Sendable {
        case tapMaxDuration, tapMaxMovement, holdDuration, holdMaxMovement
        case tipTapAnchorMinHold, tipTapAnchorMaxMovement, tipTapMaxDuration, tipTapMaxMovement

        public enum Unit { case duration, distance }
        public var unit: Unit {
            switch self {
            case .tapMaxDuration, .holdDuration, .tipTapAnchorMinHold, .tipTapMaxDuration: .duration
            case .tapMaxMovement, .holdMaxMovement, .tipTapAnchorMaxMovement, .tipTapMaxMovement: .distance
            }
        }

        /// Convenient editing ranges. A hand-edited file may legitimately use a value outside them.
        public var sliderRange: ClosedRange<Double> {
            switch self {
            case .tapMaxDuration: 0.1...1
            case .holdDuration: 0.2...1.5
            case .tipTapAnchorMinHold: 0...0.5
            case .tipTapMaxDuration: 0.1...0.8
            case .tapMaxMovement, .holdMaxMovement, .tipTapAnchorMaxMovement, .tipTapMaxMovement: 0.005...0.1
            }
        }

        public var keyPath: WritableKeyPath<RecognizerTuning, Double> {
            switch self {
            case .tapMaxDuration: \.tapMaxDuration
            case .tapMaxMovement: \.tapMaxMovement
            case .holdDuration: \.holdDuration
            case .holdMaxMovement: \.holdMaxMovement
            case .tipTapAnchorMinHold: \.tipTapAnchorMinHold
            case .tipTapAnchorMaxMovement: \.tipTapAnchorMaxMovement
            case .tipTapMaxDuration: \.tipTapMaxDuration
            case .tipTapMaxMovement: \.tipTapMaxMovement
            }
        }

        public func accepts(_ value: Double) -> Bool {
            guard value.isFinite, value >= 0 else { return false }
            if unit == .duration {
                // Preserve the existing upper bound for durations read from configuration.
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
                tracking = Tracking(enabledGestures)
                reset()
            }
        }
    }
    /// Derived only when bindings change. No per-frame scans of the binding set.
    private struct Tracking: Sendable {
        let stationaryTipTaps: Set<Gesture>
        let recognizesHolds: Bool
        let arrivals: Bool

        init(_ gestures: Set<Gesture>) {
            stationaryTipTaps = gestures.intersection(Gesture.threeAnchorTipTaps)
            recognizesHolds = !Gesture.holds.isDisjoint(with: gestures)
            // A four-finger tap must also distinguish an unassigned three-anchor TipTap.
            arrivals = gestures.contains(.fourFingerTap) ||
                gestures.contains { if case .tipTap = $0.kind { true } else { false } }
        }
    }
    private var tracking: Tracking
    private var devices: [UInt64: DeviceState] = [:]

    public init(tuning: RecognizerTuning = RecognizerTuning(),
                enabledGestures: Set<Gesture> = Set(Gesture.allCases)) {
        self.tuning = tuning
        self.enabledGestures = enabledGestures
        tracking = Tracking(enabledGestures)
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

    /// The filter confirmed that the previous solitary contact was a palm. Its time and
    /// movement do not belong to the new fingertips.
    public mutating func discardSolitaryPalm(_ contactID: Int, on deviceID: UInt64) {
        guard let state = devices[deviceID], state.contacts.count == 1, state.contacts[contactID] != nil else { return }
        devices[deviceID] = DeviceState()
    }

    /// The edge rested alone before the first fingertip arrived. A later fingertip supplied the
    /// missing corroboration. Rebase only that known prefix and retain the real finger's entire path.
    public mutating func confirmPreexistingPalm(_ palm: Int, firstFinger: Int, on deviceID: UInt64) {
        guard var state = devices[deviceID], state.contacts.count == 2, state.contacts[palm] != nil,
              let first = state.contacts[firstFinger], state.sessionMaxFingers == 2,
              !state.sessionConsumed, state.suppressedTapCounts.isEmpty else {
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
            devices[deviceID] = DeviceState()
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

    /// The caller may allow only mapped three-anchor TipTaps during a stationary, owned left press.
    /// A press with unknown ownership or a moving drag keeps the ordinary button suppression.
    public mutating func process(_ frame: TouchFrame, physicalButtonHeld: Bool = false,
                                 permitsStationaryThreeAnchorTap: Bool = false) -> [RecognitionEvent] {
        guard !enabledGestures.isEmpty else { return [] }
        let heldTipTap = physicalButtonHeld && permitsStationaryThreeAnchorTap && !tracking.stationaryTipTaps.isEmpty
        return devices[frame.deviceID, default: DeviceState()].process(
            frame, tuning: tuning, enabled: heldTipTap ? tracking.stationaryTipTaps : enabledGestures,
            tracksTipTapContacts: tracking.arrivals, tracksHolds: tracking.recognizesHolds,
            physicalButtonHeld: physicalButtonHeld, heldTipTap: heldTipTap
        )
    }

    /// Project the latest processed frame for Live. This extra exclusion applies only to the current TipTap.
    public func tipTapFrame(for frame: TouchFrame) -> TouchFrame {
        guard frame.builtIn, frame.ignoredPalmID == nil, let palm = devices[frame.deviceID]?.tipTap?.palm,
              frame.pressedTouches.contains(where: { $0.id == palm.id })
        else { return frame }
        return frame.ignoringPalm(palm.id)
    }

    /// A physical press cancels the current candidate. Only a mapped physical click produces a click event.
    /// Once the physical button is released, a fresh fingertip
    /// may start another TipTap while the anchors remain down.
    public mutating func click(deviceID: UInt64) -> [RecognitionEvent] {
        devices[deviceID]?.click(enabled: enabledGestures) ?? []
    }

    /// A native drag can first be observed after its button went down. Cancel any candidate
    /// that overlaps the drag, without recognizing a second click.
    public mutating func physicalDrag(deviceID: UInt64) {
        devices[deviceID]?.cancelForButton()
    }

    /// A native swipe can become unambiguous before it exceeds tap tolerance.
    /// Its lift must not also deliver an assigned tap or hold.
    public mutating func consumeSwipe(deviceID: UInt64) {
        devices[deviceID]?.cancelForButton()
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

/// Resting positions and the identity of the one finger whose lift can complete the tap.
private struct TipTapCandidate: Sendable {
    let anchorStart: [Int: ContactPosition]
    let tapper: TouchPoint
    let startTime: Double
    /// An isolated edge contact excluded only for this two-anchor attempt.
    var palm: TouchPoint?

    var fingerCount: Int { anchorStart.count + 1 }
    var side: Bool? {
        if anchorStart.values.allSatisfy({ tapper.x > $0.x }) { return true }
        if anchorStart.values.allSatisfy({ tapper.x < $0.x }) { return false }
        return nil
    }

    /// A tap inside the anchors can only produce a diagnostic. Attribute it to an assigned side.
    func mappedGesture(in enabled: Set<Gesture>) -> Gesture? {
        let layout: Gesture.TipTapLayout
        switch anchorStart.count {
        case 1: layout = .oneAnchor
        case 2: layout = .twoAnchors
        case 3: layout = .threeAnchors
        default: return nil
        }
        let side = side
        let right = side ?? (tapper.x >= anchorStart.values.map(\.x).reduce(0, +) / Double(anchorStart.count))
        if let gesture = Gesture.matching(.tipTap(layout, right: right)), enabled.contains(gesture) { return gesture }
        guard side == nil, let other = Gesture.matching(.tipTap(layout, right: !right)), enabled.contains(other) else { return nil }
        return other
    }
}

/// Hold measured from the positions at the moment the last finger lands.
private struct FingerTracker: Sendable {
    let startTime: Double
    let startPositions: [Int: ContactPosition]
    var maxMovement = 0.0
}

private struct DeviceState: Sendable {
    var contacts: [Int: Contact] = [:]
    // TouchFrame shares these IDs across steady frames. Palm corrections
    // can remove a contact between frames, so the count must also agree.
    var lastContactIDs: Set<Int> = []
    var tipTap: TipTapCandidate?
    var wasTrackingHeldTipTaps = false
    /// A completed, unambiguous two-anchor tap established the edge's role. Keep it
    /// only while those same anchors and that same stationary, isolated edge remain.
    var restingPalm: (edge: TouchPoint, anchors: Set<Int>)?
    var tracker: FingerTracker?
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
    /// Counts already attributed to a different gesture must not become ordinary taps on lift.
    var suppressedTapCounts: Set<Int> = []

    mutating func process(_ frame: TouchFrame, tuning: RecognizerTuning, enabled: Set<Gesture>,
                          tracksTipTapContacts: Bool, tracksHolds: Bool, physicalButtonHeld: Bool, heldTipTap: Bool) -> [RecognitionEvent] {
        let now = frame.timestamp
        let active = frame.pressedTouches
        let activeIDs = frame.pressedIDs
        defer {
            previousFrameID = frame.frameID
            previousFrameTime = now
            previousRawPress = frame.hasRawPress
            previousPalm = frame.ignoredPalmID != nil || tipTap?.palm != nil
        }
        let interrupted = frame.breaksSampleContinuity(after: previousFrameTime)
        let gap = previousRawPress && frame.skipsFrames(after: previousFrameID)
        if gap || interrupted || (frame.hasUncertainPalm && !awaitingRawLift) {
            interrupt(frame, interruptedSample: interrupted)
        }
        if !frame.hasRawPress {
            if awaitingRawLift { sessionConsumed = false }
            awaitingRawLift = false
            blockClickUntilLift = false
        }
        guard now.isFinite, !awaitingRawLift else { return [] }
        if wasTrackingHeldTipTaps != heldTipTap {
            // The same tapper cannot start under one button policy and fire under another.
            // Keep contact identities so an already-down fourth finger is never a new arrival.
            cancelForButton()
            wasTrackingHeldTipTaps = heldTipTap
        }
        // Process the first lift and all clock, button and continuity changes.
        if !frame.hasRawPress && !previousRawPress && contacts.isEmpty && sessionStart == nil { return [] }
        let trackArrivals = tracksTipTapContacts && (!physicalButtonHeld || heldTipTap)
        let sameContacts = contacts.count == activeIDs.count && lastContactIDs == activeIDs
        let landed = !sameContacts && trackArrivals ? active.filter { contacts[$0.id] == nil } : []
        let lifted: Set<Int> = sameContacts ? [] : Set(contacts.keys.lazy.filter { !activeIDs.contains($0) })
        if !sameContacts { lastContactIDs = activeIDs }

        var events: [RecognitionEvent] = []
        for t in active {
            let displacement = contacts[t.id, default: Contact(time: now, x: t.x, y: t.y)].move(
                x: t.x, y: t.y, time: now, anchorTolerance: tuning.tipTapAnchorMaxMovement)
            sessionMaxMovement = max(sessionMaxMovement, displacement)
        }

        if physicalButtonHeld, !contacts.isEmpty { sessionConsumed = true }
        if physicalButtonHeld && !heldTipTap {
            cancelForButton()
        } else if tracksTipTapContacts, let event = processTipTap(frame, activeIDs: activeIDs, landed: landed, lifted: lifted,
                                                                 tuning: tuning, enabled: enabled) {
            events.append(event)
        }
        if tracksHolds, !physicalButtonHeld, let event = advanceHold(activeIDs: activeIDs, now: now, tuning: tuning, enabled: enabled) {
            events.append(event)
        }

        if !activeIDs.isEmpty {
            if sessionStart == nil { sessionStart = now }
            sessionMaxFingers = max(sessionMaxFingers, activeIDs.count)
        }

        for id in lifted { contacts[id] = nil }

        if activeIDs.isEmpty, let start = sessionStart {
            if !sessionConsumed, let tap = tapResult(duration: now - start, tuning: tuning, enabled: enabled) {
                events.append(tap)
            }
            sessionStart = nil
            sessionMaxFingers = 0
            sessionMaxMovement = 0
            sessionConsumed = false
            suppressedTapCounts.removeAll()
        }
        return events
    }

    private mutating func interrupt(_ frame: TouchFrame, interruptedSample: Bool) {
        let suspectPalm = awaitingRawLift || frame.hasUncertainPalm || previousPalm || contacts.values.contains(where: \.wasTipTapPalm)
        let restarted = previousRawPress && (interruptedSample || frame.restartsSequence(after: previousFrameID))
        let waitForLift = frame.hasRawPress && (suspectPalm || restarted || !frame.hasFiniteSample)
        let suppress = frame.hasRawPress && (previousRawPress || waitForLift)
        // Ordinary surviving contacts can become fresh anchors after settling; an uncertain
        // palm or an epoch change requires a real all-up before any identities can be reused.
        self = DeviceState(awaitingRawLift: waitForLift,
                           blockClickUntilLift: suppress, sessionConsumed: suppress)
    }

    mutating func cancelForButton() {
        tracker = nil
        restingPalm = nil
        tipTap = nil
        if !contacts.isEmpty { sessionConsumed = true }
    }

    mutating func click(enabled: Set<Gesture>) -> [RecognitionEvent] {
        // Even an unassigned native button press owns this touch sequence until release.
        cancelForButton()
        guard !blockClickUntilLift, !awaitingRawLift, let gesture = Gesture.matching(.click(contacts.count)),
              enabled.contains(gesture) else { return [] }
        return [.recognized(gesture)]
    }

    // MARK: - tiptap

    private mutating func processTipTap(
        _ frame: TouchFrame, activeIDs: Set<Int>, landed: [TouchPoint], lifted: Set<Int>, tuning: RecognizerTuning, enabled: Set<Gesture>
    ) -> RecognitionEvent? {
        guard tipTap != nil || restingPalm != nil || !landed.isEmpty else { return nil }
        let now = frame.timestamp
        var arrivals = newTipTapArrivals(landed, replacing: lifted, in: frame)
        if let proof = restingPalm, frame.ignoredPalmID != nil || !proof.anchors.isSubset(of: activeIDs)
            || !CornerPalmFilter.remainsIsolated(proof.edge, in: frame.pressedTouches) {
            restingPalm = nil
        }
        // A tap can finish in the very frame its successor lands. Validate its actual
        // lift before using its palm identification to classify the new arrival.
        var completed: RecognitionEvent?
        if let current = tipTap, lifted.contains(current.tapper.id) {
            completed = advanceTipTap(frame, activeIDs: activeIDs, landed: arrivals, lifted: lifted, tuning: tuning, enabled: enabled)
        }
        var next = makeTipTap(landed: arrivals, activeIDs: activeIDs, now: now, tuning: tuning, enabled: enabled)
        var ambiguity: RecognitionEvent?

        if frame.builtIn, frame.ignoredPalmID == nil, activeIDs.count == 4, !arrivals.isEmpty,
           let edge = CornerPalmFilter.isolatedEdgeContact(in: frame.pressedTouches) {
            let fingers = activeIDs.subtracting([edge.id])
            let tapping = arrivals.filter { $0.id != edge.id }
            let existing = tipTap
            let edgeJoinedTap = existing.map { current in
                tapping.isEmpty && current.fingerCount == 3 && current.side != nil && current.palm == nil
                    && fingers.contains(current.tapper.id) && current.anchorStart.keys.allSatisfy(fingers.contains)
            } ?? false
            let projected = makeTipTap(landed: tapping, activeIDs: fingers, now: now, tuning: tuning, enabled: enabled)
            if edgeJoinedTap || projected?.side != nil {
                // At this instant the same contact sequence can also describe three resting fingers.
                // Unconfirmed edge geometry alone cannot select a different shortcut.
                let samePalm = restingPalm.map { proof in
                    edge.id == proof.edge.id && projected.map { proof.anchors == Set($0.anchorStart.keys) } == true
                } ?? false
                if let raw = next, !samePalm {
                    suppressedTapCounts.insert(4)
                    if let mapped = raw.mappedGesture(in: enabled) ?? projected?.mappedGesture(in: enabled)
                        ?? existing?.mappedGesture(in: enabled) {
                        ambiguity = .rejected(mapped, reason: .ambiguousPalm)
                    }
                    if let existing, !lifted.contains(existing.tapper.id) { tipTap = nil }
                    next = nil
                    arrivals = []
                } else if edgeJoinedTap {
                    suppressedTapCounts.insert(4)
                    tipTap?.palm = edge
                    contacts[edge.id]?.wasTipTapPalm = true
                    next = nil
                    arrivals = []
                } else {
                    next = projected
                    next?.palm = edge
                    if let existing, !lifted.contains(existing.tapper.id),
                       existing.anchorStart[edge.id] != nil || existing.tapper.id == edge.id {
                        tipTap = nil
                    }
                }
            }
        }

        // A finger initially mistaken for the tapper can become another anchor once it rests.
        // Establish the new roles on the new arrival; no earlier candidate has fired.
        if let old = tipTap, old.palm == nil, let next, next.anchorStart[old.tapper.id] != nil,
           old.anchorStart.keys.allSatisfy({ next.anchorStart[$0] != nil }) {
            tipTap = nil
        }
        let event = advanceTipTap(frame, activeIDs: activeIDs, landed: arrivals, lifted: lifted, tuning: tuning, enabled: enabled)
        // An unassigned three-anchor TipTap or a palm-projected tap cannot become a four-finger tap.
        if let next, next.fingerCount == 4 || next.palm != nil { suppressedTapCounts.insert(4) }
        if tipTap == nil, let next {
            // The arrival of a late edge can be ambiguous even when the original two-anchor
            // direction is unassigned. Keep its physical roles until the tapper lifts.
            let trackForPalm = frame.builtIn && next.fingerCount == 3 && next.side != nil
            if trackForPalm || next.mappedGesture(in: enabled) != nil {
                tipTap = next
                if let palm = next.palm { contacts[palm.id]?.wasTipTapPalm = true }
            }
        }
        return completed ?? event ?? ambiguity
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
        guard let c = tipTap else { return nil }
        let now = frame.timestamp
        var lifted = rawLifted
        if let palm = c.palm, !CornerPalmFilter.remainsIsolated(palm, in: frame.pressedTouches) {
            // A stable corner and the tapper may lift together, leaving both original anchors.
            guard landed.isEmpty, activeIDs.count == c.anchorStart.count, c.anchorStart.keys.allSatisfy(activeIDs.contains),
                  lifted == [c.tapper.id, palm.id] else { return reject(c, enabled: enabled, .cornerContactChanged) }
            lifted.remove(palm.id)
        }

        if !landed.isEmpty, !lifted.contains(c.tapper.id) {
            if lifted.isEmpty, c.mappedGesture(in: enabled) != nil { suppressedTapCounts.insert(activeIDs.count) }
            return reject(c, enabled: enabled, .extraFingerLanded)
        }
        if c.anchorStart.keys.contains(where: lifted.contains) {
            // The measured shared-lift tolerance applies to two anchors, with one still down.
            guard c.anchorStart.count == 2, landed.isEmpty, lifted.count == 2, lifted.contains(c.tapper.id) else {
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
            let isolatedLiftOff = c.anchorStart.count == 2 && landed.isEmpty
                && lifted == [c.tapper.id] && hasSteadyAnchor
            let limit = isolatedLiftOff ? tuning.tipTapAnchorLiftOffLimit : tuning.tipTapAnchorMaxMovement
            if anchorMovement > limit { return reject(c, enabled: enabled, .anchorMoved(anchorMovement, limit: limit)) }
        }
        let tapperMovement = contacts[c.tapper.id]?.maxDisplacement ?? 0
        if tapperMovement > tuning.tipTapMaxMovement {
            return reject(c, enabled: enabled, .tapperMoved(tapperMovement, limit: tuning.tipTapMaxMovement))
        }

        guard lifted.contains(c.tapper.id) else { return nil }
        let duration = now - c.startTime
        if duration > tuning.tipTapMaxDuration {
            return reject(c, enabled: enabled, .tooLong(duration, limit: tuning.tipTapMaxDuration))
        }
        guard c.side != nil else {
            return reject(c, enabled: enabled, .tapBetweenAnchors)
        }
        tipTap = nil
        if let palm = c.palm, activeIDs.contains(palm.id), c.anchorStart.keys.allSatisfy(activeIDs.contains) {
            restingPalm = (palm, Set(c.anchorStart.keys))
        }
        guard let gesture = c.mappedGesture(in: enabled) else { return nil }
        sessionConsumed = true
        return .recognized(gesture)
    }

    private mutating func reject(_ c: TipTapCandidate, enabled: Set<Gesture>, _ reason: RejectionReason) -> RecognitionEvent? {
        tipTap = nil
        guard let gesture = c.mappedGesture(in: enabled) else { return nil }
        if c.fingerCount >= 3 { suppressedTapCounts.insert(c.fingerCount) }
        if c.palm != nil { suppressedTapCounts.insert(c.fingerCount + 1) }
        return .rejected(gesture, reason: reason)
    }

    /// Build the physical interpretation before looking up the action. An unassigned shape
    /// must not become a different shortcut just because that other shortcut is assigned.
    private mutating func makeTipTap(
        landed: [TouchPoint], activeIDs: Set<Int>, now: Double, tuning: RecognizerTuning, enabled: Set<Gesture>
    ) -> TipTapCandidate? {
        guard landed.count == 1, let tapper = landed.first, (2...4).contains(activeIDs.count) else { return nil }
        let anchors = activeIDs.subtracting([tapper.id])
        guard anchors.allSatisfy({ now - contacts[$0]!.landTime >= tuning.tipTapAnchorMinHold }) else { return nil }
        let candidate = TipTapCandidate(
            anchorStart: anchors.reduce(into: [:]) { $0[$1] = .init(x: contacts[$1]!.x, y: contacts[$1]!.y) },
            tapper: tapper, startTime: now
        )
        guard anchors.allSatisfy({ now - contacts[$0]!.restingSince >= tuning.tipTapAnchorMinHold }) else {
            if candidate.mappedGesture(in: enabled) != nil { suppressedTapCounts.insert(candidate.fingerCount) }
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

    private func tapResult(duration: Double, tuning: RecognizerTuning, enabled: Set<Gesture>) -> RecognitionEvent? {
        guard let gesture = Gesture.matching(.tap(sessionMaxFingers)), enabled.contains(gesture) else { return nil }
        if duration > tuning.tapMaxDuration {
            return .rejected(gesture, reason: .tooLong(duration, limit: tuning.tapMaxDuration))
        }
        if sessionMaxMovement > tuning.tapMaxMovement {
            return .rejected(gesture, reason: .moved(sessionMaxMovement, limit: tuning.tapMaxMovement))
        }
        return suppressedTapCounts.contains(sessionMaxFingers) ? nil : .recognized(gesture)
    }
}
