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
                slider("Azami süre", .tapMaxDuration,
                       "İlk parmağın inişinden son parmağın kalkışına kadar.")
                slider("Azami kayma", .tapMaxMovement,
                       "Herhangi bir parmak bundan fazla kayarsa dokunma sayılmaz.")
                slider("Çift dokunma aralığı", .doubleTapWindow,
                       "İki dokunuş arasındaki azami boşluk. Çift dokunma eşlenmişse tek dokunma bu kadar gecikir.")
            } header: {
                Text("3 / 4 / 5 parmak dokunma")
            }

            Section {
                slider("Bekleme süresi", .holdDuration,
                       "Parmaklar bu kadar hareketsiz kalınca tetiklenir.")
                slider("Azami kayma", .holdMaxMovement, nil)
            } header: {
                Text("Basılı tutma")
            }

            Section {
                slider("Sabit parmağın bekleme süresi", .tipTapAnchorMinHold,
                       "Diğer parmaklar dokunmadan önce sabit parmaklar en az bu süre boyunca yerinde kalmalı.")
                slider("Sabit parmağın azami kayması", .tipTapAnchorMaxMovement,
                       "Dokunmadan önce ve dokunma sırasında sabit parmakların ne kadar kayabileceğini belirler. İki sabit parmakla dokunurken, dokunan parmak kalktığı anda sabit parmaklardan biri biraz daha kayabilir.")
                slider("Dokunuşun azami süresi", .tipTapMaxDuration,
                       "Dokunan parmak bundan uzun basılı kalırsa tetiklenmez.")
                slider("Dokunuşun azami kayması", .tipTapMaxMovement, nil)
                slider("İki parmakla dokunma aralığı", .tipTapPairWindow,
                       "İki parmakla TipTap'te ikinci parmak ilkinden en geç bu kadar sonra inmeli.")
            } header: {
                Text("TipTap")
            }

            Section {
                slider("Tetikleme mesafesi", .swipeMinDistance,
                       "Parmakların ortalama yol alması bunu geçince jest tetiklenir.")
                slider("Çapraz tolerans", .swipeMaxOffAxisRatio,
                       "Yan eksendeki hareketin ana eksene oranı. Düşükse yalnızca düz kaydırmalar geçer.")
                slider("Parmak uyumu", .swipeMinFingerAgreement,
                       "Her parmak ortalamanın en az bu oranı kadar aynı yöne gitmeli. Sıkıştırma ve döndürmeyi eler.")
            } header: {
                Text("Kaydırma hareketleri")
            }

            Section {
                HStack {
                    Text(distanceNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Varsayılanlara dön") {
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
    private var referenceDevice: TouchSource.Device? {
        let measured = state.devices.filter { $0.width > 0 && $0.height > 0 }
        return measured.first(where: { !$0.builtIn }) ?? measured.first
    }

    private var distanceNote: String {
        if let device = referenceDevice {
            String(localized: "Yatay (↔) ve dikey (↕) mesafeler ayrı gösterilir. Milimetre değerleri \(device.name) içindir.")
        } else {
            String(localized: "Mesafeler her eksendeki trackpad boyutuna oranla verilir.")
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
        case .ratio:
            return GestureMeasurement.ratio(value)
        }
    }

    private func slider(
        _ title: LocalizedStringKey, _ field: RecognizerTuning.Field, _ help: LocalizedStringKey?
    ) -> some View {
        // with a `step` the macos slider draws lots of tick marks, so we round the value instead.
        let kind = field.unit
        let range = field.sliderRange
        let step = kind == .duration ? 0.01 : (kind == .distance ? 0.0025 : 0.05)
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
            if let help {
                Text(help).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
