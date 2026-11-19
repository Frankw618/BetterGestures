import AppKit
import Carbon.HIToolbox
import Combine

/// Registers only the two application shortcuts, independently of the trackpad.
@MainActor
final class ApplicationHotKeys: ObservableObject {
    struct Binding: Identifiable {
        let id: UInt32
        let appName: String
        let bundleID: String
        let keys: String
        let keyCode: UInt32
        let modifiers: UInt32
        fileprivate(set) var isRegistered = false
        fileprivate(set) var registrationError: String?
    }

    @Published private(set) var bindings = [
        Binding(id: 1, appName: "ChatGPT", bundleID: "com.openai.codex",
                keys: "⌥⇧Space", keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | shiftKey)),
        Binding(id: 2, appName: "Terminal", bundleID: "com.apple.Terminal",
                keys: "⌃⇧Space", keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | shiftKey)),
    ]
    @Published private(set) var launchError: String?

    private static let signature: OSType = 0x42475354 // 'BGST'
    private var handler: EventHandlerRef?
    private var registered: [UInt32: EventHotKeyRef] = [:]
    private var held: Set<UInt32> = []
    private var latestLaunch: UInt64 = 0

    func unregister() {
        for hotKey in registered.values { UnregisterEventHotKey(hotKey) }
        registered.removeAll()
        held.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    func registerMissing() {
        if handler == nil {
            var events = [UInt32(kEventHotKeyPressed), UInt32(kEventHotKeyReleased)].map {
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: $0)
            }
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var key = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                               EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &key)
                guard status == noErr else { return status }
                let owner = Unmanaged<ApplicationHotKeys>.fromOpaque(context).takeUnretainedValue()
                let kind = GetEventKind(event)
                return MainActor.assumeIsolated { owner.handle(key, kind: kind) }
            }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard status == noErr else {
                for index in bindings.indices {
                    bindings[index].registrationError = String(localized: "Kısayol kaydedilemedi (\(status)).")
                }
                return
            }
        }

        for index in bindings.indices {
            let binding = bindings[index]
            guard registered[binding.id] == nil else { continue }
            let id = EventHotKeyID(signature: Self.signature, id: binding.id)
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(binding.keyCode, binding.modifiers, id,
                                             GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &reference)
            if status == noErr, let reference {
                registered[binding.id] = reference
                bindings[index].isRegistered = true
                bindings[index].registrationError = nil
            } else {
                bindings[index].registrationError = status == eventHotKeyExistsErr
                    ? String(localized: "Kısayol başka bir uygulama tarafından kullanılıyor")
                    : String(localized: "Kısayol kaydedilemedi (\(status)).")
            }
        }
    }

    private func handle(_ key: EventHotKeyID, kind: UInt32) -> OSStatus {
        guard key.signature == Self.signature, registered[key.id] != nil,
              let binding = bindings.first(where: { $0.id == key.id })
        else { return OSStatus(eventNotHandledErr) }
        if shouldOpen(id: key.id, eventKind: kind) { open(binding) }
        return noErr
    }

    /// Each registered key opens its application once per physical press.
    func shouldOpen(id: UInt32, eventKind: UInt32) -> Bool {
        if eventKind == UInt32(kEventHotKeyReleased) {
            held.remove(id)
            return false
        }
        return eventKind == UInt32(kEventHotKeyPressed) && held.insert(id).inserted
    }

    @discardableResult
    func open(_ binding: Binding, using launch: @escaping @MainActor (Binding) async -> String? = launchApplication)
        -> Task<Void, Never> {
        latestLaunch &+= 1
        let request = latestLaunch
        launchError = nil
        return Task {
            let error = await launch(binding)
            if latestLaunch == request { launchError = error }
        }
    }

    private static func launchApplication(_ binding: Binding) async -> String? {
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: binding.bundleID) else {
            return String(localized: "Uygulama bulunamadı: \(binding.appName)")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await workspace.openApplication(at: url, configuration: configuration)
            return nil
        } catch {
            return String(localized: "\(binding.appName) açılamadı: \(error.localizedDescription)")
        }
    }
}
