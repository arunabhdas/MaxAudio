import AVFAudio
import Foundation
import Observation

/// One input or output of the current audio route.
struct AudioPort: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let type: AVAudioSession.Port

    init(_ description: AVAudioSessionPortDescription) {
        id = description.uid
        name = description.portName
        type = description.portType
    }

    var isBluetooth: Bool {
        type == .bluetoothA2DP || type == .bluetoothHFP || type == .bluetoothLE
    }

    /// The phone's own speaker or earpiece. Live Listen refuses these because
    /// the microphone would pick the boosted sound straight back up.
    var isBuiltInOutput: Bool {
        type == .builtInSpeaker || type == .builtInReceiver
    }

    var kindLabel: String {
        switch type {
        case .bluetoothA2DP: "Bluetooth"
        case .bluetoothHFP: "Bluetooth Hands-Free"
        case .bluetoothLE: "Bluetooth LE Audio"
        case .builtInSpeaker: "Built-in Speaker"
        case .builtInReceiver: "Earpiece"
        case .builtInMic: "Built-in Microphone"
        case .headphones: "Wired Headphones"
        case .headsetMic: "Headset Microphone"
        case .airPlay: "AirPlay"
        case .carAudio: "CarPlay"
        case .usbAudio: "USB Audio"
        case .HDMI: "HDMI"
        case .lineIn: "Line In"
        case .lineOut: "Line Out"
        default: type.rawValue
        }
    }

    var symbolName: String {
        switch type {
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .headphones: "headphones"
        case .builtInSpeaker: "speaker.wave.2.fill"
        case .builtInReceiver: "iphone"
        case .builtInMic, .headsetMic, .lineIn: "mic.fill"
        case .airPlay: "airplayaudio"
        case .carAudio: "car.fill"
        case .HDMI: "tv"
        default: "cable.connector"
        }
    }
}

struct RouteEvent: Identifiable, Hashable, Sendable {
    let id = UUID()
    let date: Date
    let reason: String
    let outputSummary: String
}

/// Owns the shared `AVAudioSession`: configures it for whatever the app is
/// doing and publishes the live route for the UI.
@MainActor
@Observable
final class AudioSessionController {
    enum Mode: Sendable {
        /// Nothing is playing. The session is configured but not active, so
        /// other apps' audio is left alone.
        case idle
        case liveListen
        case playback
    }

    private(set) var outputs: [AudioPort] = []
    private(set) var inputs: [AudioPort] = []
    private(set) var availableInputs: [AudioPort] = []
    private(set) var history: [RouteEvent] = []
    private(set) var sampleRate: Double = 0
    private(set) var outputLatency: TimeInterval = 0
    private(set) var mode: Mode = .idle

    @ObservationIgnored private let observers = NotificationObserver()
    @ObservationIgnored private var session: AVAudioSession { .sharedInstance() }

    private static let historyLimit = 50

    init() {
        observers.observe(AVAudioSession.routeChangeNotification, extract: { notification in
            (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
        }, handler: { [weak self] reason in
            self?.routeDidChange(reason)
        })
        observers.observe(AVAudioSession.mediaServicesWereResetNotification) { [weak self] in
            guard let self else { return }
            try? self.configure(self.mode)
            self.refresh()
        }
    }

    /// True when sound is going somewhere private (headphones, hearing aids,
    /// a speaker in another room) rather than the phone's own speaker.
    var hasPrivateOutput: Bool {
        !outputs.isEmpty && !outputs.contains(where: \.isBuiltInOutput)
    }

    var primaryOutputName: String {
        outputs.first?.name ?? "No Output"
    }

    var selectedInputID: String? {
        inputs.first?.id
    }

    func configure(_ mode: Mode) throws {
        switch mode {
        case .idle, .liveListen:
            // A2DP only: allowing the hands-free profile would drop Bluetooth
            // headphones to phone-call quality the moment the mic opens.
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothA2DP, .allowAirPlay])
        case .playback:
            try session.setCategory(.playback, mode: .default, options: [])
        }
        self.mode = mode
        refresh()
    }

    /// Activation can block for a noticeable time while a Bluetooth route
    /// comes up, so it runs off the main actor.
    func activate() async throws {
        try await Self.setActive(true)
        refresh()
    }

    func deactivate() async {
        try? await Self.setActive(false)
        refresh()
    }

    private nonisolated static func setActive(_ active: Bool) async throws {
        try await Task.detached(priority: .userInitiated) {
            try AVAudioSession.sharedInstance().setActive(active, options: active ? [] : [.notifyOthersOnDeactivation])
        }.value
    }

    func selectInput(id: String) throws {
        guard let port = session.availableInputs?.first(where: { $0.uid == id }) else { return }
        try session.setPreferredInput(port)
        refresh()
    }

    func refresh() {
        let route = session.currentRoute
        outputs = route.outputs.map(AudioPort.init)
        inputs = route.inputs.map(AudioPort.init)
        availableInputs = (session.availableInputs ?? []).map(AudioPort.init)
        sampleRate = session.sampleRate
        outputLatency = session.outputLatency
    }

    private func routeDidChange(_ reason: AVAudioSession.RouteChangeReason?) {
        refresh()
        // Category changes are our own doing, not something the user needs to see.
        guard reason != .categoryChange else { return }
        let summary = outputs.isEmpty ? "No output" : outputs.map(\.name).joined(separator: ", ")
        history.insert(RouteEvent(date: .now, reason: Self.describe(reason), outputSummary: summary), at: 0)
        if history.count > Self.historyLimit {
            history.removeLast(history.count - Self.historyLimit)
        }
    }

    private static func describe(_ reason: AVAudioSession.RouteChangeReason?) -> String {
        switch reason {
        case .newDeviceAvailable: "Device connected"
        case .oldDeviceUnavailable: "Device disconnected"
        case .override: "Output overridden"
        case .wakeFromSleep: "Woke from sleep"
        case .noSuitableRouteForCategory: "No suitable route"
        case .routeConfigurationChange: "Route configuration changed"
        case .categoryChange: "Audio mode changed"
        default: "Route changed"
        }
    }
}
