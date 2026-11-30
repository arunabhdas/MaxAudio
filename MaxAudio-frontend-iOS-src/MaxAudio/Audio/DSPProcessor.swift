import AVFAudio
import MaxAudioDSP

struct MeterReading: Sendable, Equatable {
    /// Largest absolute input sample since the previous reading (1.0 = full scale).
    var inputPeak: Float = 0
    /// Largest absolute output sample since the previous reading.
    var outputPeak: Float = 0
    /// Deepest limiter gain reduction since the previous reading, in dB.
    var gainReductionDB: Float = 0

    static let silent = MeterReading()

    /// Output level in dBFS, floored at -60.
    var outputDBFS: Float {
        outputPeak > 0.001 ? 20 * log10(outputPeak) : -60
    }
}

/// Swift wrapper around the Rust DSP core.
///
/// `process` may be called from one real-time audio thread while any other
/// thread calls `apply` or `readMeters`; the core synchronises through atomics.
final class DSPProcessor: @unchecked Sendable {
    static let maxChannels = 8

    private let handle: OpaquePointer
    let sampleRate: Double
    let channelCount: Int

    init(sampleRate: Double, channelCount: Int, lookaheadMS: Float) {
        let channels = min(max(channelCount, 1), Self.maxChannels)
        self.sampleRate = sampleRate
        self.channelCount = channels
        handle = ma_dsp_create(sampleRate, UInt32(channels), lookaheadMS)
    }

    deinit {
        ma_dsp_destroy(handle)
    }

    var latencyFrames: Int {
        Int(ma_dsp_latency_frames(handle))
    }

    func apply(_ settings: BoostSettings) {
        ma_dsp_set_gain_db(handle, Float(settings.gainDB))
        ma_dsp_set_eq_db(handle, Float(settings.lowDB), Float(settings.midDB), Float(settings.highDB))
        ma_dsp_set_highpass_hz(handle, settings.reduceRumble ? BoostSettings.rumbleCutoffHz : 0)
        ma_dsp_set_ceiling_db(handle, Float(settings.ceilingDB))
        ma_dsp_set_bypass(handle, settings.isBypassed)
    }

    /// Returns the peaks accumulated since the previous call and resets them.
    func readMeters() -> MeterReading {
        var meters = MaMeters()
        ma_dsp_read_meters(handle, &meters)
        return MeterReading(
            inputPeak: meters.input_peak,
            outputPeak: meters.output_peak,
            gainReductionDB: meters.gain_reduction_db
        )
    }

    /// Clears filter and limiter memory. Must not overlap a `process` call.
    func reset() {
        ma_dsp_reset(handle)
    }

    /// Processes float audio in place. Real-time safe: no locks, no heap allocation.
    func process(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard frameCount > 0, !buffers.isEmpty else { return }
        let sampleSize = MemoryLayout<Float>.size

        if buffers.count == 1, buffers[0].mNumberChannels > 1 {
            let channels = Int(buffers[0].mNumberChannels)
            guard let data = buffers[0].mData else { return }
            let frames = min(frameCount, Int(buffers[0].mDataByteSize) / (sampleSize * channels))
            ma_dsp_process_interleaved(handle, data.assumingMemoryBound(to: Float.self), UInt32(channels), UInt32(frames))
            return
        }

        withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Float>?.self, capacity: Self.maxChannels) { pointers in
            var count = 0
            var frames = frameCount
            for buffer in buffers where count < Self.maxChannels {
                guard let data = buffer.mData else { return }
                pointers[count] = data.assumingMemoryBound(to: Float.self)
                frames = min(frames, Int(buffer.mDataByteSize) / sampleSize)
                count += 1
            }
            ma_dsp_process_planar(handle, UnsafePointer(pointers.baseAddress), UInt32(count), UInt32(frames))
        }
    }

    /// Processes interleaved float audio in place.
    func processInterleaved(_ samples: UnsafeMutablePointer<Float>, channelCount: Int, frameCount: Int) {
        guard channelCount > 0, frameCount > 0 else { return }
        ma_dsp_process_interleaved(handle, samples, UInt32(channelCount), UInt32(frameCount))
    }
}
