import AVFoundation
import MediaToolbox

/// Runs the Rust DSP core on an `AVPlayer`'s audio through an
/// `MTAudioProcessingTap`, which keeps video in sync for free.
final class AudioTapContext: @unchecked Sendable {
    private let lock = NSLock()
    private var settings: BoostSettings
    /// Written under `lock` by prepare/unprepare, which MediaToolbox never
    /// runs concurrently with `process`. The audio thread reads it lock-free.
    private var processor: DSPProcessor?

    /// Matches the limiter look-ahead used for export, so playback sounds
    /// exactly like the saved copy.
    static let lookaheadMS: Float = 5

    init(settings: BoostSettings) {
        self.settings = settings
    }

    func update(_ settings: BoostSettings) {
        lock.withLock {
            self.settings = settings
            processor?.apply(settings)
        }
    }

    func readMeters() -> MeterReading {
        lock.withLock { processor?.readMeters() ?? .silent }
    }

    /// Builds an audio mix that routes `track` through this context.
    func makeAudioMix(for track: AVAssetTrack) -> AVAudioMix? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(self).toOpaque(),
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { tap in
                Unmanaged<AudioTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, processingFormat in
                AudioTapContext.from(tap).prepare(processingFormat.pointee)
            },
            unprepare: { tap in
                AudioTapContext.from(tap).unprepare()
            },
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
                guard status == noErr else { return }
                AudioTapContext.from(tap).processor?.process(bufferListInOut, frameCount: numberFramesOut.pointee)
            }
        )

        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else {
            // The init callback never ran, so nothing will balance the retain above.
            Unmanaged.passUnretained(self).release()
            return nil
        }

        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    private static func from(_ tap: MTAudioProcessingTap) -> AudioTapContext {
        Unmanaged<AudioTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }

    private func prepare(_ format: AudioStreamBasicDescription) {
        let isFloat = format.mFormatID == kAudioFormatLinearPCM
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mBitsPerChannel == 32
        lock.withLock {
            // Anything other than 32-bit float is passed through untouched.
            guard isFloat, format.mSampleRate > 0, format.mChannelsPerFrame > 0 else {
                processor = nil
                return
            }
            let processor = DSPProcessor(
                sampleRate: format.mSampleRate,
                channelCount: Int(format.mChannelsPerFrame),
                lookaheadMS: Self.lookaheadMS
            )
            processor.apply(settings)
            self.processor = processor
        }
    }

    private func unprepare() {
        lock.withLock { processor = nil }
    }
}
