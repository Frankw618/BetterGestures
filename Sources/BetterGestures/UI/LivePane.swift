import GestureCore
import SwiftUI

/// draws fingers on each trackpad live and lists gesture decisions; the place to look when tuning.
struct LivePane: View {
    @Bindable var state: AppState
    @State private var live = TouchPipeline.LiveSnapshot()
    @State private var subscription: UUID?

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 20) {
                if state.devices.isEmpty {
                    ContentUnavailableView("Trackpad bulunamadı", systemImage: "rectangle.dashed")
                }
                ForEach(state.devices) { device in
                    TrackpadView(device: device, frame: live.frames[device.id],
                                 tipTapOnlyPalm: live.tipTapOnlyPalmIDs[device.id] != nil,
                                 heldButtons: live.heldButtons[device.id] ?? [])
                }
            }
            .frame(height: 250)
            .padding(20)

            Divider()
            HistoryView(state: state)
        }
        .background { WindowVisibility(changed: updateSubscription) }
        .onDisappear { updateSubscription(false) }
    }

    private func updateSubscription(_ visible: Bool) {
        if visible {
            guard subscription == nil else { return }
            let (token, initial) = state.observeLive { live = $0 }
            subscription = token
            live = initial
        } else {
            if let subscription { state.stopObservingLive(subscription) }
            subscription = nil
        }
    }
}

private struct TrackpadView: View {
    let device: TouchSource.Device
    let frame: TouchFrame?
    let tipTapOnlyPalm: Bool
    let heldButtons: Set<CGMouseButton>

    private var touches: [TouchPoint] { frame?.touches ?? [] }
    private var fingerCount: Int { frame?.pressedTouches.count ?? 0 }

    private var pauseMessage: LocalizedStringKey? {
        if heldButtons.isEmpty { return nil }
        if heldButtons == [.left] { return "Sol düğme basılı, TipTap duraklatıldı" }
        if heldButtons == [.right] { return "Sağ düğme basılı, TipTap duraklatıldı" }
        return "Düğmeler basılı, TipTap duraklatıldı"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(device.name).font(.headline)
                Spacer()
                if tipTapOnlyPalm {
                    Label("TipTap: \(fingerCount) · Tıklama: \(fingerCount + 1)", systemImage: "circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    if frame?.ignoredPalmID != nil {
                        Label("Avuç içi yok sayıldı", systemImage: "circle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Text(fingerCount == 0 ? "boş" : "\(fingerCount) parmak")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            Canvas { context, size in
                let pad = RoundedRectangle(cornerRadius: 14).path(in: CGRect(origin: .zero, size: size))
                context.fill(pad, with: .color(.primary.opacity(0.05)))
                context.stroke(pad, with: .color(.primary.opacity(0.18)), lineWidth: 1)

                for t in touches {
                    let p = CGPoint(x: t.x * size.width, y: (1 - t.y) * size.height)
                    let pressed = t.phase.isPressed
                    let ignored = t.id == frame?.ignoredPalmID
                    let r: CGFloat = pressed ? 15 : 11
                    let circle = Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
                    if ignored {
                        context.stroke(circle, with: .color(.orange), lineWidth: 2)
                    } else if pressed {
                        context.fill(circle, with: .color(.accentColor.opacity(0.85)))
                        // velocity vector (where it'll be in 0.15 s).
                        var v = Path()
                        v.move(to: p)
                        v.addLine(to: CGPoint(x: p.x + t.vx * size.width * 0.15, y: p.y - t.vy * size.height * 0.15))
                        context.stroke(v, with: .color(.accentColor), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    } else {
                        context.stroke(circle, with: .color(.secondary.opacity(0.7)),
                                       style: StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
                    }
                    let labelColor: Color = ignored ? .orange : (pressed ? .white : .secondary)
                    // Keep the ID readable even when its marker is centered on an edge.
                    let labelPoint = CGPoint(x: min(max(p.x, 8), size.width - 8),
                                             y: min(max(p.y, 7), size.height - 7))
                    context.draw(Text(verbatim: "\(t.id)").font(.caption2.monospacedDigit()).foregroundStyle(labelColor),
                                 at: labelPoint)
                }
            }
            .aspectRatio(device.previewAspectRatio, contentMode: .fit)
            .overlay(alignment: .topLeading) {
                if let pauseMessage {
                    Label(pauseMessage, systemImage: "pause.circle.fill")
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: 360)
    }
}

private struct HistoryView: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Jest geçmişi").font(.headline)
                Text("tanınan ve reddedilen (gerekçesiyle)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Temizle") { state.clearHistory() }
                    .disabled(state.history.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            if state.history.isEmpty {
                ContentUnavailableView("Henüz jest yok", systemImage: "hand.tap",
                                       description: Text("Trackpad'de atanmış bir jest deneyin."))
                    .frame(maxHeight: .infinity)
            } else {
                List(state.history) { entry in
                    HistoryRow(entry: entry)
                }
                .listStyle(.inset)
            }
        }
    }
}

private struct HistoryRow: View {
    let entry: TouchPipeline.Event

    private var statusIcon: (name: String, color: Color) {
        switch entry.outcome {
        case .sent, .close(.restored), .close(.alreadyFocused): ("checkmark.circle.fill", .green)
        case .close(.prompt), .close(.userChanged): ("info.circle", .secondary)
        case .closeNotSent, .close(.originUnavailable), .close(.originalUnavailable), .close(.unconfirmed), .close(.restoreFailed):
            ("exclamationmark.triangle", .orange)
        case .closeDeferred: ("clock", .secondary)
        case .preview: ("eye", .accentColor)
        case .pending: ("clock", .secondary)
        case .disabled, .excludedApplication, .cancelled: ("minus.circle", .secondary)
        case .rejected: ("xmark.circle", .orange)
        case .timedOut, .permissionDenied, .targetChanged, .targetUnavailable, .focusFailed, .eventCreationFailed:
            ("exclamationmark.triangle", .orange)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: statusIcon.name)
                .foregroundStyle(statusIcon.color)
            Text(entry.gesture.title)
                .frame(width: 150, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(detail).foregroundStyle(.secondary)
                Text(entry.timing.summary).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
            }
            Spacer()
            Text(entry.date, format: .dateTime.hour().minute().second())
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
    }

    private var detail: String {
        guard entry.recognized, let action = entry.action else { return entry.outcome.label }
        let keys = KeyGlyphs.display(action)
        return entry.outcome == .sent ? "→ \(keys)" : "\(keys) · \(entry.outcome.label)"
    }
}

private extension GestureTiming {
    var summary: String {
        func stage(_ name: String, _ seconds: Double?) -> String? {
            seconds.map { "\(name) \(($0 * 1000).formatted(.number.precision(.fractionLength(0...2)))) ms" }
        }
        return [stage(String(localized: "Tanıma"), recognition), stage(String(localized: "Hedef tespiti"), capture),
                stage(String(localized: "Sıra"), queue), stage(String(localized: "Gönderim"), dispatch)]
            .compactMap { $0 }.joined(separator: " · ")
    }
}
