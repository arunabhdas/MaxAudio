import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct MaxAudioControlsBundle: WidgetBundle {
    var body: some Widget {
        LiveListenControl()
        LiveListenLiveActivity()
    }
}

/// The Live Listen toggle for Control Center, the Lock Screen and the Action Button.
struct LiveListenControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: SharedState.liveListenControlKind, provider: Provider()) { isOn in
            ControlWidgetToggle("Live Listen", isOn: isOn, action: ToggleLiveListenIntent()) { isOn in
                Label(isOn ? "On" : "Off", systemImage: isOn ? "ear.fill" : "ear")
            }
            .tint(.orange)
        }
        .displayName("Live Listen")
        .description("Hear the sound around your iPhone in your headphones, boosted by MaxAudio.")
    }

    struct Provider: ControlValueProvider {
        var previewValue: Bool { false }

        func currentValue() async throws -> Bool {
            SharedState.isLiveListenActive
        }
    }
}

/// Shown on the Lock Screen and in the Dynamic Island while Live Listen runs.
struct LiveListenLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LiveListenActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: "ear.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Live Listen")
                        .font(.headline)
                    Text(detail(for: context.state))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                StopButton()
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "ear.fill")
                        .font(.title2)
                        .foregroundStyle(.orange)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text("Live Listen")
                            .font(.headline)
                        Text(detail(for: context.state))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    StopButton()
                }
            } compactLeading: {
                Image(systemName: "ear.fill")
                    .foregroundStyle(.orange)
            } compactTrailing: {
                Text(formatDecibels(context.state.gainDB))
                    .monospacedDigit()
            } minimal: {
                Image(systemName: "ear.fill")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func detail(for state: LiveListenActivityAttributes.ContentState) -> String {
        "\(state.outputName) · \(formatDecibels(state.gainDB))"
    }
}

private struct StopButton: View {
    var body: some View {
        Button(intent: StopLiveListenIntent()) {
            Label("Stop", systemImage: "stop.fill")
                .labelStyle(.iconOnly)
        }
        .tint(.red)
    }
}
