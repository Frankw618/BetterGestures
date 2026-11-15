import AppKit
import GestureCore
import SwiftUI

/// shortcut box that starts recording when clicked. records the physical key; ⎋ cancels.
private struct ShortcutField: View {
    let action: GestureAction?
    let onChange: (KeyShortcut?) -> Void

    @State private var isRecording = false
    @State private var heldModifiers: KeyShortcut.Modifiers = []
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            Button {
                isRecording ? stop() : start()
            } label: {
                Text(label)
                    .font(.system(.body, design: .rounded).weight(action == nil && !isRecording ? .regular : .medium))
                    .foregroundStyle(action == nil && !isRecording ? .secondary : .primary)
                    .lineLimit(1)
                    .frame(minWidth: 92, minHeight: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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
        .onDisappear { stop() }
        .animation(.easeOut(duration: 0.15), value: isRecording)
    }

    private var label: String {
        if isRecording {
            return heldModifiers.isEmpty ? String(localized: "Tuşlara basın…") : KeyGlyphs.modifiers(heldModifiers) + "…"
        }
        return action.map(KeyGlyphs.display) ?? String(localized: "Kısayol ata")
    }

    private func start() {
        stop()
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            let consumed = MainActor.assumeIsolated { handle(event) }
            return consumed ? nil : event
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording = false
        heldModifiers = []
    }

    /// true if the event was consumed (so it doesn't reach the app, e.g. menu shortcuts).
    private func handle(_ event: NSEvent) -> Bool {
        guard isRecording else { return false }
        var modifiers = Self.modifiers(event.modifierFlags)
        if event.type == .flagsChanged {
            heldModifiers = modifiers
            return false
        }
        if event.keyCode == 53, modifiers.isEmpty {  // ⎋
            stop()
            return true
        }
        if KeyShortcut.hardwareSetsFunctionFlag(keyCode: event.keyCode) {
            modifiers.remove(.function)
        }
        onChange(KeyShortcut(modifiers: modifiers, keyCode: event.keyCode))
        stop()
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

struct GestureActionEditor: View {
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
            ShortcutField(action: action, onChange: setShortcut)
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
                        Button {
                            setShortcut(preset.shortcut)
                        } label: {
                            Text(verbatim: "\(preset.name)   \(KeyGlyphs.display(preset.shortcut))")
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
