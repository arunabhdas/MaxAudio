import SwiftUI

/// Boost, rumble filter and equalizer rows. Place inside a `Form` section.
struct BoostControls: View {
    @Binding var settings: BoostSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Boost")
                Spacer()
                Text(formatDecibels(settings.gainDB))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $settings.gainDB, in: BoostSettings.gainRange, step: 1) {
                Text("Boost")
            } minimumValueLabel: {
                Image(systemName: "speaker.fill")
            } maximumValueLabel: {
                Image(systemName: "speaker.wave.3.fill")
            }
            .foregroundStyle(.secondary)
            .accessibilityValue(formatDecibels(settings.gainDB))
        }
        .sensoryFeedback(.selection, trigger: settings.gainDB)

        Toggle("Reduce Rumble", isOn: $settings.reduceRumble)

        DisclosureGroup("Equalizer") {
            Menu {
                ForEach(EqualizerPreset.all) { preset in
                    Button(preset.name) {
                        settings.apply(preset)
                    }
                }
            } label: {
                LabeledContent("Preset", value: settings.matchingPreset?.name ?? "Custom")
            }
            EqualizerSlider(title: "Bass", value: $settings.lowDB)
            EqualizerSlider(title: "Voice", value: $settings.midDB)
            EqualizerSlider(title: "Treble", value: $settings.highDB)
        }
    }
}

private struct EqualizerSlider: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(formatDecibels(value))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: BoostSettings.eqRange, step: 1) {
                Text(title)
            }
            .accessibilityValue(formatDecibels(value))
        }
    }
}

/// Output level bar with a limiter indicator.
struct MeterView: View {
    let meters: MeterReading
    let isActive: Bool

    private var level: Double {
        guard isActive else { return 0 }
        return Double(min(max((meters.outputDBFS + 60) / 60, 0), 1))
    }

    private var isLimiting: Bool {
        isActive && meters.gainReductionDB > 0.5
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule()
                        .fill(isLimiting ? Color.orange : Color.green)
                        .frame(width: max(proxy.size.width * level, level > 0 ? 8 : 0))
                }
            }
            .frame(height: 8)
            .animation(.linear(duration: 0.08), value: level)

            HStack {
                Text("Output Level")
                Spacer()
                if isLimiting {
                    Text("Limiting \(Int(meters.gainReductionDB.rounded())) dB")
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Output level")
        .accessibilityValue(isActive ? "\(Int(level * 100)) percent\(isLimiting ? ", limiting" : "")" : "Inactive")
    }
}
