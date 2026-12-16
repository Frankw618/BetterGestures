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
             NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown], handler: $0)
         },
         removeMonitor: @escaping (Any) -> Void = NSEvent.removeMonitor) {
        self.keyWindow = keyWindow
        self.installMonitor = installMonitor
        self.removeMonitor = removeMonitor
    }

    isolated deinit {
        if let monitor { removeMonitor(monitor) }
    }

    func start(for target: Gesture, containsClick: @escaping @MainActor @Sendable (NSPoint) -> Bool = { _ in false },
               commit: @escaping (KeyShortcut) -> Void) {
        cancel()
        guard let window = keyWindow() else { return }
        generation += 1
        let recording = generation
        gesture = target
        self.commit = commit
        monitor = installMonitor { [weak self] event in
            let eventWindow = event.windowNumber
            let type = event.type
            let click = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
            let point = click ? event.locationInWindow : .zero
            let code = click ? 0 : event.keyCode
            let repeated = type == .keyDown && event.isARepeat
            let flags = event.modifierFlags
            let consumed = MainActor.assumeIsolated {
                guard let self, self.generation == recording, self.gesture == target else { return false }
                guard self.keyWindow() == window, eventWindow == window else {
                    self.cancel()
                    return false
                }
                if click {
                    if !containsClick(point) { self.cancel() }
                    return false // the click still belongs to its original control
                }
                // Space can start recording via the keyboard. Repeats of an
                // already held key must not commit or escape to the old control.
                if repeated { return true }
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

/// NSWindow keeps a button focused after a click on empty space. Measure the field in the
/// window's coordinates so that click cancels recording before a later key can be consumed.
@MainActor private final class RecordingRegion {
    weak var view: NSView?

    func contains(_ point: NSPoint) -> Bool {
        guard let view, view.window != nil else { return false }
        return view.bounds.contains(view.convert(point, from: nil))
    }
}

private struct FieldBackground: NSViewRepresentable {
    let region: RecordingRegion

    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker {
        let view = Marker()
        region.view = view
        return view
    }
    func updateNSView(_ view: Marker, context: Context) {}
}

/// A recording consumes the next physical key, including Escape.
private struct ShortcutField: View {
    let gesture: Gesture
    let action: GestureAction?
    let onChange: (KeyShortcut?) -> Void

    @Environment(ShortcutRecorder.self) private var recorder
    @FocusState private var fieldFocused: Bool
    @State private var region = RecordingRegion()
    private var isRecording: Bool { recorder.gesture == gesture }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if isRecording {
                    recorder.cancel()
                } else {
                    fieldFocused = true
                    recorder.start(for: gesture, containsClick: region.contains) { [onChange] in onChange($0) }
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
            .accessibilityIdentifier("record-\(gesture.rawValue)")
            .accessibilityLabel(isRecording ? "Recording shortcut" : "Shortcut: \(label)")
            .help(isRecording ? "Press keys…" : "Click to record a shortcut")
            if isRecording {
                Button("Cancel") { recorder.cancel(for: gesture) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("cancel-recording-\(gesture.rawValue)")
            } else if action != nil {
                Button {
                    onChange(nil)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .help("Remove shortcut")
                .accessibilityLabel("Remove shortcut")
                .accessibilityIdentifier("clear-\(gesture.rawValue)")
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
        .background(FieldBackground(region: region))
        .onDisappear { recorder.cancel(for: gesture) }
        .onChange(of: fieldFocused) { _, focused in
            if !focused { recorder.cancel(for: gesture) }
        }
        .onChange(of: action) { recorder.cancel(for: gesture) }
        .animation(.easeOut(duration: 0.15), value: isRecording)
    }

    private var label: String {
        if isRecording {
            return recorder.heldModifiers.isEmpty ? "Press keys…" : KeyGlyphs.modifiers(recorder.heldModifiers) + "…"
        }
        return action.map(KeyGlyphs.display) ?? "Record Shortcut"
    }
}

struct GestureActionEditor: View {
    let gesture: Gesture
    let action: GestureAction?
    var isInactive = false
    var focusPaused = false
    var conflict: String? = nil
    let onChange: (GestureAction?) -> Void

    private var notice: String? {
        if let conflict { return conflict }
        return isInactive ? "Paused while 3-finger Hold is assigned." : nil
    }

    private var shortcut: KeyShortcut? {
        switch action {
        case .shortcut(let shortcut), .focusedShortcut(let shortcut): shortcut
        default: nil
        }
    }

    // Re-recording a shortcut preserves its saved mode even while Focus Follows Mouse is on.
    private var savedFocus: Bool {
        if case .focusedShortcut = action { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 8) {
                if savedFocus && !focusPaused {
                    Image(systemName: "scope")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Window under pointer")
                        .help("Window under pointer")
                }
                ShortcutField(gesture: gesture, action: action, onChange: setShortcut)
                menu
            }
            if let notice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("binding-notice-\(gesture.rawValue)")
            }
        }
    }

    private func setShortcut(_ shortcut: KeyShortcut?) {
        onChange(shortcut.map { savedFocus ? .focusedShortcut($0) : .shortcut($0) })
    }

    private func focusSetting(for shortcut: KeyShortcut) -> Binding<Bool> {
        guard !focusPaused else { return .constant(false) }
        return Binding(get: { savedFocus }, set: {
            onChange($0 ? .focusedShortcut(shortcut) : .shortcut(shortcut))
        })
    }

    private var menu: some View {
        Menu {
            Button("⌘ + Click") { onChange(.commandClick) }
            if let shortcut {
                Toggle(focusPaused ? "Focus window under pointer first (paused)" : "Focus window under pointer first",
                       isOn: focusSetting(for: shortcut))
                    .disabled(focusPaused)
            }
        } label: {
            Image(systemName: "list.bullet")
        }
        .accessibilityLabel("Presets")
        .accessibilityIdentifier("actions-\(gesture.rawValue)")
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose a preset")
    }
}
