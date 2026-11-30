import AVFAudio
import AudioToolbox
import Foundation

/// An in-process effect Audio Unit that runs the Rust DSP core, so the core can
/// sit inside an `AVAudioEngine` graph (used by Live Listen).
final class BoostAudioUnit: AUAudioUnit, @unchecked Sendable {
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: 0x6d78_6273, // 'mxbs'
        componentManufacturer: 0x4d78_4175, // 'MxAu'
        componentFlags: 0,
        componentFlagsMask: 0
    )

    private static let registration: Void = {
        AUAudioUnit.registerSubclass(
            BoostAudioUnit.self,
            as: componentDescription,
            name: "MaxAudio: Boost",
            version: 1
        )
    }()

    /// Creates an engine node backed by this Audio Unit.
    static func makeNode() async throws -> AVAudioUnit {
        _ = registration
        return try await AVAudioUnit.instantiate(with: componentDescription, options: [])
    }

    /// Everything the render block touches. Written only while rendering is
    /// stopped (allocate / deallocate), read on the audio thread.
    private final class RenderState: @unchecked Sendable {
        var processor: DSPProcessor?
        var inputBuffer: AVAudioPCMBuffer?
        var inputList: UnsafeMutablePointer<AudioBufferList>?
        var channelData: UnsafePointer<UnsafeMutablePointer<Float>>?
        var capacity: AUAudioFrameCount = 0
    }

    private let renderState = RenderState()
    private let lock = NSLock()
    private var storedControl = BoostControl()
    private var inputBusArray: AUAudioUnitBusArray!
    private var outputBusArray: AUAudioUnitBusArray!

    override init(
        componentDescription: AudioComponentDescription,
        options: AudioComponentInstantiationOptions = []
    ) throws {
        try super.init(componentDescription: componentDescription, options: options)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw Self.error(kAudioUnitErr_FormatNotSupported)
        }
        inputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [try AUAudioUnitBus(format: format)])
        outputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: format)])
        maximumFramesToRender = 4096
    }

    private static func error(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }

    override var inputBusses: AUAudioUnitBusArray { inputBusArray }
    override var outputBusses: AUAudioUnitBusArray { outputBusArray }
    override var canProcessInPlace: Bool { true }

    override var latency: TimeInterval {
        lock.withLock {
            guard let processor = renderState.processor else { return 0 }
            return Double(processor.latencyFrames) / processor.sampleRate
        }
    }

    /// The handle the app uses to steer this unit. Set it before the engine starts.
    var control: BoostControl {
        get { lock.withLock { storedControl } }
        set { lock.withLock { storedControl = newValue } }
    }

    override func allocateRenderResources() throws {
        let inputFormat = inputBusArray[0].format
        let outputFormat = outputBusArray[0].format
        guard inputFormat.sampleRate == outputFormat.sampleRate,
              inputFormat.channelCount == outputFormat.channelCount,
              outputFormat.commonFormat == .pcmFormatFloat32,
              !outputFormat.isInterleaved,
              outputFormat.channelCount > 0
        else {
            throw Self.error(kAudioUnitErr_FormatNotSupported)
        }
        try super.allocateRenderResources()

        guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: maximumFramesToRender) else {
            throw Self.error(kAudioUnitErr_FailedInitialization)
        }
        lock.withLock {
            let processor = storedControl.makeProcessor(
                sampleRate: outputFormat.sampleRate,
                channelCount: Int(outputFormat.channelCount)
            )
            renderState.processor = processor
            renderState.inputBuffer = buffer
            renderState.inputList = buffer.mutableAudioBufferList
            renderState.channelData = buffer.floatChannelData
            renderState.capacity = buffer.frameCapacity
        }
    }

    override func deallocateRenderResources() {
        super.deallocateRenderResources()
        lock.withLock {
            storedControl.detachProcessor()
            renderState.processor = nil
            renderState.inputList = nil
            renderState.channelData = nil
            renderState.inputBuffer = nil
            renderState.capacity = 0
        }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let state = renderState
        return { _, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pullInputBlock,
                  let processor = state.processor,
                  let inputList = state.inputList,
                  let channelData = state.channelData
            else {
                return kAudioUnitErr_NoConnection
            }
            guard frameCount <= state.capacity else {
                return kAudioUnitErr_TooManyFramesToProcess
            }

            // Point the input list back at our own storage; a previous pull may
            // have replaced the pointers.
            let byteSize = frameCount * UInt32(MemoryLayout<Float>.size)
            let input = UnsafeMutableAudioBufferListPointer(inputList)
            for index in 0..<input.count {
                input[index].mData = UnsafeMutableRawPointer(channelData[index])
                input[index].mDataByteSize = byteSize
            }

            var pullFlags = AudioUnitRenderActionFlags()
            let status = pullInputBlock(&pullFlags, timestamp, frameCount, 0, inputList)
            guard status == noErr else { return status }

            let output = UnsafeMutableAudioBufferListPointer(outputData)
            for index in 0..<min(input.count, output.count) {
                if output[index].mData == nil {
                    output[index].mData = input[index].mData
                } else if output[index].mData != input[index].mData, let source = input[index].mData {
                    output[index].mData?.copyMemory(from: source, byteCount: Int(byteSize))
                }
                output[index].mDataByteSize = byteSize
            }

            processor.process(outputData, frameCount: Int(frameCount))
            return noErr
        }
    }
}

/// Thread-safe handle for steering a `BoostAudioUnit` and reading its meters
/// without holding on to the Audio Unit itself.
final class BoostControl: @unchecked Sendable {
    private let lock = NSLock()
    private var storedSettings: BoostSettings
    private let lookaheadMS: Float
    private var processor: DSPProcessor?

    init(settings: BoostSettings = BoostSettings(), lookaheadMS: Float = 2) {
        storedSettings = settings
        self.lookaheadMS = lookaheadMS
    }

    var settings: BoostSettings {
        get { lock.withLock { storedSettings } }
        set {
            lock.withLock {
                storedSettings = newValue
                processor?.apply(newValue)
            }
        }
    }

    func readMeters() -> MeterReading {
        lock.withLock { processor?.readMeters() ?? .silent }
    }

    fileprivate func makeProcessor(sampleRate: Double, channelCount: Int) -> DSPProcessor {
        lock.withLock {
            let processor = DSPProcessor(sampleRate: sampleRate, channelCount: channelCount, lookaheadMS: lookaheadMS)
            processor.apply(storedSettings)
            self.processor = processor
            return processor
        }
    }

    fileprivate func detachProcessor() {
        lock.withLock { processor = nil }
    }
}
