import Foundation

/// Everything the DSP core can be asked to do to a signal.
struct BoostSettings: Codable, Hashable, Sendable {
    static let gainRange: ClosedRange<Double> = 0...48
    static let eqRange: ClosedRange<Double> = -12...12
    static let rumbleCutoffHz: Float = 120

    /// Boost in dB.
    var gainDB: Double = 0
    /// Low shelf at 150 Hz.
    var lowDB: Double = 0
    /// Presence peak at 2.5 kHz, where speech intelligibility lives.
    var midDB: Double = 0
    /// High shelf at 6 kHz.
    var highDB: Double = 0
    /// High-pass filter that removes handling noise, wind and hum.
    var reduceRumble = false
    /// Limiter ceiling in dBFS.
    var ceilingDB: Double = -1
    var isBypassed = false

    var isEqualizerFlat: Bool {
        lowDB == 0 && midDB == 0 && highDB == 0
    }
}

struct EqualizerPreset: Identifiable, Hashable, Sendable {
    let name: String
    let lowDB: Double
    let midDB: Double
    let highDB: Double

    var id: String { name }

    static let all: [EqualizerPreset] = [
        EqualizerPreset(name: "Flat", lowDB: 0, midDB: 0, highDB: 0),
        EqualizerPreset(name: "Voice Clarity", lowDB: -4, midDB: 6, highDB: 3),
        EqualizerPreset(name: "Bass Boost", lowDB: 8, midDB: 0, highDB: 0),
        EqualizerPreset(name: "Treble Boost", lowDB: 0, midDB: 2, highDB: 8),
    ]
}

extension BoostSettings {
    mutating func apply(_ preset: EqualizerPreset) {
        lowDB = preset.lowDB
        midDB = preset.midDB
        highDB = preset.highDB
    }

    var matchingPreset: EqualizerPreset? {
        EqualizerPreset.all.first { $0.lowDB == lowDB && $0.midDB == midDB && $0.highDB == highDB }
    }
}
