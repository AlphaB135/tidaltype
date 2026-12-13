@preconcurrency import AVFoundation
import Foundation

public protocol MicrophonePermissionChecking: Sendable {
    func authorizationStatus() -> AVAuthorizationStatus
    func requestAccess() async -> Bool
}

public struct SystemMicrophonePermissionChecker: MicrophonePermissionChecking {
    public init() {}

    public func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public func requestAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }
}

public protocol AudioCaptureProviding: Sendable {
    func startCapture(onFrame: @escaping @Sendable (Data) -> Void) throws
    func stopCapture() -> Data?
}

public enum AudioCaptureError: Error, Equatable, Sendable {
    case microphonePermissionDenied
    case invalidInputFormat
    case converterCreationFailed
    case engineStartFailed(String)
}

public final class PCMFrameRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let capacityFrames: Int
    private var frames: [Data] = []

    public init(capacityFrames: Int = 120) {
        self.capacityFrames = max(1, capacityFrames)
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return frames.count
    }

    public func enqueue(_ frame: Data) {
        guard !frame.isEmpty else { return }
        lock.lock()
        if frames.count >= capacityFrames {
            frames.removeFirst()
        }
        frames.append(frame)
        lock.unlock()
    }

    public func drainAll() -> [Data] {
        lock.lock()
        let drained = frames
        frames.removeAll(keepingCapacity: true)
        lock.unlock()
        return drained
    }

    public func clear() {
        lock.lock()
        frames.removeAll(keepingCapacity: false)
        lock.unlock()
    }
}

public struct PCMChunkAccumulator: Sendable {
    public let frameByteCount: Int
    private var buffer = Data()

    public init(frameByteCount: Int = AVAudioCaptureEngine.frameByteCount) {
        self.frameByteCount = max(2, frameByteCount - (frameByteCount % 2))
    }

    public mutating func append(_ bytes: Data) -> [Data] {
        guard !bytes.isEmpty else { return [] }
        buffer.append(bytes)
        var frames: [Data] = []
        while buffer.count >= frameByteCount {
            frames.append(Data(buffer.prefix(frameByteCount)))
            buffer.removeFirst(frameByteCount)
        }
        return frames
    }

    public mutating func flushEvenAligned() -> Data? {
        let evenLength = buffer.count - (buffer.count % 2)
        defer { buffer.removeAll(keepingCapacity: false) }
        guard evenLength > 0 else { return nil }
        return Data(buffer.prefix(evenLength))
    }
}

public final class AVAudioCaptureEngine: AudioCaptureProviding, @unchecked Sendable {
    public static let targetSampleRate: Double = 16_000.0
    public static let frameByteCount: Int = 3_200 // 100 ms @ 16 kHz PCM16 LE mono

    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var chunker = PCMChunkAccumulator(frameByteCount: AVAudioCaptureEngine.frameByteCount)
    private var frameHandler: (@Sendable (Data) -> Void)?
    private var isCapturing = false

    public init() {}

    deinit {
        _ = stopCapture()
    }

    public static func makeTargetFormat() -> AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: true
        )!
    }

    public static func convertPCMBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) -> Data? {
        let inputRate = inputBuffer.format.sampleRate
        guard inputRate > 0, inputBuffer.frameLength > 0 else {
            return nil
        }

        let estimatedOutFrames = AVAudioFrameCount(
            ceil(Double(inputBuffer.frameLength) * (targetFormat.sampleRate / inputRate))
        ) + 32
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: max(1, estimatedOutFrames)
        ) else {
            return nil
        }

        final class OneShotFlag: @unchecked Sendable {
            var consumed = false
        }
        let consumedFlag = OneShotFlag()
        var conversionError: NSError?

        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if consumedFlag.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumedFlag.consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if status == .error || conversionError != nil || outputBuffer.frameLength == 0 {
            return nil
        }

        guard let int16Ptr = outputBuffer.int16ChannelData?[0] else {
            return nil
        }
        let byteCount = Int(outputBuffer.frameLength) * MemoryLayout<Int16>.size
        return Data(bytes: int16Ptr, count: byteCount)
    }

    public func startCapture(onFrame: @escaping @Sendable (Data) -> Void) throws {
        _ = stopCapture()

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioCaptureError.invalidInputFormat
        }

        let targetFormat = Self.makeTargetFormat()
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw AudioCaptureError.converterCreationFailed
        }

        lock.lock()
        chunker = PCMChunkAccumulator(frameByteCount: Self.frameByteCount)
        frameHandler = onFrame
        engine = audioEngine
        isCapturing = true
        lock.unlock()

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            guard let chunk = Self.convertPCMBuffer(buffer, converter: converter, targetFormat: targetFormat) else {
                return
            }
            self.appendConvertedPCMBytes(chunk)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            lock.lock()
            engine = nil
            frameHandler = nil
            chunker = PCMChunkAccumulator(frameByteCount: Self.frameByteCount)
            isCapturing = false
            lock.unlock()
            throw AudioCaptureError.engineStartFailed(error.localizedDescription)
        }
    }

    public func stopCapture() -> Data? {
        lock.lock()
        let activeEngine = engine
        let wasCapturing = isCapturing
        engine = nil
        frameHandler = nil
        isCapturing = false
        let remainder = chunker.flushEvenAligned()
        lock.unlock()

        if let activeEngine {
            if wasCapturing {
                activeEngine.inputNode.removeTap(onBus: 0)
            }
            activeEngine.stop()
        }

        return remainder
    }

    public func appendConvertedPCMBytes(_ bytes: Data) {
        guard !bytes.isEmpty else { return }

        let emitted: [Data]
        let handler: (@Sendable (Data) -> Void)?

        lock.lock()
        guard isCapturing else {
            lock.unlock()
            return
        }
        handler = frameHandler
        emitted = chunker.append(bytes)
        lock.unlock()

        if let handler {
            for frame in emitted {
                handler(frame)
            }
        }
    }
}
