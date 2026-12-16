import AppKit
import Carbon.HIToolbox
import Combine
import GestureCore

/// Registers only the two application shortcuts, independently of the trackpad.
@MainActor
final class ApplicationHotKeys: ObservableObject {
    struct Binding: Identifiable {
        let id: UInt32
        let appName: String
        let bundleID: String
        let shortcut: KeyShortcut
        @MainActor var keys: String { KeyGlyphs.display(shortcut) }
        var keyCode: UInt32 { UInt32(shortcut.keyCode) }
        var modifiers: UInt32 {
            let flags = shortcut.modifiers
            var result: UInt32 = 0
            if flags.contains(.control) { result |= UInt32(controlKey) }
            if flags.contains(.option) { result |= UInt32(optionKey) }
            if flags.contains(.shift) { result |= UInt32(shiftKey) }
            if flags.contains(.command) { result |= UInt32(cmdKey) }
            if flags.contains(.function) { result |= UInt32(kEventKeyModifierFnMask) }
            return result
        }

        // The Carbon handle itself determines whether this shortcut is live.
        fileprivate(set) var reference: EventHotKeyRef?
        private(set) var registrationError: String?
        var isRegistered: Bool { reference != nil }

        mutating func record(_ status: OSStatus, reference: EventHotKeyRef?) {
            self.reference = status == noErr ? reference : nil
            if isRegistered { registrationError = nil }
            else if status == eventHotKeyExistsErr { registrationError = "Shortcut already in use" }
            else { registrationError = "Could not register shortcut (\(status))." }
        }
    }

    @Published private(set) var bindings = [
        Binding(id: 1, appName: "ChatGPT", bundleID: "com.openai.codex",
                shortcut: .init(modifiers: [.option, .shift], keyCode: UInt16(kVK_Space))),
        Binding(id: 2, appName: "Terminal", bundleID: "com.apple.Terminal",
                shortcut: .init(modifiers: [.control, .shift], keyCode: UInt16(kVK_Space))),
    ]
    @Published private(set) var launchError: String?

    private static let signature: OSType = 0x42475354 // 'BGST'
    private var handler: EventHandlerRef?
    var hasRegistrationError: Bool { bindings.contains { $0.registrationError != nil } }
    private var held: Set<UInt32> = []
    private var latestLaunch: UInt64 = 0

    func unregister() {
        for index in bindings.indices {
            guard let hotKey = bindings[index].reference else { continue }
            UnregisterEventHotKey(hotKey)
            bindings[index].reference = nil
        }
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
                    bindings[index].record(status, reference: nil)
                }
                return
            }
        }

        for index in bindings.indices {
            let binding = bindings[index]
            guard !binding.isRegistered else { continue }
            let id = EventHotKeyID(signature: Self.signature, id: binding.id)
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(binding.keyCode, binding.modifiers, id,
                                             GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &reference)
            bindings[index].record(status, reference: reference)
        }
    }

    private func handle(_ key: EventHotKeyID, kind: UInt32) -> OSStatus {
        guard key.signature == Self.signature,
              let binding = bindings.first(where: { $0.id == key.id && $0.isRegistered })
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
            return "Application not found: \(binding.appName)"
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await workspace.openApplication(at: url, configuration: configuration)
            return nil
        } catch {
            return "Could not open \(binding.appName): \(error.localizedDescription)"
        }
    }
}
