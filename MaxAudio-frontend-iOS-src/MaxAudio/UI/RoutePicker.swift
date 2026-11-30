import AVKit
import SwiftUI

/// The system audio-output picker. iOS does not let apps choose an output
/// themselves; this is the supported one-tap way to switch between AirPods,
/// other Bluetooth devices, AirPlay and the built-in speaker.
private struct RoutePickerRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = false
        // The row behind it provides the visuals; the picker only needs to catch the tap.
        view.tintColor = .clear
        view.activeTintColor = .clear
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// A full-width row that opens the system output picker when tapped.
struct OutputPickerRow: View {
    let outputName: String

    var body: some View {
        HStack {
            Label("Output", systemImage: "airplayaudio")
            Spacer()
            Text(outputName)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .overlay {
            RoutePickerRepresentable()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Output")
        .accessibilityValue(outputName)
        .accessibilityHint("Opens the system output picker")
        .accessibilityAddTraits(.isButton)
    }
}

/// Lets the user choose which microphone feeds Live Listen.
struct InputPicker: View {
    let session: AudioSessionController

    var body: some View {
        if session.availableInputs.isEmpty {
            LabeledContent {
                Text("None")
            } label: {
                Label("Microphone", systemImage: "mic.fill")
            }
        } else {
            Picker(selection: Binding(
                get: { session.selectedInputID ?? session.availableInputs.first?.id ?? "" },
                set: { try? session.selectInput(id: $0) }
            )) {
                ForEach(session.availableInputs) { port in
                    Text(port.name).tag(port.id)
                }
            } label: {
                Label("Microphone", systemImage: "mic.fill")
            }
        }
    }
}
