import GestureCore
import SwiftUI

struct GesturesPane: View {
    @Bindable var state: AppState
    @Binding var expanded: Set<GestureGroup>
    @State private var flashing: Gesture?
    @State private var flashTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $state.isEnabled) {
                    Text("Gestures enabled")
                    Text(state.isSettingsKey
                         ? "Try an assigned gesture to highlight its row and preview its shortcut."
                         : "Recognized gestures send their assigned shortcut.")
                }
                .toggleStyle(.switch)
                .accessibilityLabel("Gestures enabled")
                if let error = state.configError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("Reload") { state.reloadConfig() }
                }
                if !state.isAccessibilityTrusted {
                    PermissionWarning(state: state)
                }
            }

            ForEach(GestureGroup.allCases) { group in
                let isExpanded = expanded.contains(group)
                Section {
                    GroupHeader(group: group, isExpanded: isExpanded,
                                mapped: group.gestures.count { state.bindings[$0] != nil }) {
                        withAnimation(.easeOut(duration: 0.15)) {
                            if isExpanded { expanded.remove(group) } else { expanded.insert(group) }
                        }
                    }
                    if isExpanded {
                        ForEach(group.gestures) { gesture in
                            GestureRow(gesture: gesture, state: state, highlighted: flashing == gesture)
                                .disabled(!state.hasUsableConfig)
                        }
                    }
                } footer: {
                    if isExpanded {
                        Text(group.footer).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: state.lastRecognized?.id) {
            guard let gesture = state.lastRecognized?.gesture else { return }
            // the window promises the row lights up, so a closed group has to open for it.
            if let group = GestureGroup.allCases.first(where: { $0.gestures.contains(gesture) }) {
                expanded.insert(group)
            }
            flashing = gesture
            flashTask?.cancel()
            flashTask = Task {
                try? await Task.sleep(for: .milliseconds(900))
                if !Task.isCancelled { flashing = nil }
            }
        }
    }
}

private struct GroupHeader: View {
    let group: GestureGroup
    let isExpanded: Bool
    let mapped: Int
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(isExpanded ? .degrees(90) : .zero)
                Text(group.title).fontWeight(.medium)
                Spacer()
                if mapped > 0 {
                    Text(verbatim: "\(mapped)/\(group.gestures.count)")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct GestureRow: View {
    let gesture: Gesture
    @Bindable var state: AppState
    let highlighted: Bool

    var body: some View {
        HStack(spacing: 12) {
            GestureGlyph(gesture: gesture, highlighted: highlighted)
            VStack(alignment: .leading, spacing: 2) {
                Text(gesture.rowTitle)
                if let subtitle = gesture.subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            GestureActionEditor(gesture: gesture, action: state.bindings[gesture],
                                isInactive: state.inactiveBindings.contains(gesture),
                                focusPaused: state.hoverFocus.enabled,
                                conflict: state.bindingConflict.flatMap { $0.gesture == gesture ? $0.message : nil }) {
                state.setAction($0, for: gesture)
            }
        }
        .padding(.vertical, 2)
    }
}

struct PermissionWarning: View {
    let state: AppState

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("No Accessibility permission")
                Text("Shortcuts can’t be sent without permission.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            AccessibilityButtons(state: state)
        }
    }
}

struct AccessibilityButtons: View {
    let state: AppState

    var body: some View {
        Button("Request Permission") { state.requestAccessibility() }
        Button("Open Settings") { state.openAccessibilitySettings() }
    }
}
