import SwiftUI

struct ListenView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var liveListen = model.liveListen
        let state = liveListen.state

        Form {
            Section {
                VStack(spacing: 16) {
                    Image(systemName: state == .stopped ? "ear" : "ear.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(state == .running ? Color.accentColor : Color.secondary)
                        .symbolEffect(.pulse, isActive: state == .running)
                        .accessibilityHidden(true)

                    VStack(spacing: 4) {
                        Text(title(for: state))
                            .font(.title2.weight(.semibold))
                        Text(detail(for: state))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    Button {
                        Task { await liveListen.toggle() }
                    } label: {
                        Text(state == .stopped ? "Start Live Listen" : "Stop")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(state == .stopped ? Color.accentColor : Color.red)
                    .disabled(state == .starting)

                    if state == .running {
                        MeterView(meters: liveListen.meters, isActive: true)
                    }
                }
                .padding(.vertical, 8)

                if let error = liveListen.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
            }

            Section("Boost") {
                BoostControls(settings: $liveListen.settings)
            }

            Section {
                InputPicker(session: model.session)
                OutputPickerRow(outputName: model.session.primaryOutputName)
            } header: {
                Text("Route")
            } footer: {
                Text("Live Listen needs headphones or another private output. It stops automatically if sound would come from the built-in speaker.")
            }
        }
        .navigationTitle("Live Listen")
        .sensoryFeedback(.impact, trigger: liveListen.isActive)
        .onAppear {
            model.session.refresh()
        }
    }

    private func title(for state: LiveListenController.State) -> String {
        switch state {
        case .stopped: "Live Listen is Off"
        case .starting: "Starting…"
        case .running: "Listening"
        case .interrupted: "Paused"
        }
    }

    private func detail(for state: LiveListenController.State) -> String {
        switch state {
        case .stopped: "Hear the sound around your iPhone in your headphones, boosted."
        case .starting: "Opening the microphone."
        case .running: "Playing through \(model.session.primaryOutputName)."
        case .interrupted: "Another app is using audio. Live Listen resumes when it finishes."
        }
    }
}
