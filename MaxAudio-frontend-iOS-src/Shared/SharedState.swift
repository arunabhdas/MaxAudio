import Foundation

/// State shared between the app and its widget extension through the app group.
enum SharedState {
    static let appGroup = "group.com.offsideai.maxaudio"
    static let liveListenControlKind = "com.offsideai.maxaudio.control.livelisten"

    private static let liveListenActiveKey = "liveListenActive"

    private static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroup) ?? .standard
    }

    /// Whether MaxAudio's Live Listen is currently running. Written by the app,
    /// read by the Control Center control.
    static var isLiveListenActive: Bool {
        get { defaults.bool(forKey: liveListenActiveKey) }
        set { defaults.set(newValue, forKey: liveListenActiveKey) }
    }
}

/// Formats a decibel value the way it is shown everywhere in the UI, e.g. "+24 dB".
func formatDecibels(_ value: Double) -> String {
    let rounded = Int(value.rounded())
    return rounded > 0 ? "+\(rounded) dB" : "\(rounded) dB"
}
