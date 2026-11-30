import CoreBluetooth
import Foundation
import Observation

struct BLEDevice: Identifiable, Hashable, Sendable {
    enum Connection: Sendable {
        case disconnected
        case connecting
        case connected
        case disconnecting
    }

    let id: UUID
    var name: String
    var hasName: Bool
    var rssi: Int?
    var connection: Connection = .disconnected
    var batteryLevel: Int?
    var isSaved = false
    var autoReconnect = false
    var lastSeen: Date?
    var serviceNames: [String] = []

    /// 0...4 bars from signal strength.
    var signalBars: Int {
        guard let rssi else { return 0 }
        switch rssi {
        case (-55)...: return 4
        case (-67)...: return 3
        case (-80)...: return 2
        default: return 1
        }
    }

    var connectionLabel: String {
        switch connection {
        case .disconnected: "Not Connected"
        case .connecting: autoReconnect ? "Waiting to Connect" : "Connecting…"
        case .connected: "Connected"
        case .disconnecting: "Disconnecting…"
        }
    }
}

/// Scans for, connects to and disconnects from Bluetooth LE devices.
///
/// iOS only exposes Bluetooth LE to apps. Classic Bluetooth audio devices
/// (AirPods, most headphones and speakers) can only be connected by the system.
@MainActor
@Observable
final class BluetoothLEManager: NSObject {
    enum Availability: Sendable {
        case notRequested
        case unknown
        case poweredOn
        case poweredOff
        case unauthorized
        case unsupported
    }

    private(set) var availability: Availability = .notRequested
    private(set) var isScanning = false
    private(set) var devices: [UUID: BLEDevice] = [:]

    var hidesUnnamedDevices: Bool {
        didSet { UserDefaults.standard.set(hidesUnnamedDevices, forKey: Self.hidesUnnamedKey) }
    }

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var peripherals: [UUID: CBPeripheral] = [:]
    @ObservationIgnored private var saved: [UUID: SavedDevice]
    @ObservationIgnored private var wantsScan = false
    @ObservationIgnored private var lastAdvertisementUpdate: [UUID: Date] = [:]

    private struct SavedDevice: Codable {
        var name: String
        var autoReconnect: Bool
    }

    private static let savedKey = "bluetooth.savedDevices"
    private static let hidesUnnamedKey = "bluetooth.hidesUnnamedDevices"
    private static let batteryService = CBUUID(string: "180F")
    private static let batteryLevelCharacteristic = CBUUID(string: "2A19")
    /// Services used to find LE devices the system is already connected to.
    private static let commonServices = ["180F", "180A", "1812", "180D", "184E", "1850", "1853", "1854", "1844"].map(CBUUID.init(string:))
    private static let serviceNames: [String: String] = [
        "180F": "Battery",
        "180A": "Device Information",
        "1812": "Keyboard / Mouse / Controller",
        "180D": "Heart Rate",
        "1816": "Cycling Speed and Cadence",
        "1818": "Cycling Power",
        "181A": "Environmental Sensing",
        "1844": "Volume Control",
        "1848": "Media Control",
        "184E": "LE Audio Stream",
        "1850": "LE Audio Capabilities",
        "1853": "LE Audio",
        "1854": "Hearing Device",
    ]

    override init() {
        if let data = UserDefaults.standard.data(forKey: Self.savedKey),
           let decoded = try? JSONDecoder().decode([UUID: SavedDevice].self, from: data) {
            saved = decoded
        } else {
            saved = [:]
        }
        hidesUnnamedDevices = UserDefaults.standard.object(forKey: Self.hidesUnnamedKey) as? Bool ?? true
        super.init()
        for (id, entry) in saved {
            devices[id] = BLEDevice(id: id, name: entry.name, hasName: true, isSaved: true, autoReconnect: entry.autoReconnect)
        }
    }

    // MARK: - Lists for the UI

    var savedDevices: [BLEDevice] {
        devices.values.filter(\.isSaved).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var nearbyDevices: [BLEDevice] {
        devices.values
            .filter { !$0.isSaved && (!hidesUnnamedDevices || $0.hasName || $0.connection != .disconnected) }
            .sorted { ($0.rssi ?? -200, $1.name) > ($1.rssi ?? -200, $0.name) }
    }

    // MARK: - Lifecycle

    /// Creates the central manager. The first call triggers the Bluetooth
    /// permission prompt, so it is deferred until the Devices tab is opened.
    func activate() {
        guard central == nil else { return }
        availability = .unknown
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func startScan() {
        wantsScan = true
        activate()
        beginScanIfPossible()
    }

    func stopScan() {
        wantsScan = false
        central?.stopScan()
        isScanning = false
    }

    private func beginScanIfPossible() {
        guard wantsScan, let central, central.state == .poweredOn, !isScanning else { return }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        isScanning = true
    }

    // MARK: - Connections

    func connect(_ id: UUID) {
        guard let central, central.state == .poweredOn, let peripheral = peripheral(for: id) else { return }
        devices[id]?.connection = .connecting
        // A connection request never times out: iOS completes it whenever the
        // device comes into range, which is what makes auto-reconnect reliable.
        central.connect(peripheral)
    }

    func disconnect(_ id: UUID) {
        guard let central, let peripheral = peripherals[id] else { return }
        // A manual disconnect also cancels auto-reconnect, otherwise the device
        // would come straight back.
        if devices[id]?.autoReconnect == true {
            setAutoReconnect(id, false)
        }
        devices[id]?.connection = peripheral.state == .connected ? .disconnecting : .disconnected
        central.cancelPeripheralConnection(peripheral)
    }

    func setSaved(_ id: UUID, _ isSaved: Bool) {
        guard var device = devices[id] else { return }
        device.isSaved = isSaved
        if !isSaved {
            device.autoReconnect = false
        }
        devices[id] = device
        persist(device)
    }

    func setAutoReconnect(_ id: UUID, _ enabled: Bool) {
        guard var device = devices[id] else { return }
        device.autoReconnect = enabled
        if enabled {
            device.isSaved = true
        }
        devices[id] = device
        persist(device)
        if enabled, device.connection == .disconnected {
            connect(id)
        }
    }

    private func peripheral(for id: UUID) -> CBPeripheral? {
        if let known = peripherals[id] { return known }
        guard let found = central?.retrievePeripherals(withIdentifiers: [id]).first else { return nil }
        track(found)
        return found
    }

    private func track(_ peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripherals[peripheral.identifier] = peripheral
    }

    private func persist(_ device: BLEDevice) {
        if device.isSaved {
            saved[device.id] = SavedDevice(name: device.name, autoReconnect: device.autoReconnect)
        } else {
            saved[device.id] = nil
        }
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.savedKey)
        }
    }

    private func upsert(_ peripheral: CBPeripheral, advertisedName: String? = nil, rssi: Int? = nil) {
        let id = peripheral.identifier
        let name = peripheral.name ?? advertisedName
        var device = devices[id] ?? BLEDevice(id: id, name: name ?? "Unnamed Device", hasName: name != nil)
        if let name {
            device.name = name
            device.hasName = true
        }
        if let rssi, rssi < 0 {
            device.rssi = rssi
            device.lastSeen = .now
        }
        device.connection = Self.connection(for: peripheral.state)
        devices[id] = device
    }

    private static func connection(for state: CBPeripheralState) -> BLEDevice.Connection {
        switch state {
        case .connected: .connected
        case .connecting: .connecting
        case .disconnecting: .disconnecting
        default: .disconnected
        }
    }

    private func poweredOn(_ central: CBCentralManager) {
        // Saved devices: re-create their peripherals and resume auto-reconnect.
        for peripheral in central.retrievePeripherals(withIdentifiers: Array(saved.keys)) {
            track(peripheral)
            upsert(peripheral)
            if saved[peripheral.identifier]?.autoReconnect == true, peripheral.state == .disconnected {
                connect(peripheral.identifier)
            }
        }
        // LE devices that the system (or another app) already has connected.
        for peripheral in central.retrieveConnectedPeripherals(withServices: Self.commonServices) {
            track(peripheral)
            upsert(peripheral)
        }
        beginScanIfPossible()
    }
}

// MARK: - CBCentralManagerDelegate

extension BluetoothLEManager: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            availability = .poweredOn
            poweredOn(central)
        case .poweredOff:
            availability = .poweredOff
        case .unauthorized:
            availability = .unauthorized
        case .unsupported:
            availability = .unsupported
        default:
            availability = .unknown
        }
        if central.state != .poweredOn {
            isScanning = false
            for id in devices.keys {
                devices[id]?.connection = .disconnected
            }
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let id = peripheral.identifier
        // Advertisements arrive many times a second; refresh each device at most once a second.
        if let last = lastAdvertisementUpdate[id], Date.now.timeIntervalSince(last) < 1, devices[id] != nil {
            return
        }
        lastAdvertisementUpdate[id] = .now
        if peripherals[id] == nil {
            track(peripheral)
        }
        upsert(peripheral, advertisedName: advertisementData[CBAdvertisementDataLocalNameKey] as? String, rssi: RSSI.intValue)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        upsert(peripheral)
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        upsert(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        upsert(peripheral)
        devices[peripheral.identifier]?.batteryLevel = nil
        if devices[peripheral.identifier]?.autoReconnect == true {
            connect(peripheral.identifier)
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BluetoothLEManager: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        let services = peripheral.services ?? []
        devices[peripheral.identifier]?.serviceNames = services.map { service in
            Self.serviceNames[service.uuid.uuidString] ?? service.uuid.uuidString
        }
        for service in services where service.uuid == Self.batteryService {
            peripheral.discoverCharacteristics([Self.batteryLevelCharacteristic], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        for characteristic in service.characteristics ?? [] where characteristic.uuid == Self.batteryLevelCharacteristic {
            peripheral.readValue(for: characteristic)
            if characteristic.properties.contains(.notify) {
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard characteristic.uuid == Self.batteryLevelCharacteristic, let level = characteristic.value?.first else { return }
        devices[peripheral.identifier]?.batteryLevel = min(Int(level), 100)
    }

    func peripheralDidUpdateName(_ peripheral: CBPeripheral) {
        upsert(peripheral)
        if let device = devices[peripheral.identifier], device.isSaved {
            persist(device)
        }
    }
}
