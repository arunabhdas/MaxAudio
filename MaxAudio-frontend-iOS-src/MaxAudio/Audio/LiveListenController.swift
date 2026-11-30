import ActivityKit
import AVFAudio
import Foundation
import Observation
import WidgetKit

enum LiveListenError: LocalizedError {
    case microphoneDenied
    case needsHeadphones
    case noMicrophone
    case engineFailed(String)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            "Microphone access is off. Allow it for MaxAudio in Settings to use Live Listen."
        case .needsHeadphones:
            "Connect headphones first. Live Listen through the built-in speaker would feed back into the microphone."
        case .noMicrophone:
            "No microphone is available right now."
        case .engineFailed(let detail):
            "Live Listen couldn't start: \(detail)"
        }
    }
}

/// MaxAudio's own Live Listen: microphone -> Rust DSP core -> headphones.
@MainActor
@Observable
final class LiveListenController {
    enum State: Sendable {
        case stopped
        case starting
        case running
        /// Another app (a phone call, Siri) took the audio session.
        case interrupted
    }

    private(set) var state: State = .stopped
    private(set) var lastError: String?
    private(set) var meters = MeterReading.silent

    var settings: BoostSettings {
        didSet {
            guard settings != oldValue else { return }
            boostControl?.settings = settings
            Self.save(settings)
            if settings.gainDB != oldValue.gainDB {
                updateActivity()
            }
        }
    }

    /// Called just before the microphone opens, so playback can pause.
    @ObservationIgnored var onWillStart: (@MainActor () -> Void)?

    @ObservationIgnored private let session: AudioSessionController
    @ObservationIgnored private let observers = NotificationObserver()
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var boostControl: BoostControl?
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var activity: Activity<LiveListenActivityAttributes>?
    @ObservationIgnored private var isRebuilding = false

    private static let settingsKey = "liveListen.settings"
    /// Short look-ahead keeps added latency low; Bluetooth dominates anyway.
    private static let lookaheadMS: Float = 2

    var isActive: Bool { state != .stopped }

    init(session: AudioSessionController) {
        self.session = session
        settings = Self.loadSettings()
        observeSystemEvents()
    }

    /// Clears anything a previous run left behind (for example after a crash).
    func cleanUpStaleState() {
        publishSharedState(false)
        for activity in Activity<LiveListenActivityAttributes>.activities {
            Self.end(activity)
        }
    }

    func toggle() async {
        if isActive {
            await stop()
        } else {
            try? await start()
        }
    }

    /// Starts Live Listen. Throws (and records `lastError`) if it cannot.
    func start() async throws {
        guard state == .stopped else { return }
        state = .starting
        lastError = nil
        do {
            guard await AVAudioApplication.requestRecordPermission() else {
                throw LiveListenError.microphoneDenied
            }
            onWillStart?()
            try session.configure(.liveListen)
            try await session.activate()
            guard session.hasPrivateOutput else {
                throw LiveListenError.needsHeadphones
            }
            try await startEngine()
            state = .running
            publishSharedState(true)
            startActivity()
            startMetering()
        } catch {
            await tearDown()
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw error
        }
    }

    func stop() async {
        guard state != .stopped else { return }
        await tearDown()
    }

    // MARK: - Engine

    private func startEngine() async throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw LiveListenError.noMicrophone
        }

        let node = try await BoostAudioUnit.makeNode()
        let control = BoostControl(settings: settings, lookaheadMS: Self.lookaheadMS)
        let isBoostUnit = node.withAUAudioUnit { unit in
            guard let boost = (copy unit) as? BoostAudioUnit else { return false }
            boost.control = control
            return true
        }
        guard isBoostUnit else {
            throw LiveListenError.engineFailed("the boost processor is unavailable")
        }

        engine.attach(node)
        do {
            try engine.connectNode(input, to: node, format: format)
            try engine.connectNode(node, to: engine.mainMixerNode, format: format)
            engine.prepare()
            try engine.start()
        } catch {
            throw LiveListenError.engineFailed(error.localizedDescription)
        }
        self.engine = engine
        boostControl = control
    }

    private func stopEngine() {
        engine?.stop()
        engine = nil
        boostControl = nil
    }

    /// The hardware format changed under us (a different headset connected,
    /// the sample rate switched). The graph has to be rebuilt for the new format.
    private func rebuildEngine() async {
        guard state == .running, !isRebuilding else { return }
        isRebuilding = true
        defer { isRebuilding = false }
        stopEngine()
        session.refresh()
        guard session.hasPrivateOutput else {
            await fail(with: LiveListenError.needsHeadphones)
            return
        }
        do {
            try await startEngine()
        } catch {
            await fail(with: error)
        }
    }

    private func fail(with error: Error) async {
        await tearDown()
        lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func tearDown() async {
        meterTask?.cancel()
        meterTask = nil
        stopEngine()
        state = .stopped
        meters = .silent
        publishSharedState(false)
        endActivity()
        await session.deactivate()
        try? session.configure(.idle)
    }

    // MARK: - System events

    private func observeSystemEvents() {
        // The system took the session away (a phone call, Siri, another app).
        observers.observe(AVAudioSession.didBecomeInactiveNotification, extract: { notification in
            let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            return context?.source == .system
        }, handler: { [weak self] bySystem in
            guard bySystem else { return }
            self?.handleInterruptionBegan()
        })

        // The system says whether picking up where we left off is appropriate.
        observers.observe(AVAudioSession.resumptionRecommendationNotification, extract: { notification in
            let context = notification.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
            return context?.recommendation == .shouldResume
        }, handler: { [weak self] shouldResume in
            self?.handleInterruptionEnded(shouldResume: shouldResume)
        })

        observers.observe(AVAudioSession.routeChangeNotification) { [weak self] in
            self?.handleRouteChange()
        }

        observers.observe(.AVAudioEngineConfigurationChange) { [weak self] in
            guard let self else { return }
            Task { await self.rebuildEngine() }
        }

        observers.observe(AVAudioSession.mediaServicesWereResetNotification) { [weak self] in
            guard let self else { return }
            Task { await self.rebuildEngine() }
        }
    }

    private func handleInterruptionBegan() {
        guard state == .running else { return }
        engine?.pause()
        state = .interrupted
    }

    private func handleInterruptionEnded(shouldResume: Bool) {
        guard state == .interrupted else { return }
        if shouldResume {
            Task { await resumeAfterInterruption() }
        } else {
            Task { await stop() }
        }
    }

    private func resumeAfterInterruption() async {
        do {
            try await session.activate()
            guard session.hasPrivateOutput else { throw LiveListenError.needsHeadphones }
            stopEngine()
            try await startEngine()
            state = .running
        } catch {
            await fail(with: error)
        }
    }

    private func handleRouteChange() {
        guard state == .running else { return }
        session.refresh()
        if !session.hasPrivateOutput {
            // Headphones went away: stop before the speaker starts howling.
            Task { await fail(with: LiveListenError.needsHeadphones) }
        } else {
            updateActivity()
        }
    }

    // MARK: - Metering

    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, !Task.isCancelled else { return }
                self.meters = self.boostControl?.readMeters() ?? .silent
            }
        }
    }

    // MARK: - Control Center and Live Activity

    private func publishSharedState(_ active: Bool) {
        SharedState.isLiveListenActive = active
        ControlCenter.shared.reloadControls(ofKind: SharedState.liveListenControlKind)
    }

    private var activityState: LiveListenActivityAttributes.ContentState {
        .init(gainDB: settings.gainDB, outputName: session.primaryOutputName)
    }

    private func startActivity() {
        guard activity == nil, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        activity = try? Activity.request(
            attributes: LiveListenActivityAttributes(),
            content: .init(state: activityState, staleDate: nil)
        )
    }

    private func updateActivity() {
        guard let activity else { return }
        let content = ActivityContent(state: activityState, staleDate: nil)
        // ActivityKit's methods are safe to call from any context, but
        // `Activity` is not declared Sendable.
        nonisolated(unsafe) let target = activity
        Task { await target.update(content) }
    }

    private func endActivity() {
        guard let activity else { return }
        self.activity = nil
        Self.end(activity)
    }

    private static func end(_ activity: Activity<LiveListenActivityAttributes>) {
        nonisolated(unsafe) let target = activity
        Task { await target.end(nil, dismissalPolicy: .immediate) }
    }

    // MARK: - Persistence

    private static func loadSettings() -> BoostSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
              let settings = try? JSONDecoder().decode(BoostSettings.self, from: data)
        else {
            return BoostSettings(gainDB: 12, reduceRumble: true)
        }
        return settings
    }

    private static func save(_ settings: BoostSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: settingsKey)
    }
}
