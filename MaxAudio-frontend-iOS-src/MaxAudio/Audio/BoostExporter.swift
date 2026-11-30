import AVFoundation
import CoreMedia
import Foundation

enum ExportAudioFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case aac
    case lossless

    var id: String { rawValue }

    var title: String {
        switch self {
        case .aac: "AAC"
        case .lossless: "Lossless (ALAC)"
        }
    }
}

enum BoostExportError: LocalizedError {
    case noAudioTrack
    case cannotRead(String)
    case cannotWrite(String)

    var errorDescription: String? {
        switch self {
        case .noAudioTrack: "This file has no audio track to boost."
        case .cannotRead(let detail): "The file couldn't be read: \(detail)"
        case .cannotWrite(let detail): "The boosted copy couldn't be written: \(detail)"
        }
    }
}

struct BoostExportResult: Sendable {
    let url: URL
    let hasVideo: Bool
}

/// Writes a copy of a media file with its audio run through the DSP core.
/// Video is copied sample-for-sample without re-encoding.
enum BoostExporter {
    private typealias SampleBuffer = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>

    /// Exports `source` into `directory`. The audio track is decoded, boosted
    /// and re-encoded; lossless output applies to audio-only files, while
    /// files with video always get AAC so they stay widely playable.
    static func export(
        source: URL,
        settings: BoostSettings,
        audioFormat: ExportAudioFormat,
        directory: URL,
        baseName: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> BoostExportResult {
        let asset = AVURLAsset(url: source)
        guard let audioTrack = try await asset.loadTracks(withMediaType: .audio).first else {
            throw BoostExportError.noAudioTrack
        }
        let videoTrack = try await asset.loadTracks(withMediaType: .video).first
        let duration = try await asset.load(.duration)
        guard let sourceFormat = try await audioTrack.load(.formatDescriptions).first?.audioStreamBasicDescription else {
            throw BoostExportError.noAudioTrack
        }

        let hasVideo = videoTrack != nil
        let useLossless = audioFormat == .lossless && !hasVideo
        let channels = min(max(Int(sourceFormat.mChannelsPerFrame), 1), 2)
        // AAC is encoded at a standard rate so every source rate gets a valid bitrate.
        let sampleRate: Double = useLossless
            ? (sourceFormat.mSampleRate > 0 ? sourceFormat.mSampleRate : 44_100)
            : (sourceFormat.mSampleRate >= 48_000 ? 48_000 : 44_100)

        // Reader: decode audio to interleaved float; pass video through untouched.
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw BoostExportError.cannotRead(error.localizedDescription)
        }
        let audioOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
        ])
        guard reader.canAdd(audioOutput) else {
            throw BoostExportError.cannotRead("the audio track can't be decoded")
        }
        let audioProvider = reader.outputProvider(for: audioOutput)

        let videoProvider: AVAssetReaderOutput.Provider<SampleBuffer>?
        if let videoTrack {
            let output = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
            guard reader.canAdd(output) else {
                throw BoostExportError.cannotRead("the video track can't be copied")
            }
            videoProvider = reader.outputProvider(for: output)
        } else {
            videoProvider = nil
        }

        // Writer.
        let sourceExtension = source.pathExtension.lowercased()
        let (fileType, fileExtension): (AVFileType, String) = if !hasVideo {
            (.m4a, "m4a")
        } else if ["mp4", "m4v"].contains(sourceExtension) {
            (.mp4, "mp4")
        } else {
            (.mov, "mov")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: "\(baseName).\(fileExtension)")
        try? FileManager.default.removeItem(at: destination)

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: destination, fileType: fileType)
        } catch {
            throw BoostExportError.cannotWrite(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        let audioSettings: [String: Any] = useLossless
            ? [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitDepthHintKey: 24,
            ]
            : [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: channels == 1 ? 128_000 : 256_000,
            ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        guard writer.canAdd(audioInput) else {
            throw BoostExportError.cannotWrite("the audio format isn't supported")
        }
        let audioReceiver = writer.inputReceiver(for: audioInput)

        let videoReceiver: AVAssetWriterInput.SampleBufferReceiver?
        if let videoTrack {
            let hint = try await videoTrack.load(.formatDescriptions).first
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: hint)
            input.transform = try await videoTrack.load(.preferredTransform)
            guard writer.canAdd(input) else {
                throw BoostExportError.cannotWrite("the video format can't be copied into this container")
            }
            videoReceiver = writer.inputReceiver(for: input)
        } else {
            videoReceiver = nil
        }

        do {
            try reader.start()
        } catch {
            throw BoostExportError.cannotRead(error.localizedDescription)
        }
        do {
            try writer.start()
        } catch {
            reader.cancelReading()
            throw BoostExportError.cannotWrite(error.localizedDescription)
        }
        writer.startSession(atSourceTime: .zero)

        let processor = DSPProcessor(sampleRate: sampleRate, channelCount: channels, lookaheadMS: AudioTapContext.lookaheadMS)
        processor.apply(settings)
        var audioPump = try AudioPump(
            processor: processor,
            sampleRate: sampleRate,
            channels: channels,
            totalSeconds: duration.isNumeric && duration.seconds > 0 ? duration.seconds : 0,
            progress: progress
        )

        do {
            // Audio and video are pumped concurrently; the writer interleaves them.
            async let videoDone: Void = Self.copy(from: videoProvider, to: videoReceiver)

            while let buffer = try await audioProvider.next() {
                try Task.checkCancellation()
                if let boosted = try audioPump.process(buffer) {
                    try await audioReceiver.append(boosted)
                }
            }
            if let tail = try audioPump.flush() {
                try await audioReceiver.append(tail)
            }
            audioReceiver.finish()
            try await videoDone

            try Task.checkCancellation()
            await writer.finishWriting()
            guard writer.status == .completed else {
                throw BoostExportError.cannotWrite(writer.error?.localizedDescription ?? "unknown error")
            }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        progress(1)
        return BoostExportResult(url: destination, hasVideo: hasVideo)
    }

    /// Copies compressed video samples straight from the reader to the writer.
    private static func copy(
        from provider: sending AVAssetReaderOutput.Provider<SampleBuffer>?,
        to receiver: sending AVAssetWriterInput.SampleBufferReceiver?
    ) async throws {
        guard let provider, let receiver else { return }
        while let buffer = try await provider.next() {
            try Task.checkCancellation()
            try await receiver.append(buffer)
        }
        receiver.finish()
    }
}

/// Runs decoded audio through the DSP core and repackages it for the writer.
private struct AudioPump {
    private typealias SampleBuffer = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>

    private let processor: DSPProcessor
    private let sampleRate: Double
    private let channels: Int
    private let totalSeconds: Double
    private let progress: @Sendable (Double) -> Void
    private let format: CMAudioFormatDescription

    private var scratch: [Float] = []
    /// The limiter delays audio by its look-ahead. Dropping that many frames
    /// from the front and flushing the same number at the end keeps the
    /// boosted track exactly aligned with the original (and with any video).
    private var framesToDrop: Int
    private var framesEmitted: Int64 = 0
    private var startTime: CMTime?

    private var bytesPerFrame: Int { channels * MemoryLayout<Float>.size }

    init(
        processor: DSPProcessor,
        sampleRate: Double,
        channels: Int,
        totalSeconds: Double,
        progress: @escaping @Sendable (Double) -> Void
    ) throws {
        self.processor = processor
        self.sampleRate = sampleRate
        self.channels = channels
        self.totalSeconds = totalSeconds
        self.progress = progress
        framesToDrop = processor.latencyFrames

        let bytesPerFrame = UInt32(channels * MemoryLayout<Float>.size)
        let description = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        do {
            format = try CMAudioFormatDescription(audioStreamBasicDescription: description)
        } catch {
            throw BoostExportError.cannotWrite("the audio format couldn't be described")
        }
    }

    /// Boosts one decoded buffer. Returns nil when the whole buffer falls
    /// inside the leading latency that is being dropped.
    fileprivate mutating func process(_ buffer: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>) throws -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        guard let audio = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(buffer) else {
            throw BoostExportError.cannotRead("an audio buffer had no data")
        }
        let frames = audio.sampleCount
        guard frames > 0 else { return nil }
        if startTime == nil {
            let time = audio.presentationTimeStamp
            startTime = time.isNumeric ? time : .zero
        }

        reserve(frames)
        let channels = channels
        let byteCount = frames * bytesPerFrame
        do {
            try scratch.withUnsafeMutableBytes { bytes in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(byteCount), mData: bytes.baseAddress)
                )
                try audio.copyPCMData(fromRange: 0..<frames, into: &list)
            }
        } catch {
            throw BoostExportError.cannotRead("an audio buffer couldn't be copied")
        }
        return try emit(frames: frames)
    }

    /// Pushes silence through to flush the frames still inside the limiter's delay line.
    fileprivate mutating func flush() throws -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        let frames = processor.latencyFrames
        guard frames > 0 else { return nil }
        reserve(frames)
        for index in 0..<(frames * channels) {
            scratch[index] = 0
        }
        return try emit(frames: frames)
    }

    private mutating func reserve(_ frames: Int) {
        if scratch.count < frames * channels {
            scratch = [Float](repeating: 0, count: frames * channels)
        }
    }

    /// Processes the first `frames` frames of `scratch` and wraps what should be written.
    private mutating func emit(frames: Int) throws -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        let channels = channels
        scratch.withUnsafeMutableBufferPointer { samples in
            if let base = samples.baseAddress {
                processor.processInterleaved(base, channelCount: channels, frameCount: frames)
            }
        }
        let dropped = min(framesToDrop, frames)
        framesToDrop -= dropped
        let emitted = frames - dropped
        guard emitted > 0 else { return nil }

        let data = scratch.withUnsafeBytes { bytes in
            Data(bytes[(dropped * bytesPerFrame)..<(frames * bytesPerFrame)])
        }
        let offset = CMTime(value: framesEmitted, timescale: CMTimeScale(sampleRate.rounded()))
        let boosted = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(
            audioDataBuffer: CMReadOnlyDataBlockBuffer(data),
            formatDescription: format,
            sampleCount: emitted,
            presentationTimeStamp: CMTimeAdd(startTime ?? .zero, offset)
        )

        framesEmitted += Int64(emitted)
        if totalSeconds > 0 {
            progress(min(Double(framesEmitted) / sampleRate / totalSeconds, 0.99))
        }
        return CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(boosted)
    }
}
