import SwiftUI

struct DevicesView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let session = model.session
        let bluetooth = model.bluetooth

        List {
            Section {
                if session.outputs.isEmpty {
                    Label("No Output", systemImage: "speaker.slash")
                        .foregroundStyle(.secondary)
                }
                ForEach(session.outputs) { port in
                    PortRow(port: port, role: "Playing To")
                }
                ForEach(session.inputs) { port in
                    PortRow(port: port, role: "Microphone")
                }
                OutputPickerRow(outputName: session.primaryOutputName)
                InputPicker(session: session)
                NavigationLink {
                    RouteHistoryView()
                } label: {
                    Label("Recent Route Changes", systemImage: "clock.arrow.circlepath")
                }
            } header: {
                Text("Audio Route")
            } footer: {
                Text("iOS only lets the system connect or disconnect AirPods and other Bluetooth audio devices. Use Output to switch between the ones already paired.")
            }

            bluetoothSections(bluetooth)
        }
        .navigationTitle("Devices")
        .navigationDestination(for: UUID.self) { id in
            BLEDeviceDetailView(deviceID: id)
        }
        .onAppear {
            session.refresh()
            bluetooth.startScan()
        }
        .onDisappear {
            bluetooth.stopScan()
        }
    }

    @ViewBuilder
    private func bluetoothSections(_ bluetooth: BluetoothLEManager) -> some View {
        switch bluetooth.availability {
        case .unauthorized:
            Section("Bluetooth LE Devices") {
                Label("Bluetooth access is off for MaxAudio.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        case .poweredOff:
            Section("Bluetooth LE Devices") {
                Label("Bluetooth is turned off.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        case .unsupported:
            Section("Bluetooth LE Devices") {
                Label("Bluetooth isn't available on this device.", systemImage: "xmark.circle")
                    .foregroundStyle(.secondary)
            }
        default:
            if !bluetooth.savedDevices.isEmpty {
                Section("My Bluetooth LE Devices") {
                    ForEach(bluetooth.savedDevices) { device in
                        BLEDeviceRow(device: device)
                    }
                }
            }
            Section {
                ForEach(bluetooth.nearbyDevices) { device in
                    BLEDeviceRow(device: device)
                }
                if bluetooth.nearbyDevices.isEmpty {
                    Text("No devices found yet.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("Nearby Bluetooth LE Devices")
                    if bluetooth.isScanning {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.leading, 4)
                    }
                }
            } footer: {
                Text("Keyboards, sensors, hearing devices and other Bluetooth LE accessories appear here. Put a device in pairing mode if you don't see it.")
            }
        }
    }
}

private struct PortRow: View {
    let port: AudioPort
    let role: String

    var body: some View {
        LabeledContent {
            Text(port.kindLabel)
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(port.name)
                    Text(role)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: port.symbolName)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct BLEDeviceRow: View {
    @Environment(AppModel.self) private var model
    let device: BLEDevice

    var body: some View {
        NavigationLink(value: device.id) {
            HStack(spacing: 12) {
                Image(systemName: "cellularbars", variableValue: Double(device.signalBars) / 4)
                    .foregroundStyle(device.connection == .connected ? Color.accentColor : Color.secondary)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .lineLimit(1)
                    Text(statusLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                actionButton
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var statusLine: String {
        var parts = [device.connectionLabel]
        if let battery = device.batteryLevel {
            parts.append("Battery \(battery)%")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var actionButton: some View {
        switch device.connection {
        case .connected:
            Button("Disconnect") { model.bluetooth.disconnect(device.id) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        case .disconnected:
            Button("Connect") { model.bluetooth.connect(device.id) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        case .connecting:
            Button("Cancel") { model.bluetooth.disconnect(device.id) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        case .disconnecting:
            ProgressView()
        }
    }
}

struct BLEDeviceDetailView: View {
    let deviceID: UUID
    @Environment(AppModel.self) private var model

    var body: some View {
        let bluetooth = model.bluetooth
        Form {
            if let device = bluetooth.devices[deviceID] {
                Section {
                    LabeledContent("Status", value: device.connectionLabel)
                    if let battery = device.batteryLevel {
                        LabeledContent("Battery", value: "\(battery)%")
                    }
                    if let rssi = device.rssi {
                        LabeledContent("Signal", value: "\(rssi) dBm")
                    }
                    if let lastSeen = device.lastSeen {
                        LabeledContent("Last Seen") {
                            Text(lastSeen, style: .relative)
                        }
                    }
                }

                Section {
                    switch device.connection {
                    case .connected:
                        Button("Disconnect", role: .destructive) { bluetooth.disconnect(deviceID) }
                    case .connecting, .disconnecting:
                        Button("Cancel") { bluetooth.disconnect(deviceID) }
                    case .disconnected:
                        Button("Connect") { bluetooth.connect(deviceID) }
                    }
                }

                Section {
                    Toggle("Keep in My Devices", isOn: Binding(
                        get: { device.isSaved },
                        set: { bluetooth.setSaved(deviceID, $0) }
                    ))
                    Toggle("Reconnect Automatically", isOn: Binding(
                        get: { device.autoReconnect },
                        set: { bluetooth.setAutoReconnect(deviceID, $0) }
                    ))
                } footer: {
                    Text("With automatic reconnect, MaxAudio connects to this device whenever it comes back in range. Disconnecting manually turns this off.")
                }

                if !device.serviceNames.isEmpty {
                    Section("Services") {
                        ForEach(device.serviceNames, id: \.self) { name in
                            Text(name)
                        }
                    }
                }
            } else {
                ContentUnavailableView("Device Unavailable", systemImage: "questionmark.circle")
            }
        }
        .navigationTitle(bluetooth.devices[deviceID]?.name ?? "Device")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct RouteHistoryView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List(model.session.history) { event in
            VStack(alignment: .leading, spacing: 2) {
                Text(event.reason)
                Text(event.outputSummary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(event.date, format: .dateTime.hour().minute().second())
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .accessibilityElement(children: .combine)
        }
        .overlay {
            if model.session.history.isEmpty {
                ContentUnavailableView(
                    "No Changes Yet",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("When audio moves between devices, it's logged here so you can see what happened and when.")
                )
            }
        }
        .navigationTitle("Route Changes")
        .navigationBarTitleDisplayMode(.inline)
    }
}
