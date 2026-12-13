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
    func startCapture(
        onFrame: @escaping @Sendable (Data) -> Void,
        onError: (@Sendable (AudioCaptureError) -> Void)?
    ) throws
    func stopCapture() -> Data?
}

public extension AudioCaptureProviding {
    func startCapture(
        onFrame: @escaping @Sendable (Data) -> Void,
        onError: (@Sendable (AudioCaptureError) -> Void)?
    ) throws {
        try startCapture(onFrame: onFrame)
    }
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

internal protocol AudioEngineDriver: AnyObject, Sendable {
    var notificationObject: AnyObject { get }
    func inputOutputFormat() -> AVAudioFormat
    func installInputTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        block: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    )
    func removeInputTap()
    func prepare()
    func start() throws
    func stop()
}

private final class SystemAVAudioEngineDriver: AudioEngineDriver, @unchecked Sendable {
    private let audioEngine = AVAudioEngine()

    var notificationObject: AnyObject { audioEngine }

    func inputOutputFormat() -> AVAudioFormat {
        audioEngine.inputNode.outputFormat(forBus: 0)
    }

    func installInputTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        block: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) {
        audioEngine.inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: format, block: block)
    }

    func removeInputTap() {
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    func prepare() {
        audioEngine.prepare()
    }

    func start() throws {
        try audioEngine.start()
    }

    func stop() {
        audioEngine.stop()
    }
}

public final class AVAudioCaptureEngine: AudioCaptureProviding, @unchecked Sendable {
    public static let targetSampleRate: Double = 16_000.0
    public static let frameByteCount: Int = 3_200 // 100 ms @ 16 kHz PCM16 LE mono

    private let engineLock = NSLock()
    private let stateLock = NSLock()
    private let notificationCenter: NotificationCenter
    private let reconfigurationQueue: OperationQueue
    private let driverFactory: @Sendable () -> any AudioEngineDriver

    private var activeDriver: (any AudioEngineDriver)?
    private var configurationObserver: (any NSObjectProtocol)?
    private var captureGeneration: UInt64 = 0

    private var chunker = PCMChunkAccumulator(frameByteCount: AVAudioCaptureEngine.frameByteCount)
    private var frameHandler: (@Sendable (Data) -> Void)?
    private var errorHandler: (@Sendable (AudioCaptureError) -> Void)?
    private var isCapturing = false
    private var activeTapGeneration: UInt64 = 0

    public init() {
        let queue = OperationQueue()
        queue.name = "com.tidaltype.voicekit.audio-config-change"
        queue.maxConcurrentOperationCount = 1
        self.notificationCenter = .default
        self.reconfigurationQueue = queue
        self.driverFactory = { SystemAVAudioEngineDriver() }
    }

    internal init(
        notificationCenter: NotificationCenter = .default,
        reconfigurationQueue: OperationQueue? = nil,
        driverFactory: @escaping @Sendable () -> any AudioEngineDriver
    ) {
        let queue: OperationQueue
        if let reconfigurationQueue {
            queue = reconfigurationQueue
        } else {
            let serialQueue = OperationQueue()
            serialQueue.name = "com.tidaltype.voicekit.audio-config-change"
            serialQueue.maxConcurrentOperationCount = 1
            queue = serialQueue
        }
        self.notificationCenter = notificationCenter
        self.reconfigurationQueue = queue
        self.driverFactory = driverFactory
    }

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
        try startCapture(onFrame: onFrame, onError: nil)
    }

    public func startCapture(
        onFrame: @escaping @Sendable (Data) -> Void,
        onError: (@Sendable (AudioCaptureError) -> Void)?
    ) throws {
        engineLock.lock()
        defer { engineLock.unlock() }

        _ = stopCaptureLocked()

        let driver = driverFactory()
        let inputFormat = driver.inputOutputFormat()
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioCaptureError.invalidInputFormat
        }

        let targetFormat = Self.makeTargetFormat()
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw AudioCaptureError.converterCreationFailed
        }

        captureGeneration &+= 1
        let expectedGeneration = captureGeneration

        let tapGen: UInt64 = stateLock.withLock {
            chunker = PCMChunkAccumulator(frameByteCount: Self.frameByteCount)
            frameHandler = onFrame
            errorHandler = onError
            isCapturing = true
            activeTapGeneration &+= 1
            return activeTapGeneration
        }
        activeDriver = driver

        driver.installInputTap(bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            guard self.isTapActive(tapGen) else { return }
            guard let chunk = Self.convertPCMBuffer(buffer, converter: converter, targetFormat: targetFormat) else {
                return
            }
            self.appendConvertedPCMBytes(chunk, expectedTapGeneration: tapGen)
        }

        let observer = notificationCenter.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: driver.notificationObject,
            queue: reconfigurationQueue
        ) { [weak self] _ in
            self?.handleConfigurationChange(expectedGeneration: expectedGeneration)
        }
        configurationObserver = observer

        driver.prepare()
        do {
            try driver.start()
        } catch {
            notificationCenter.removeObserver(observer)
            configurationObserver = nil
            driver.removeInputTap()
            driver.stop()
            activeDriver = nil
            captureGeneration &+= 1
            stateLock.withLock {
                frameHandler = nil
                errorHandler = nil
                chunker = PCMChunkAccumulator(frameByteCount: Self.frameByteCount)
                isCapturing = false
                activeTapGeneration &+= 1
            }
            throw AudioCaptureError.engineStartFailed(error.localizedDescription)
        }
    }

    public func stopCapture() -> Data? {
        engineLock.lock()
        defer { engineLock.unlock() }
        return stopCaptureLocked()
    }

    public func appendConvertedPCMBytes(_ bytes: Data) {
        appendConvertedPCMBytes(bytes, expectedTapGeneration: nil)
    }

    private func stopCaptureLocked() -> Data? {
        if let observer = configurationObserver {
            notificationCenter.removeObserver(observer)
            configurationObserver = nil
        }
        let driverToStop = activeDriver
        activeDriver = nil
        captureGeneration &+= 1

        let (wasCapturing, remainder) = stateLock.withLock { () -> (Bool, Data?) in
            let prev = isCapturing
            frameHandler = nil
            errorHandler = nil
            isCapturing = false
            activeTapGeneration &+= 1
            let flushed = chunker.flushEvenAligned()
            return (prev, flushed)
        }

        if let driverToStop {
            if wasCapturing {
                driverToStop.removeInputTap()
            }
            driverToStop.stop()
        }

        return remainder
    }

    private func handleConfigurationChange(expectedGeneration: UInt64) {
        var surfacedError: (AudioCaptureError, (@Sendable (AudioCaptureError) -> Void)?)?

        engineLock.lock()
        guard captureGeneration == expectedGeneration, let driver = activeDriver else {
            engineLock.unlock()
            return
        }
        let currentlyCapturing = stateLock.withLock { isCapturing }
        guard currentlyCapturing else {
            engineLock.unlock()
            return
        }

        driver.removeInputTap()
        driver.stop()

        let inputFormat = driver.inputOutputFormat()
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            let handler = teardownFailedCaptureLocked(driver: driver)
            surfacedError = (.invalidInputFormat, handler)
            engineLock.unlock()
            surfacedError?.1?(surfacedError!.0)
            return
        }

        let targetFormat = Self.makeTargetFormat()
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            let handler = teardownFailedCaptureLocked(driver: driver)
            surfacedError = (.converterCreationFailed, handler)
            engineLock.unlock()
            surfacedError?.1?(surfacedError!.0)
            return
        }

        let tapGen: UInt64 = stateLock.withLock {
            activeTapGeneration &+= 1
            return activeTapGeneration
        }

        driver.installInputTap(bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            guard self.isTapActive(tapGen) else { return }
            guard let chunk = Self.convertPCMBuffer(buffer, converter: converter, targetFormat: targetFormat) else {
                return
            }
            self.appendConvertedPCMBytes(chunk, expectedTapGeneration: tapGen)
        }

        driver.prepare()
        do {
            try driver.start()
        } catch {
            driver.removeInputTap()
            driver.stop()
            let handler = teardownFailedCaptureLocked(driver: driver)
            surfacedError = (.engineStartFailed(error.localizedDescription), handler)
        }
        engineLock.unlock()

        if let (captureError, handler) = surfacedError {
            handler?(captureError)
        }
    }

    private func teardownFailedCaptureLocked(driver: any AudioEngineDriver) -> (@Sendable (AudioCaptureError) -> Void)? {
        if let observer = configurationObserver {
            notificationCenter.removeObserver(observer)
            configurationObserver = nil
        }
        if activeDriver === driver {
            activeDriver = nil
        }
        captureGeneration &+= 1
        return stateLock.withLock {
            let handler = errorHandler
            frameHandler = nil
            errorHandler = nil
            isCapturing = false
            activeTapGeneration &+= 1
            return handler
        }
    }

    private func isTapActive(_ tapGen: UInt64) -> Bool {
        stateLock.withLock { isCapturing && activeTapGeneration == tapGen }
    }

    private func appendConvertedPCMBytes(_ bytes: Data, expectedTapGeneration: UInt64?) {
        guard !bytes.isEmpty else { return }

        let emitted: [Data]
        let handler: (@Sendable (Data) -> Void)?

        stateLock.lock()
        guard isCapturing else {
            stateLock.unlock()
            return
        }
        if let expectedTapGeneration, activeTapGeneration != expectedTapGeneration {
            stateLock.unlock()
            return
        }
        handler = frameHandler
        emitted = chunker.append(bytes)
        stateLock.unlock()

        if let handler {
            for frame in emitted {
                handler(frame)
            }
        }
    }
}
