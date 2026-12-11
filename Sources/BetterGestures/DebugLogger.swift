import Foundation
import GestureCore
import os

/// Formats and writes raw frames on a bounded debug queue. A blocked console cannot hold up input.
final class DebugLogger: @unchecked Sendable {
    static let subsystem = Bundle.main.bundleIdentifier ?? "dev.ozberk.BetterGestures"
    private static let log = Logger(subsystem: subsystem, category: "touch")

    /// short form of the device id, to match lines with the device list printed at startup.
    static func label(_ deviceID: UInt64) -> String {
        String(format: "%04x", deviceID & 0xffff)
    }

    fileprivate struct DeviceState {
        var previousTimestamp: Double?
        var previousFrameID: Int?
        var contactStart: Double?
        var contactFrames = 0
        var maxFingers = 0
    }

    /// Used only on the log queue. Queued frames retain their original session across a rescan.
    final class FrameSession: @unchecked Sendable {
        fileprivate var devices: [UInt64: DeviceState] = [:]
    }

    /// Actual input-pipeline state for this frame. The device and host use different clocks.
    struct RecognitionContext: Sendable {
        let uptime: TimeInterval
        let held: Bool
        let waitingForLift: Bool
        let effectiveCount: Int
        let generation: UInt64
        let permitsHeldTipTap: Bool
    }

    private let queue = DispatchQueue(label: "dev.ozberk.BetterGestures.touchLog", qos: .utility)
    private let capacity = DispatchSemaphore(value: 64)
    private let writeLine: @Sendable (String) -> Void

    init(writeLine: @escaping @Sendable (String) -> Void = DebugLogger.emit) {
        self.writeLine = writeLine
    }

    func enqueue(_ frame: TouchFrame, in session: FrameSession, context: RecognitionContext? = nil) {
        enqueue { [self] in log(frame, in: session, context: context) }
    }

    func enqueue(_ line: String) {
        enqueue { [writeLine] in writeLine(line) }
    }

    private func enqueue(_ write: @escaping @Sendable () -> Void) {
        guard capacity.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            defer { capacity.signal() }
            write()
        }
    }

    private func log(_ frame: TouchFrame, in session: FrameSession, context: RecognitionContext?) {
        var s = session.devices[frame.deviceID, default: DeviceState()]
        defer { session.devices[frame.deviceID] = s }

        let dt = s.previousTimestamp.map { (frame.timestamp - $0) * 1000 }
        let skipped = s.previousFrameID.map { frame.frameID - $0 - 1 } ?? 0
        s.previousTimestamp = frame.timestamp
        s.previousFrameID = frame.frameID
        let prefix = String(format: "[%10.4f] %@ #%d", frame.timestamp, Self.label(frame.deviceID), frame.frameID)

        if frame.touches.isEmpty {
            // the device sends a few empty frames after fingers lift; only print the first.
            guard let start = s.contactStart else { return }
            writeLine(String(format: "%@  -- lifted: duration=%.0fms frames=%d maxFingers=%d",
                             prefix, (frame.timestamp - start) * 1000, s.contactFrames, s.maxFingers))
            s.contactStart = nil
            s.contactFrames = 0
            s.maxFingers = 0
            return
        }

        if s.contactStart == nil { s.contactStart = frame.timestamp }
        s.contactFrames += 1
        s.maxFingers = max(s.maxFingers, frame.touches.count)

        var line = prefix + String(format: " dt=%5.1fms n=%d", dt ?? 0, frame.touches.count)
        if let context {
            line += String(format: " host=%.6f held=%d wait=%d effective=%d gen=%llu heldTipTap=%d",
                           context.uptime, context.held ? 1 : 0, context.waitingForLift ? 1 : 0,
                           context.effectiveCount, context.generation, context.permitsHeldTipTap ? 1 : 0)
        }
        if skipped > 0 { line += " SKIPPED=\(skipped)" }
        for t in frame.touches.sorted(by: { $0.id < $1.id }) {
            line += String(format: " | id=%d %@ pos(%.3f,%.3f) v(%+.2f,%+.2f) p=%.1f",
                           t.id, t.phase.rawValue, t.x, t.y, t.vx, t.vy, t.pressure)
        }
        writeLine(line)
    }

    static func emit(_ line: String) {
        print(line)
        Self.log.info("\(line, privacy: .public)")
    }
}
