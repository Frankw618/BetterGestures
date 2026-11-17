import AppKit
import GestureCore
import SwiftUI

/// The settings window owns one monitor; removing a row can only cancel its own recording.
@MainActor
@Observable
final class ShortcutRecorder {
    typealias EventHandler = @Sendable (NSEvent) -> NSEvent?
    private(set) var gesture: Gesture?
    private(set) var heldModifiers: KeyShortcut.Modifiers = []
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var commit: ((KeyShortcut) -> Void)?
    @ObservationIgnored private var generation = 0
    private let keyWindow: () -> Int?
    private let installMonitor: (@escaping EventHandler) -> Any?
    private let removeMonitor: (Any) -> Void

    init(keyWindow: @escaping () -> Int? = { NSApp.keyWindow?.windowNumber },
         installMonitor: @escaping (@escaping EventHandler) -> Any? = {
             NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged], handler: $0)
         },
         removeMonitor: @escaping (Any) -> Void = NSEvent.removeMonitor) {
        self.keyWindow = keyWindow
        self.installMonitor = installMonitor
        self.removeMonitor = removeMonitor
    }

    func start(for target: Gesture, commit: @escaping (KeyShortcut) -> Void) {
        cancel()
        guard let window = keyWindow() else { return }
        generation += 1
        let recording = generation
        gesture = target
        self.commit = commit
        monitor = installMonitor { [weak self] event in
            let (type, code, flags, eventWindow) = (event.type, event.keyCode, event.modifierFlags, event.windowNumber)
            let consumed = MainActor.assumeIsolated {
                guard let self, self.generation == recording, self.gesture == target else { return false }
                guard self.keyWindow() == window, eventWindow == window else {
                    self.cancel()
                    return false
                }
                return self.handle(type: type, keyCode: code, flags: flags)
            }
            return consumed ? nil : event
        }
        if monitor == nil { cancel() }
    }

    func cancel(for target: Gesture? = nil) {
        if let target, target != gesture { return }
        if let monitor { removeMonitor(monitor) }
        monitor = nil
        gesture = nil
        heldModifiers = []
        commit = nil
    }

    private func handle(type: NSEvent.EventType, keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        var modifiers = Self.modifiers(flags)
        if type == .flagsChanged {
            heldModifiers = modifiers
            return false
        }
        if keyCode == 53, modifiers.isEmpty {
            cancel()
            return true
        }
        if KeyShortcut.hardwareSetsFunctionFlag(keyCode: keyCode) { modifiers.remove(.function) }
        let finish = commit
        cancel()
        finish?(KeyShortcut(modifiers: modifiers, keyCode: keyCode))
        return true
    }

    private static func modifiers(_ flags: NSEvent.ModifierFlags) -> KeyShortcut.Modifiers {
        var m: KeyShortcut.Modifiers = []
        if flags.contains(.command) { m.insert(.command) }
        if flags.contains(.shift) { m.insert(.shift) }
        if flags.contains(.option) { m.insert(.option) }
        if flags.contains(.control) { m.insert(.control) }
        if flags.contains(.function) { m.insert(.function) }
        return m
    }
}

/// shortcut box that starts recording when clicked. records the physical key; ⎋ cancels.
private struct ShortcutField: View {
    let gesture: Gesture
    let action: GestureAction?
    let onChange: (KeyShortcut?) -> Void

    @Environment(ShortcutRecorder.self) private var recorder
    @FocusState private var fieldFocused: Bool
    private var isRecording: Bool { recorder.gesture == gesture }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if isRecording {
                    recorder.cancel()
                } else {
                    fieldFocused = true
                    recorder.start(for: gesture) { onChange($0) }
                }
            } label: {
                Text(label)
                    .font(.system(.body, design: .rounded).weight(action == nil && !isRecording ? .regular : .medium))
                    .foregroundStyle(action == nil && !isRecording ? .secondary : .primary)
                    .lineLimit(1)
                    .frame(minWidth: 92, minHeight: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($fieldFocused)
            .accessibilityLabel(isRecording ? "Kısayol kaydediliyor" : "Kısayol: \(label)")
            .help(isRecording ? "Kısayola basın · ⎋ iptal" : "Kısayol kaydetmek için tıklayın")
            if action != nil, !isRecording {
                Button {
                    onChange(nil)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .help("Kısayolu kaldır")
                .accessibilityLabel("Kısayolu kaldır")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isRecording ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(isRecording ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: isRecording ? 1.5 : 1)
                .allowsHitTesting(false)
        )
        .onDisappear { recorder.cancel(for: gesture) }
        .onChange(of: fieldFocused) { _, focused in
            if !focused { recorder.cancel(for: gesture) }
        }
        .onChange(of: action) { recorder.cancel(for: gesture) }
        .animation(.easeOut(duration: 0.15), value: isRecording)
    }

    private var label: String {
        if isRecording {
            return recorder.heldModifiers.isEmpty ? String(localized: "Tuşlara basın…") : KeyGlyphs.modifiers(recorder.heldModifiers) + "…"
        }
        return action.map(KeyGlyphs.display) ?? String(localized: "Kısayol ata")
    }
}

struct GestureActionEditor: View {
    let gesture: Gesture
    let action: GestureAction?
    let onChange: (GestureAction?) -> Void

    private var shortcut: KeyShortcut? {
        switch action {
        case .shortcut(let shortcut), .focusedShortcut(let shortcut): shortcut
        default: nil
        }
    }

    private var focusesWindow: Bool {
        if case .focusedShortcut = action { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .trailing, spacing: 2) {
                if let preset = ShortcutPreset.matching(shortcut) {
                    Text(preset.name).font(.callout)
                }
                if focusesWindow {
                    Text("İmlecin altındaki pencere").font(.caption)
                }
            }
            .foregroundStyle(.secondary)
            .lineLimit(1)
            ShortcutField(gesture: gesture, action: action, onChange: setShortcut)
            menu
        }
    }

    private func setShortcut(_ shortcut: KeyShortcut?) {
        onChange(shortcut.map { focusesWindow ? .focusedShortcut($0) : .shortcut($0) })
    }

    private var menu: some View {
        Menu {
            Button("⌘ + Tıklama") { onChange(.commandClick) }
            if let shortcut {
                Toggle("Önce imlecin altındaki pencereye odaklan", isOn: Binding(
                    get: { focusesWindow },
                    set: { onChange($0 ? .focusedShortcut(shortcut) : .shortcut(shortcut)) }
                ))
            }
            Divider()
            ForEach(ShortcutPreset.groups) { group in
                Menu(group.title) {
                    ForEach(group.presets) { preset in
                        if let shortcut = preset.shortcut {
                            Button {
                                setShortcut(shortcut)
                            } label: {
                                Text(verbatim: "\(preset.name)   \(KeyGlyphs.display(shortcut))")
                            }
                        }
                    }
                }
            }
            if action != nil {
                Divider()
                Button("Kısayolu kaldır", role: .destructive) { onChange(nil) }
            }
        } label: {
            Image(systemName: "list.bullet")
        }
        .accessibilityLabel("Hazır işlemler")
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Hazır işlemlerden seç")
    }
}
