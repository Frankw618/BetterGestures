import CoreGraphics
import Foundation
import IOKit
import IOKit.hid

/// Quartz mouse events carry their sending I/O Registry service in private field 87.
/// NSEvent.deviceID is a tablet identifier and is not valid for ordinary trackpad clicks.
struct TrackpadClickSource {
    private(set) var retry = RetryDelay()
    /// A temporary gap can only inhibit recognition. It cannot identify
    /// a device for a click, a drag, or an early release.
    struct Gap: Equatable, Sendable {
        var devices: Set<UInt64> = []
        var excludedSenders: Set<UInt64> = []
    }
    private(set) var gap = Gap()

    static func sender(of event: CGEvent) -> UInt64 {
        guard let field = CGEventField(rawValue: 87) else { return 0 }
        return UInt64(bitPattern: event.getIntegerValueField(field))
    }

    /// Build the lookup on device scans, outside the event tap. Only paths rooted at
    /// an enumerated multitouch endpoint and its own HID driver/interface/device qualify.
    mutating func deviceMap(listeningTo ids: Set<UInt64>, at now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                            readPaths: () -> [UInt64: [[UInt64]]]? = registryPaths) -> [UInt64: UInt64] {
        gap = Gap()
        guard !ids.isEmpty else { retry.reset(); return [:] }
        let paths = readPaths() ?? [:]
        // An identified touch device can start before its HID service publishes a registry path.
        // Present but conflicting endpoints stay excluded until a new device scan.
        gap.devices = ids.filter { id in
            guard let candidates = paths[id] else { return true }
            return candidates.isEmpty || (candidates.count == 1 && candidates[0].isEmpty)
        }
        if gap.devices.isEmpty { retry.reset() }
        else {
            // A known but inactive or ambiguous endpoint cannot supply
            // evidence about any other pad's temporarily missing sender.
            gap.excludedSenders = Set(paths.values.joined().joined())
            retry.failed(at: now)
        }
        return Self.uniqueSenders(in: paths, listeningTo: ids)
    }

    /// Enumerate only while a trackpad path is missing, outside the event tap.
    /// A trackpad itself can advertise mouse usage alongside touch pad usage.
    static func mouseSenders() -> Set<UInt64> {
        var devices: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &devices)
                == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(devices) }
        var result: Set<UInt64> = []
        func include(_ service: io_object_t) {
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS { result.insert(id) }
        }
        while case let device = IOIteratorNext(devices), device != 0 {
            defer { IOObjectRelease(device) }
            guard let usages = IORegistryEntryCreateCFProperty(device, "DeviceUsagePairs" as CFString,
                kCFAllocatorDefault, 0)?.takeRetainedValue() as? [[String: Int]],
                usages.contains(where: { $0["DeviceUsagePage"] == kHIDPage_GenericDesktop && $0["DeviceUsage"] == kHIDUsage_GD_Mouse }),
                !usages.contains(where: { $0["DeviceUsagePage"] == kHIDPage_Digitizer && $0["DeviceUsage"] == kHIDUsage_Dig_TouchPad })
            else { continue }
            include(device)
            var children: io_iterator_t = 0
            guard IORegistryEntryCreateIterator(device, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively),
                                                 &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            while case let child = IOIteratorNext(children), child != 0 {
                include(child)
                IOObjectRelease(child)
            }
        }
        return result
    }

    static func registryPaths() -> [UInt64: [[UInt64]]]? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleMultitouchDevice"), &iterator)
                == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var paths: [UInt64: [[UInt64]]] = [:]
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            // Unidentified and inactive endpoints can share an ancestor with a listening pad.
            // Include them when deciding whether that sender really has a unique owner.
            let id = number(service, "Multitouch ID") ?? 0
            paths[id, default: []].append(senderPath(service, id: id))
        }
        return paths
    }

    static func uniqueSenders(in paths: [UInt64: [[UInt64]]], listeningTo ids: Set<UInt64>) -> [UInt64: UInt64] {
        var owners: [UInt64: Set<UInt64>] = [:]
        for (id, pathsForDevice) in paths {
            for path in pathsForDevice {
                for sender in path where sender != 0 { owners[sender, default: []].insert(id) }
            }
        }
        return owners.compactMapValues { candidates in
            guard candidates.count == 1, let id = candidates.first, id != 0, ids.contains(id),
                  paths[id]?.count == 1 else { return nil }
            return id
        }
    }

    private static func number(_ service: io_object_t, _ key: String) -> UInt64? {
        let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (value as? NSNumber)?.uint64Value
    }

    private static func senderPath(_ service: io_object_t, id: UInt64) -> [UInt64] {
        var senders: [UInt64] = []
        var current = service
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }
        while true {
            let isDevice = IOObjectConformsTo(current, "IOHIDDevice") != 0
            guard current == service || number(current, "mt-device-id") == id
                    || IOObjectConformsTo(current, "IOHIDInterface") != 0 || isDevice else { break }
            var sender: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(current, &sender) == KERN_SUCCESS { senders.append(sender) }
            if isDevice { break }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
            IOObjectRelease(current)
            current = parent
        }
        return senders
    }
}
