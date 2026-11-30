import AppIntents
import Foundation

/// Connects the intents below to the running app.
///
/// The intents are compiled into both the app and the widget extension, but
/// the system always runs audio-recording and Live Activity intents inside the
/// app's process. The app installs `setActive` at launch; the extension never does.
@MainActor
enum LiveListenBridge {
    static var setActive: (@MainActor (Bool) async throws -> Void)?

    static func run(_ active: Bool) async throws {
        #if MAXAUDIO_APP
        // The app may have been launched in the background just for this intent.
        AppModel.shared.bootstrap()
        #endif
        guard let setActive else { throw LiveListenIntentError.appNotRunning }
        try await setActive(active)
    }
}

enum LiveListenIntentError: Error, CustomLocalizedStringResourceConvertible {
    case appNotRunning

    var localizedStringResource: LocalizedStringResource {
        "Open MaxAudio to use Live Listen."
    }
}

/// Backs the Control Center / Lock Screen / Action Button toggle.
struct ToggleLiveListenIntent: SetValueIntent, AudioRecordingIntent {
    static let title: LocalizedStringResource = "Toggle Live Listen"
    static let description = IntentDescription("Turns MaxAudio Live Listen on or off.")

    @Parameter(title: "Live Listen")
    var value: Bool

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        try await LiveListenBridge.run(value)
        return .result()
    }
}

struct StartLiveListenIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Start Live Listen"
    static let description = IntentDescription("Sends sound from the microphone to your headphones with MaxAudio boost.")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        try await LiveListenBridge.run(true)
        return .result()
    }
}

struct StopLiveListenIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Live Listen"
    static let description = IntentDescription("Stops MaxAudio Live Listen.")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        try await LiveListenBridge.run(false)
        return .result()
    }
}
