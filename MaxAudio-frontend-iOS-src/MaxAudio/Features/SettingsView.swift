import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(ExportPreferences.formatKey) private var formatRaw = ExportAudioFormat.aac.rawValue

    var body: some View {
        @Bindable var bluetooth = model.bluetooth

        Form {
            Section {
                Picker("Audio Format", selection: $formatRaw) {
                    ForEach(ExportAudioFormat.allCases) { format in
                        Text(format.title).tag(format.rawValue)
                    }
                }
            } header: {
                Text("Boosted Copies")
            } footer: {
                Text("Lossless applies to audio files. Videos always use AAC so they play everywhere.")
            }

            Section("Devices") {
                Toggle("Hide Unnamed Bluetooth Devices", isOn: $bluetooth.hidesUnnamedDevices)
            }

            Section {
                Label("Add the MaxAudio Live Listen control to Control Center or the Lock Screen.", systemImage: "switch.2")
                Label("Assign it to the Action Button in Settings.", systemImage: "button.programmable")
                Label("Say “Start Live Listen in MaxAudio” to Siri, or use it in Shortcuts.", systemImage: "mic")
            } header: {
                Text("Live Listen From Anywhere")
            }

            Section {
                Label("Boost applies to sound MaxAudio plays itself: Live Listen, and the audio and video in your Boost library.", systemImage: "checkmark.circle")
                Label("iOS doesn't let any app change the volume of other apps or phone calls.", systemImage: "xmark.circle")
                Label("Apple's own AirPods Live Listen can't be switched by apps, so MaxAudio provides its own.", systemImage: "xmark.circle")
                Label("Very high boost can be loud enough to damage hearing. Raise it gradually.", systemImage: "exclamationmark.triangle")
            } header: {
                Text("Good to Know")
            }

            Section {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            }
        }
        .navigationTitle("Settings")
    }
}
