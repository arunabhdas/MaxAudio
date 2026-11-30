import AVFoundation
import Foundation
import Testing
@testable import MaxAudio

// MARK: - Helpers

private func decibels(_ linear: Double) -> Double {
    20 * log10(max(linear, 1e-12))
}

/// Writes a stereo sine-wave WAV file and returns its URL.
private func makeSineFile(
    in directory: URL,
    name: String = "tone.wav",
    amplitude: Float,
    seconds: Double = 1,
    sampleRate: Double = 44_100
) throws -> URL {
    let url = directory.appending(path: name)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
    let frames = AVAudioFrameCount(seconds * sampleRate)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    let channels = try #require(buffer.floatChannelData)
    for frame in 0..<Int(frames) {
        let sample = sin(2 * Float.pi * 440 * Float(frame) / Float(sampleRate)) * amplitude
        channels[0][frame] = sample
        channels[1][frame] = sample
    }
    let file = try AVAudioFile(forWriting: url, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 24,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ])
    try file.write(from: buffer)
    return url
}

/// Reads a whole audio file and returns its length and the RMS / peak of the
/// middle half (which skips encoder ramp-up at the edges).
private func measure(_ url: URL) throws -> (frames: Int, sampleRate: Double, rms: Double, peak: Double) {
    let file = try AVAudioFile(forReading: url)
    let frames = AVAudioFrameCount(file.length)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
    try file.read(into: buffer)
    let data = try #require(buffer.floatChannelData)[0]
    let count = Int(buffer.frameLength)
    var sum = 0.0
    var peak = 0.0
    let range = (count / 4)..<(count * 3 / 4)
    for index in range {
        let value = Double(data[index])
        sum += value * value
        peak = max(peak, abs(value))
    }
    return (count, file.processingFormat.sampleRate, (sum / Double(range.count)).squareRoot(), peak)
}

private func makeTemporaryDirectory() throws -> URL {
    let url = URL.temporaryDirectory.appending(path: "MaxAudioTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Decodes the first audio channel of any media file to float samples.
private func decodeAudio(_ url: URL) async throws -> (samples: [Float], sampleRate: Double) {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
        AVSampleRateKey: 44_100,
        AVNumberOfChannelsKey: 1,
    ])
    let provider = reader.outputProvider(for: output)
    try reader.start()
    var samples: [Float] = []
    while let buffer = try await provider.next() {
        let audio = try #require(CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(buffer))
        let frames = audio.sampleCount
        var chunk = [Float](repeating: 0, count: frames)
        try chunk.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
            )
            try audio.copyPCMData(fromRange: 0..<frames, into: &list)
        }
        samples.append(contentsOf: chunk)
    }
    return (samples, 44_100)
}

private func middleRMS(_ samples: [Float]) -> Double {
    let range = (samples.count / 4)..<(samples.count * 3 / 4)
    let sum = samples[range].reduce(0.0) { $0 + Double($1) * Double($1) }
    return (sum / Double(range.count)).squareRoot()
}

/// Writes a short H.264 + AAC movie: a 64x64 picture at 10 fps and a quiet sine tone.
private func makeMovieFile(in directory: URL, seconds: Double = 1) async throws -> URL {
    let url = directory.appending(path: "clip.mov")
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: 64,
        AVVideoHeightKey: 64,
    ])
    let videoReceiver = writer.inputPixelBufferReceiver(for: videoInput, pixelBufferAttributes: nil)
    let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 44_100,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: 128_000,
    ])
    let audioReceiver = writer.inputReceiver(for: audioInput)
    try writer.start()
    writer.startSession(atSourceTime: .zero)

    async let videoDone: Void = {
        for frame in 0..<Int(seconds * 10) {
            var created: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &created)
            guard let pixels = created else { break }
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(frame * 20 % 255), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            try await videoReceiver.append(CVReadOnlyPixelBuffer(unsafeBuffer: pixels), with: CMTime(value: CMTimeValue(frame), timescale: 10))
        }
        videoReceiver.finish()
    }()

    let frames = Int(seconds * 44_100)
    var samples = [Float](repeating: 0, count: frames * 2)
    for frame in 0..<frames {
        let value = sin(2 * Float.pi * 440 * Float(frame) / 44_100) * 0.01
        samples[frame * 2] = value
        samples[frame * 2 + 1] = value
    }
    let format = try CMAudioFormatDescription(audioStreamBasicDescription: AudioStreamBasicDescription(
        mSampleRate: 44_100,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 8,
        mFramesPerPacket: 1,
        mBytesPerFrame: 8,
        mChannelsPerFrame: 2,
        mBitsPerChannel: 32,
        mReserved: 0
    ))
    let audio = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(
        audioDataBuffer: CMReadOnlyDataBlockBuffer(samples.withUnsafeBytes { Data($0) }),
        formatDescription: format,
        sampleCount: frames,
        presentationTimeStamp: .zero
    )
    try await audioReceiver.append(CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(audio))
    audioReceiver.finish()
    try await videoDone

    await writer.finishWriting()
    try #require(writer.status == .completed)
    return url
}

// MARK: - DSP wrapper

struct DSPProcessorTests {
    @Test func boostsPlanarAudioThroughAnAudioBufferList() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = 48_000
        let channels = try #require(buffer.floatChannelData)
        for frame in 0..<48_000 {
            let sample = sin(2 * Float.pi * 440 * Float(frame) / 48_000) * 0.001
            channels[0][frame] = sample
            channels[1][frame] = sample
        }

        let processor = DSPProcessor(sampleRate: 48_000, channelCount: 2, lookaheadMS: 5)
        processor.apply(BoostSettings(gainDB: 30))
        processor.process(buffer.mutableAudioBufferList, frameCount: 48_000)

        var sum = 0.0
        for frame in 24_000..<48_000 {
            sum += Double(channels[1][frame]) * Double(channels[1][frame])
        }
        let rms = (sum / 24_000).squareRoot()
        let expected = 0.001 * pow(10, 30.0 / 20) / 2.0.squareRoot()
        #expect(abs(decibels(rms) - decibels(expected)) < 0.1)
        #expect(processor.latencyFrames == 240)
    }

    @Test func maximumBoostNeverExceedsTheCeiling() {
        let processor = DSPProcessor(sampleRate: 44_100, channelCount: 2, lookaheadMS: 5)
        processor.apply(BoostSettings(gainDB: 48, ceilingDB: -1))
        var samples = (0..<(44_100 * 2)).map { index in
            sin(2 * Float.pi * 220 * Float(index / 2) / 44_100) * 0.8
        }
        samples.withUnsafeMutableBufferPointer { pointer in
            processor.processInterleaved(pointer.baseAddress!, channelCount: 2, frameCount: 44_100)
        }
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        #expect(peak <= pow(10, -1.0 / 20) + 1e-5)

        let meters = processor.readMeters()
        #expect(meters.gainReductionDB > 40)
        #expect(processor.readMeters() == MeterReading(inputPeak: 0, outputPeak: 0, gainReductionDB: 0))
    }
}

// MARK: - Audio Unit (the heart of Live Listen)

@MainActor
struct BoostAudioUnitTests {
    @Test func boostsAudioFlowingThroughAnEngineGraph() async throws {
        let node = try await BoostAudioUnit.makeNode()
        let control = BoostControl(settings: BoostSettings(gainDB: 30), lookaheadMS: 2)
        let attached = node.withAUAudioUnit { unit in
            guard let boost = (copy unit) as? BoostAudioUnit else { return false }
            boost.control = control
            return true
        }
        #expect(attached)

        // Offline rendering exercises the same graph Live Listen builds,
        // with a sine generator standing in for the microphone.
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        let source = AVAudioSourceNode(format: format) { _, timestamp, frameCount, bufferList in
            let start = Int(timestamp.pointee.mSampleTime)
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard let data = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            for frame in 0..<Int(frameCount) {
                data[frame] = sin(2 * Float.pi * 440 * Float(start + frame) / 48_000) * 0.001
            }
            return noErr
        }
        engine.attach(source)
        engine.attach(node)
        try engine.connectNode(source, to: node, format: format)
        try engine.connectNode(node, to: engine.mainMixerNode, format: format)
        try engine.start()
        defer { engine.stop() }

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096))
        var rendered: [Float] = []
        for _ in 0..<12 {
            let status = try engine.renderOffline(4096, to: buffer)
            try #require(status == .success)
            let data = try #require(buffer.floatChannelData)[0]
            rendered.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
        }

        let expected = 0.001 * pow(10, 30.0 / 20) / 2.0.squareRoot()
        #expect(abs(decibels(middleRMS(rendered)) - decibels(expected)) < 0.2)
        #expect(abs(control.readMeters().inputPeak - 0.001) < 0.0001)

        // Changing the boost through the control reaches the running unit.
        control.settings = BoostSettings(gainDB: 0)
        var quiet: [Float] = []
        for _ in 0..<12 {
            _ = try engine.renderOffline(4096, to: buffer)
            let data = try #require(buffer.floatChannelData)[0]
            quiet.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
        }
        #expect(abs(decibels(middleRMS(Array(quiet.suffix(16_384)))) - decibels(0.001 / 2.0.squareRoot())) < 0.2)
    }
}

// MARK: - Settings

struct BoostSettingsTests {
    @Test func presetsRoundTrip() {
        var settings = BoostSettings()
        #expect(settings.matchingPreset?.name == "Flat")
        let voice = EqualizerPreset.all[1]
        settings.apply(voice)
        #expect(settings.matchingPreset == voice)
        settings.midDB += 1
        #expect(settings.matchingPreset == nil)
    }

    @Test func exportFileNamesAreSafe() {
        #expect(ExportPreferences.fileName(for: "Talk: Q/A", gainDB: 24) == "Talk  Q A (Boosted +24 dB)")
        #expect(ExportPreferences.fileName(for: "  ", gainDB: 0) == "Audio (Boosted 0 dB)")
    }
}

// MARK: - Export

struct BoostExporterTests {
    @Test func losslessExportIsSampleAlignedAndBoostedByTheRequestedAmount() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeSineFile(in: directory, amplitude: 0.01)

        let result = try await BoostExporter.export(
            source: source,
            settings: BoostSettings(gainDB: 20),
            audioFormat: .lossless,
            directory: directory.appending(path: "out"),
            baseName: "boosted",
            progress: { _ in }
        )

        #expect(result.url.pathExtension == "m4a")
        #expect(!result.hasVideo)
        let input = try measure(source)
        let output = try measure(result.url)
        // Latency compensation: the copy is exactly as long as the original.
        #expect(output.frames == input.frames)
        #expect(output.sampleRate == 44_100)
        #expect(abs(decibels(output.rms) - decibels(input.rms) - 20) < 0.1)
    }

    @Test func aacExportOfALoudFileStaysUnderFullScale() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeSineFile(in: directory, amplitude: 0.5, seconds: 2)

        let progress = ProgressRecorder()
        let result = try await BoostExporter.export(
            source: source,
            settings: BoostSettings(gainDB: 48, ceilingDB: -1),
            audioFormat: .aac,
            directory: directory.appending(path: "out"),
            baseName: "loud",
            progress: { progress.record($0) }
        )

        let output = try measure(result.url)
        #expect(abs(Double(output.frames) / output.sampleRate - 2) < 0.1)
        // Limited to -1 dBFS before encoding; lossy coding may overshoot slightly.
        #expect(output.peak < 1.0)
        #expect(decibels(output.rms) > -6)
        #expect(progress.last == 1)
    }

    @Test func videoExportBoostsAudioAndCopiesVideoUntouched() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await makeMovieFile(in: directory)

        // Lossless is requested on purpose: files with video must still get AAC.
        let result = try await BoostExporter.export(
            source: source,
            settings: BoostSettings(gainDB: 20),
            audioFormat: .lossless,
            directory: directory.appending(path: "out"),
            baseName: "clip boosted",
            progress: { _ in }
        )
        #expect(result.hasVideo)
        #expect(result.url.pathExtension == "mov")

        let original = AVURLAsset(url: source)
        let exported = AVURLAsset(url: result.url)
        let originalVideo = try #require(try await original.loadTracks(withMediaType: .video).first)
        let exportedVideo = try #require(try await exported.loadTracks(withMediaType: .video).first)
        // Identical compressed size means the picture was copied, not re-encoded.
        #expect(try await exportedVideo.load(.totalSampleDataLength) == originalVideo.load(.totalSampleDataLength))
        #expect(try await exportedVideo.load(.naturalSize) == CGSize(width: 64, height: 64))
        #expect(abs(try await exported.load(.duration).seconds - original.load(.duration).seconds) < 0.1)

        let exportedAudio = try #require(try await exported.loadTracks(withMediaType: .audio).first)
        let audioFormat = try #require(try await exportedAudio.load(.formatDescriptions).first)
        #expect(audioFormat.mediaSubType == .mpeg4AAC)

        let before = try await decodeAudio(source)
        let after = try await decodeAudio(result.url)
        #expect(abs(decibels(middleRMS(after.samples)) - decibels(middleRMS(before.samples)) - 20) < 0.5)
    }

    @Test func filesWithoutAudioAreRejected() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let notMedia = directory.appending(path: "notes.m4a")
        try Data("not audio".utf8).write(to: notMedia)

        await #expect(throws: (any Error).self) {
            try await BoostExporter.export(
                source: notMedia,
                settings: BoostSettings(),
                audioFormat: .aac,
                directory: directory.appending(path: "out"),
                baseName: "x",
                progress: { _ in }
            )
        }
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0

    func record(_ newValue: Double) {
        lock.withLock { value = newValue }
    }

    var last: Double {
        lock.withLock { value }
    }
}

// MARK: - Playback

@MainActor
struct BoostPlayerTests {
    /// Plays a real file through AVPlayer and checks the boost tap saw it.
    /// The tone is far below audible level and the player volume is near zero.
    @Test(.timeLimit(.minutes(1))) func playbackRunsThroughTheBoostTap() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeSineFile(in: directory, name: "Tone.wav", amplitude: 0.0005, seconds: 4)
        let store = LibraryStore(directory: directory.appending(path: "library"))
        let item = try await store.importFile(at: source)
        let url = try #require(store.mediaURL(for: item))

        let player = BoostPlayer(session: AudioSessionController())
        player.player.volume = 0.02
        var savedGain: Double?
        player.onSettingsChanged = { _, settings in savedGain = settings.gainDB }

        await player.load(item, url: url)
        #expect(player.item?.id == item.id)
        #expect(!player.hasVideo)
        #expect(abs(player.duration - 4) < 0.1)
        #expect(savedGain == nil)

        player.settings.gainDB = 20
        #expect(savedGain == 20)

        await player.play()
        var peak: Float = 0
        for _ in 0..<160 {
            try await Task.sleep(for: .milliseconds(50))
            peak = max(peak, player.meters.outputPeak)
            if peak > 0, player.currentTime > 0.5 { break }
        }
        #expect(player.isPlaying)
        player.pause()
        player.unload()

        // 0.0005 boosted by 20 dB is 0.005.
        #expect(peak > 0.004 && peak < 0.006)
        #expect(player.item == nil)
    }
}

// MARK: - Library

@MainActor
struct LibraryStoreTests {
    @Test func importedFilesPersistAndCanBeRemoved() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeSineFile(in: directory, name: "Interview.wav", amplitude: 0.1)
        let libraryDirectory = directory.appending(path: "library")

        let store = LibraryStore(directory: libraryDirectory)
        let item = try await store.importFile(at: source)
        #expect(item.title == "Interview")
        #expect(item.kind == .audio)
        #expect(abs(item.duration - 1) < 0.05)
        let url = try #require(store.mediaURL(for: item))
        #expect(url != source)

        store.updateSettings(for: item.id, to: BoostSettings(gainDB: 18))

        // A fresh store reads the same library back from disk.
        let reopened = LibraryStore(directory: libraryDirectory)
        #expect(reopened.items.count == 1)
        #expect(reopened.items.first?.settings.gainDB == 18)

        reopened.remove(try #require(reopened.items.first))
        #expect(reopened.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func unplayableFilesAreRejectedAndLeaveNothingBehind() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bogus = directory.appending(path: "bogus.mp3")
        try Data("definitely not an mp3".utf8).write(to: bogus)
        let libraryDirectory = directory.appending(path: "library")

        let store = LibraryStore(directory: libraryDirectory)
        await #expect(throws: LibraryError.self) {
            try await store.importFile(at: bogus)
        }
        #expect(store.items.isEmpty)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: libraryDirectory.path)
        #expect(leftovers.filter { $0 != "library.json" }.isEmpty)
    }

    @Test func protectedMusicTracksAreSkippedAndDuplicatesIgnored() {
        let store = LibraryStore(directory: URL.temporaryDirectory.appending(path: "MaxAudioTests-\(UUID().uuidString)"))
        let playable = MediaItemReference(persistentID: 1, title: "Song", artist: "Artist", duration: 200, isPlayable: true)
        let protected = MediaItemReference(persistentID: 2, title: "Stream", artist: nil, duration: 180, isPlayable: false)
        #expect(store.addMediaItems([playable, protected, playable]) == 1)
        #expect(store.items.count == 1)
        #expect(store.items.first?.subtitle == "Artist · 3:20")
    }
}
