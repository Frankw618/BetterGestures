import GestureCore
import SwiftUI

/// recognition thresholds. applied live while dragging, written to the config on release.
struct TuningPane: View {
    @Bindable var state: AppState

    var body: some View {
        Form {
            if let error = state.configError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Section {
                slider("Maximum duration", .tapMaxDuration,
                       "From the first finger touching down to the last finger lifting.")
                slider("Maximum movement", .tapMaxMovement,
                       "If any finger moves more than this, it doesn’t count as a tap.")
            } header: {
                Text("3-, 4- and 5-finger taps")
            }

            Section {
                slider("Hold duration", .holdDuration,
                       "Triggers when the fingers stay still this long.")
                slider("Maximum movement", .holdMaxMovement, nil)
            } header: {
                Text("Hold")
            }

            Section {
                slider("Resting-finger hold time", .tipTapAnchorMinHold,
                       "Each resting finger must stay still for at least this long before the tapping finger lands.")
                slider("Maximum resting-finger movement", .tipTapAnchorMaxMovement,
                       "How far the resting fingers may move before and during the tap. With two resting fingers, one may shift a little farther at the instant the tapping finger lifts.")
                slider("Maximum tap duration", .tipTapMaxDuration,
                       "Doesn’t trigger if the tapping finger stays down longer than this.")
                slider("Maximum tap movement", .tipTapMaxMovement, nil)
            } header: {
                Text("TipTap")
            }

            Section {
                HStack {
                    Text(distanceNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Restore Defaults") {
                        state.tuning = RecognizerTuning()
                        state.saveConfig()
                    }
                    .disabled(state.tuning == RecognizerTuning())
                }
            }
        }
        .formStyle(.grouped)
        .disabled(!state.hasUsableConfig)
    }

    /// device used to turn distances into mm (the magic trackpad if there is one).
    private var referenceDevice: TrackpadDevice? {
        let measured = state.devices.filter { $0.width > 0 && $0.height > 0 }
        return measured.first(where: { !$0.builtIn }) ?? measured.first
    }

    private var distanceNote: String {
        if let device = referenceDevice {
            "Horizontal (↔) and vertical (↕) distances are shown separately. Millimeters are for \(device.name)."
        } else {
            "Distances are relative to the width or height of the trackpad along each axis."
        }
    }

    private func format(_ value: Double, _ kind: RecognizerTuning.Field.Unit) -> String {
        switch kind {
        case .duration:
            return GestureMeasurement.duration(value)
        case .distance:
            let percent = GestureMeasurement.distance(value)
            guard let device = referenceDevice, (value * device.width).isFinite, (value * device.height).isFinite
            else { return percent }
            return percent + " · " + GestureMeasurement.axisDistances(value, width: device.width, height: device.height)
        }
    }

    private func slider(
        _ title: String, _ field: RecognizerTuning.Field, _ help: String?
    ) -> some View {
        // with a `step` the macos slider draws lots of tick marks, so we round the value instead.
        let kind = field.unit
        let range = field.sliderRange
        let step = kind == .duration ? 0.01 : 0.0025
        let value = Binding(
            get: { min(range.upperBound, max(range.lowerBound, state.tuning[keyPath: field.keyPath])) },
            set: { state.tuning[keyPath: field.keyPath] = ($0 / step).rounded() * step }
        )
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(format(state.tuning[keyPath: field.keyPath], kind))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range) { editing in
                if !editing { state.saveConfig() }
            }
            .labelsHidden()
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(format(state.tuning[keyPath: field.keyPath], kind)))
            if let help {
                Text(help).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
