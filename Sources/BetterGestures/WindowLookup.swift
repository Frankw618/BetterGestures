import ApplicationServices
import Darwin
import Foundation
import os

/// Keep absent focus, unsupported APIs and failed reads distinct so each proof has a narrow entry.
enum WindowReadFailure: Error, Equatable {
    case unsupported, noValue, timedOut, invalidValue
    case axError(Int32)

    init(_ error: AXError) {
        switch error {
        case .attributeUnsupported, .notImplemented: self = .unsupported
        case .noValue: self = .noValue
        default: self = .axError(error.rawValue)
        }
    }
}

enum WindowRead<Value> {
    case value(Value)
    case unavailable(WindowReadFailure)
}

extension WindowRead: Sendable where Value: Sendable {}

extension WindowRead where Value == CGWindowID {
    /// Transport, permission and stale-object errors cannot establish that a window has no number.
    var permitsGeometry: Bool {
        switch self {
        case .unavailable(.unsupported), .unavailable(.noValue): true
        default: false
        }
    }
}

extension WindowRead where Value == CFTypeRef {
    static func attribute(error: AXError, value: CFTypeRef?) -> Self {
        guard error == .success else { return .unavailable(.init(error)) }
        guard let value else { return .unavailable(.invalidValue) }
        return .value(value)
    }

    var boolean: WindowRead<Bool> {
        switch self {
        case .value(let value):
            guard CFGetTypeID(value) == CFBooleanGetTypeID() else { return .unavailable(.invalidValue) }
            let boolean = value as! CFBoolean
            return .value(CFBooleanGetValue(boolean))
        case .unavailable(let reason): return .unavailable(reason)
        }
    }

    var string: WindowRead<String> {
        switch self {
        case .value(let value):
            guard CFGetTypeID(value) == CFStringGetTypeID() else { return .unavailable(.invalidValue) }
            return .value(value as! String)
        case .unavailable(let reason): return .unavailable(reason)
        }
    }

    var element: WindowRead<AXUIElement> {
        switch self {
        case .value(let value):
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return .unavailable(.invalidValue) }
            return .value(value as! AXUIElement)
        case .unavailable(let reason): return .unavailable(reason)
        }
    }

    var elements: WindowRead<[AXUIElement]> {
        switch self {
        case .value(let value):
            guard CFGetTypeID(value) == CFArrayGetTypeID(), let children = value as? [AnyObject],
                  children.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }) else {
                return .unavailable(.invalidValue)
            }
            return .value(children.map { $0 as! AXUIElement })
        case .unavailable(let reason): return .unavailable(reason)
        }
    }
}

/// A timeout on AXSystemWide changes the entire process. Keep it stable across
/// overlapping toolbar captures, focus notifications and shortcut dispatch.
final class WindowSystemQuery: Sendable {
    private static let limitMS = 150
    static let messageLimit = Float(limitMS) / 1_000
    static let shared = WindowSystemQuery {
        AccessibilityRevocations.shared.observe(AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), $0)) == .success
    }

    private let initialized = OSAllocatedUnfairLock(initialState: false)
    private let configure: @Sendable (Float) -> Bool
    private let reads = DispatchQueue(label: "dev.ozberk.BetterGestures.system-focus", qos: .userInteractive,
                                      attributes: .concurrent)
    private static let cancellationPoll = DispatchTimeInterval.milliseconds(15)
    private let slots: DispatchSemaphore
    private let expiringSlots: DispatchSemaphore

    init(shortReadLimit: Int = 8, configure: @escaping @Sendable (Float) -> Bool) {
        slots = DispatchSemaphore(value: shortReadLimit)
        expiringSlots = DispatchSemaphore(value: max(1, shortReadLimit - 1))
        self.configure = configure
    }

    private func acquire(_ admission: DispatchSemaphore, until deadline: DispatchTime, while current: () -> Bool) -> Bool {
        while current() {
            let now = DispatchTime.now()
            guard now < deadline else { return false }
            if admission.wait(timeout: min(deadline, now + Self.cancellationPoll)) == .success { return true }
        }
        return false
    }

    func read<Value: Sendable>(until deadline: DispatchTime, while current: @escaping @Sendable () -> Bool,
                               read: @escaping @Sendable () -> WindowRead<Value>) -> WindowRead<Value> {
        guard DispatchTime.now() < deadline, current() else { return .unavailable(.timedOut) }
        // Only the local timeout setting is serialized. No AX request, queue wait or
        // callback runs under this lock. Retry initialization if the setting failed.
        guard initialized.withLock({ ready in
            if !ready { ready = configure(Self.messageLimit) }
            return ready
        }) else { return .unavailable(.axError(AXError.cannotComplete.rawValue)) }
        let now = DispatchTime.now()
        guard now < deadline, current() else { return .unavailable(.timedOut) }
        if deadline >= now + .milliseconds(Self.limitMS) {
            let result = read()
            return DispatchTime.now() < deadline && current() ? result : .unavailable(.timedOut)
        }
        // A burst of reads with less than one poll left must leave capacity
        // for the next gesture. Both waits share the original absolute deadline.
        let expiring = deadline <= now + Self.cancellationPoll ? expiringSlots : nil
        if let expiring, !acquire(expiring, until: deadline, while: current) { return .unavailable(.timedOut) }
        guard acquire(slots, until: deadline, while: current) else {
            expiring?.signal()
            return .unavailable(.timedOut)
        }
        let done = DispatchGroup()
        let result = OSAllocatedUnfairLock<WindowRead<Value>>(initialState: .unavailable(.timedOut))
        reads.async(group: done) { [slots] in
            // Only the worker releases admission, even when its caller already left.
            defer { slots.signal(); expiring?.signal() }
            guard DispatchTime.now() < deadline, current() else { return }
            let value = read()
            result.withLock { $0 = value }
        }
        guard waitForAction(done, until: deadline, while: current) == nil else { return .unavailable(.timedOut) }
        return result.withLock { $0 }
    }
}

/// A single gesture's AX reads and focus changes share its original dispatch deadline.
final class WindowLookup {
    let deadline: DispatchTime
    let canContinue: @Sendable () -> Bool
    private var batchImplemented = true
    // Optional HIServices export. An unavailable getter never weakens the public geometry proof.
    private typealias GetWindowNumber = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindowNumber: GetWindowNumber? = {
        guard let image = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(image) }
        guard let symbol = dlsym(image, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindowNumber.self)
    }()

    func match(_ window: AXUIElement, to target: PendingWindowShortcut.Window, requiringNumber: Bool = false,
               geometryMatches: () -> Bool) -> WindowIdentityMatch? {
        guard let owner = owner(of: window), owner == target.pid else { return nil }
        let number = readWindowNumber(of: window)
        guard isCurrent else { return nil }
        return WindowGeometry.match(target, ownerPID: owner, windowNumber: number, requiringNumber: requiringNumber,
                                    geometryMatches: geometryMatches)
    }

    func readWindowNumber(of element: AXUIElement) -> WindowRead<CGWindowID> {
        guard prepare(element) else { return .unavailable(.timedOut) }
        guard let getNumber = Self.getWindowNumber else { return .unavailable(.unsupported) }
        var number = kCGNullWindowID
        let status = getNumber(element, &number)
        AccessibilityRevocations.shared.observe(status, current: isCurrent)
        guard isCurrent else { return .unavailable(.timedOut) }
        guard status == .success else { return .unavailable(.init(status)) }
        return number == kCGNullWindowID ? .unavailable(.noValue) : .value(number)
    }

    init(until deadline: DispatchTime, canContinue: @escaping @Sendable () -> Bool) {
        self.deadline = deadline
        self.canContinue = canContinue
    }

    var isCurrent: Bool { DispatchTime.now() < deadline && canContinue() }

    private var remainingSeconds: Double {
        let now = DispatchTime.now().uptimeNanoseconds
        let end = deadline.uptimeNanoseconds
        return end > now ? Double(end - now) / 1_000_000_000 : 0
    }

    // The worker hands its retained reference to the caller and never queries it again.
    private struct Responder: @unchecked Sendable { let element: AXUIElement }

    func systemFocusedElement() -> WindowRead<AXUIElement> {
        let result: WindowRead<Responder> = WindowSystemQuery.shared.read(until: deadline, while: canContinue) { [deadline, canContinue] in
            ShortcutRoutingPlatform.recordFocus()
            // Never pass the system object to prepare(), which sets per-element timeouts.
            var raw: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &raw)
            AccessibilityRevocations.shared.observe(status, current: DispatchTime.now() < deadline && canContinue())
            switch WindowRead<CFTypeRef>.attribute(error: status, value: raw).element {
            case .value(let element): return .value(Responder(element: element))
            case .unavailable(let reason): return .unavailable(reason)
            }
        }
        switch result {
        case .value(let responder): return .value(responder.element)
        case .unavailable(let reason): return .unavailable(reason)
        }
    }

    /// An AX hit naming the host alone is insufficient: a real panel can cover
    /// another window from the same process. Require a numbered control in the
    /// original hit window and a continuous parent chain to its numbered host.
    func toolbarHost(at point: CGPoint, for hit: PendingWindowShortcut.Window) -> PendingWindowShortcut.Window? {
        let app = AXUIElementCreateApplication(hit.pid)
        // This is only a fast path back to normal window routing. The sender still
        // verifies the actual recipient before posting.
        switch readElement(app, kAXFocusedWindowAttribute) {
        case .value(let key):
            guard case .value(let id) = readWindowNumber(of: key), id != hit.id else { return nil }
        case .unavailable(.noValue), .unavailable(.unsupported): break
        case .unavailable: return nil
        }
        // The AppKit hit already established the owner PID. Limit this read on that
        // specific app so asynchronous preparation cannot alter the system AX timeout.
        guard prepare(app) else { return nil }
        var found: AXUIElement?
        let hitStatus = AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &found)
        guard AccessibilityRevocations.shared.observe(hitStatus, current: isCurrent) == .success,
              let element = found, isCurrent else { return nil }
        var reportedWindow: AXUIElement?
        var reportedGroup: AXUIElement?
        switch readElement(element, kAXWindowAttribute) {
        case .value(let declared):
            guard case .value(let role) = readRole(declared) else { return nil }
            if WindowSurfaceKind(role: role) != nil {
                // Common direct route, including standalone panels and document content.
                if case .value(hit.id) = readWindowNumber(of: declared) { return nil }
                reportedWindow = declared
            } else if role == kAXGroupRole {
                // Some toolbars declare a container here. It must occur on the same parent path.
                reportedGroup = declared
            } else { return nil }
        case .unavailable(.noValue), .unavailable(.unsupported): break
        case .unavailable: return nil
        }
        let resolver = ToolbarHostResolver<AXUIElement>(owner: owner, role: readRole, number: readWindowNumber,
            parent: { self.readElement($0, kAXParentAttribute) }, topLevel: { self.readElement($0, kAXTopLevelUIElementAttribute) },
            children: { self.elements($0, kAXChildrenAttribute) }, isDocumentWindow: { window in
                guard reportedWindow.map({ CFEqual($0, window) }) != false,
                      case .value(kAXStandardWindowSubrole) = self.readString(window, kAXSubroleAttribute),
                      case .value(false) = self.readBoolean(window, kAXModalAttribute) else { return false }
                return true
            }, excludesDirectSurface: { self.excludesDirectSurface(hit, in: app) }, canContinue: { self.isCurrent })
        guard let host = resolver.host(containing: element, for: hit, via: reportedGroup) else {
            if reportedGroup != nil || reportedWindow != nil {
                ToolbarWindowBinding.log.debug("no verified toolbar pid=\(hit.pid) hit=\(hit.id) stage=hostProof")
            }
            return nil
        }
        guard host.isOnScreen(), isCurrent else { return nil }
        return host
    }

    private func excludesDirectSurface(_ hit: PendingWindowShortcut.Window, in app: AXUIElement) -> Bool {
        // A key panel can be absent from AXWindows; an independent but inactive
        // window (including a sheet) can still be present in the owner's inventory.
        switch readElement(app, kAXFocusedUIElementAttribute) {
        case .value(let focused):
            guard case .value(let surface) = surfaceResolver.surface(containing: focused),
                  owner(of: surface.element) == hit.pid,
                  case .value(let id) = readWindowNumber(of: surface.element), id != hit.id else { return false }
        case .unavailable(.noValue), .unavailable(.unsupported): break
        case .unavailable: return false
        }
        guard isCurrent, case .candidates(let candidates) = surfaces(in: app, target: hit,
                  requiringUniqueGeometry: false, requireCompleteInventory: true) else { return false }
        // Unknown window numbers leave the direct-surface test inconclusive.
        for surface in candidates {
            guard case .value(let id) = readWindowNumber(of: surface), id != hit.id else { return false }
        }
        return isCurrent
    }

    func prepare(_ element: AXUIElement) -> Bool {
        guard isCurrent else { return false }
        let timeout = min(WindowSystemQuery.messageLimit, Float(remainingSeconds))
        return timeout > 0 && AccessibilityRevocations.shared.observe(
            AXUIElementSetMessagingTimeout(element, timeout), current: isCurrent) == .success
    }

    func waitForFocusPoll() {
        Thread.sleep(forTimeInterval: min(0.015, remainingSeconds))
    }

    func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        if case .value(let value) = readAttribute(element, name) { return value }
        return nil
    }

    func readAttribute(_ element: AXUIElement, _ name: String) -> WindowRead<CFTypeRef> {
        guard isCurrent else { return .unavailable(.timedOut) }
        guard prepare(element) else { return .unavailable(.axError(AXError.cannotComplete.rawValue)) }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        AccessibilityRevocations.shared.observe(error, current: isCurrent)
        guard isCurrent else { return .unavailable(.timedOut) }
        return .attribute(error: error, value: value)
    }

    func readElement(_ element: AXUIElement, _ name: String) -> WindowRead<AXUIElement> {
        readAttribute(element, name).element
    }

    func elements(_ element: AXUIElement, _ name: String) -> WindowRead<[AXUIElement]> {
        readAttribute(element, name).elements
    }

    func readRole(_ element: AXUIElement) -> WindowRead<String> {
        readString(element, kAXRoleAttribute)
    }

    func readString(_ element: AXUIElement, _ name: String) -> WindowRead<String> {
        readAttribute(element, name).string
    }

    func readBoolean(_ element: AXUIElement, _ name: String) -> WindowRead<Bool> {
        readAttribute(element, name).boolean
    }

    var surfaceResolver: WindowSurfaceResolver<AXUIElement> {
        .init(role: readRole, elementAttribute: readElement, hasDirectChild: { window, child in
            switch self.elements(window, kAXChildrenAttribute) {
            case .value(let children):
                return .value(children.contains { CFEqual($0, child) })
            case .unavailable(let reason): return .unavailable(reason)
            }
        }, canContinue: { self.isCurrent })
    }

    func owner(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard prepare(element),
              AccessibilityRevocations.shared.observe(AXUIElementGetPid(element, &pid), current: isCurrent) == .success,
              isCurrent else { return nil }
        return pid
    }

    /// Some AX servers implement only the individual reads, or omit a value in a batch.
    func pair<Result>(_ element: AXUIElement, _ first: String, _ second: String,
                      decode: (CFTypeRef, CFTypeRef) -> Result?) -> Result? {
        if batchImplemented {
            guard prepare(element) else { return nil }
            var raw: CFArray?
            let error = AXUIElementCopyMultipleAttributeValues(element, [first, second] as CFArray, [], &raw)
            AccessibilityRevocations.shared.observe(error, current: isCurrent)
            switch error {
            case .success:
                if let values = raw as? [AnyObject], values.count == 2,
                   let result = decode(values[0], values[1]) { return result }
            case .notImplemented:
                batchImplemented = false
            case .attributeUnsupported, .noValue, .illegalArgument, .failure:
                break
            default:
                return nil
            }
        }
        guard let a = attribute(element, first), let b = attribute(element, second) else { return nil }
        return decode(a, b)
    }

    /// AXWindows may omit an attached sheet or drawer. Look only at window surfaces and
    /// their attached surfaces. Controls inside the document do not select the recipient.
    func surface(in app: AXUIElement, matching target: PendingWindowShortcut.Window,
                 requiringUniqueGeometry: Bool = false, requireCompleteInventory: Bool = false,
                 initialGeometry: [WindowGeometry]? = nil) -> WindowSurface<AXUIElement>? {
        WindowGeometry.surface(for: target, requiringUniqueGeometry: requiringUniqueGeometry,
            initialGeometry: initialGeometry, canContinue: { isCurrent }, geometry: { ownedGeometry(for: target.pid) },
            axSurfaces: { surfaces(in: app, target: target, requiringUniqueGeometry: requiringUniqueGeometry,
                                   requireCompleteInventory: requireCompleteInventory || requiringUniqueGeometry) },
            frameOf: frame, validate: { element in
                guard self.match(element, to: target, geometryMatches: { true }) != nil,
                      case .value(let role) = self.readRole(element),
                      let kind = WindowSurfaceKind(role: role) else { return nil }
                return WindowSurface(element: element, kind: kind)
            })
    }

    private func surfaces(in app: AXUIElement, target: PendingWindowShortcut.Window,
                          requiringUniqueGeometry: Bool, requireCompleteInventory: Bool) -> WindowGeometry.Surfaces<AXUIElement>? {
        ShortcutRoutingPlatform.recordWindowListRead()
        guard case .value(let windows) = elements(app, kAXWindowsAttribute) else { return nil }
        func numberedSurface(_ element: AXUIElement) -> WindowSurface<AXUIElement>? {
            guard case .value(target.id) = readWindowNumber(of: element), owner(of: element) == target.pid,
                  case .value(let role) = readRole(element), let kind = WindowSurfaceKind(role: role) else { return nil }
            return .init(element: element, kind: kind)
        }
        if !requiringUniqueGeometry {
            for window in windows {
                guard isCurrent else { return nil }
                if let match = numberedSurface(window) { return .numbered(match) }
            }
        }
        // An unreadable sibling cannot rule out an attached sheet with the
        // same frame. Only an exact numbered match can still succeed.
        var candidates = windows
        var complete = true
        for window in windows {
            guard isCurrent else { return nil }
            let children: [AXUIElement]
            switch elements(window, kAXChildrenAttribute) {
            case .value(let value): children = value
            case .unavailable:
                if requireCompleteInventory { return nil }
                complete = false
                continue
            }
            for child in children {
                guard isCurrent else { return nil }
                guard case .value(let role) = readRole(child) else {
                    if requireCompleteInventory { return nil }
                    complete = false
                    continue
                }
                guard let kind = WindowSurfaceKind(role: role),
                      kind == .sheet || kind == .drawer else { continue }
                if !requiringUniqueGeometry, let match = numberedSurface(child) { return .numbered(match) }
                if !candidates.contains(where: { CFEqual($0, child) }) { candidates.append(child) }
            }
        }
        return complete ? .candidates(candidates) : nil
    }

    private func ownedGeometry(for pid: pid_t) -> [WindowGeometry]? {
        guard isCurrent, let records = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID)
            as? [NSDictionary] else { return nil }
        // Include offscreen siblings: a hidden window may occupy the same frame.
        var owned: [WindowGeometry] = []
        for record in records where record[kCGWindowOwnerPID as String] as? pid_t == pid {
            guard let bounds = record[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  let id = record[kCGWindowNumber as String] as? CGWindowID else { return nil }
            owned.append(WindowGeometry(window: .init(id: id, pid: pid), frame: frame))
        }
        return owned
    }

    private func frame(_ window: AXUIElement) -> CGRect? {
        pair(window, kAXPositionAttribute, kAXSizeAttribute) { position, size in
            guard CFGetTypeID(position) == AXValueGetTypeID(),
                  CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero
            var extent = CGSize.zero
            guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
            return CGRect(origin: origin, size: extent)
        }
    }

    /// Inverse of the pointer hit lookup, for a surface obtained from the keyboard focus.
    /// With no AX window number, prove a unique match in both complete owner inventories.
    func identity(of surface: AXUIElement, requiringNumber: Bool = false,
                  onUnlisted: (PendingWindowShortcut.Window) -> Void = { _ in })
        -> PendingWindowShortcut.Window? {
        guard let pid = owner(of: surface), pid > 0 else { return nil }
        let read = readWindowNumber(of: surface)
        if case .value(let number) = read {
            let window = PendingWindowShortcut.Window(id: number, pid: pid)
            return isCurrent && window.isOnScreen(onUnlisted: { onUnlisted(window) }) && isCurrent ? window : nil
        }
        guard !requiringNumber, read.permitsGeometry, let bounds = frame(surface),
              let records = ownedGeometry(for: pid) else { return nil }
        let matches = records.filter { $0.frame == bounds }
        // Use this exact inventory for the preflight. The post-enumeration
        // WindowServer check always reads a new inventory.
        guard matches.count == 1, let window = matches.first?.window, isCurrent, window.isOnScreen(),
              let verified = self.surface(in: AXUIElementCreateApplication(pid), matching: window,
                                          requiringUniqueGeometry: true, initialGeometry: records),
              CFEqual(verified.element, surface), isCurrent else { return nil }
        return window
    }
}
