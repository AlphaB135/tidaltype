import AVFoundation
import Foundation
import LayoutKit

public final class VoiceTypingCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private let captureLock = NSLock()
    private var _state: VoiceSessionState = .idle
    private var _onStateChanged: (@Sendable (VoiceSessionState) -> Void)?

    private let isDryRun: Bool
    private let keychainStore: (any KeychainStoring)?
    private let permissionChecker: (any MicrophonePermissionChecking)?
    private let audioCapture: (any AudioCaptureProviding)?
    private let textInjector: (any TextInjecting)?
    private let endpointURL: URL
    private let transportFactory: GeminiLiveClient.TransportFactory?
    private let transcriptionMode: GeminiTranscriptionMode
    private let languageCodes: [String]
    private let setupTimeout: Duration
    private let flushTimeout: Duration
    private let diffThrottleInterval: Duration
    private let deletionGranularityProvider: @Sendable () -> DeletionGranularity
    private let silenceTailDurationMs: Int

    private var currentSessionID: UInt64 = 0
    private var startingSessionID: UInt64?
    private var activeCaptureSessionID: UInt64?
    private var beginCompletionWaiters: [UInt64: [CheckedContinuation<Task<Void, Never>?, Never>]] = [:]
    private var sessionTask: Task<Void, Never>?
    private var activeClient: GeminiLiveClient?
    private var frameRingBuffer = PCMFrameRingBuffer()
    private var isSetupComplete = false
    private var endRequested = false
    private var capturedAnyAudio = false
    private var frameContinuation: AsyncStream<Data>.Continuation?

    public var state: VoiceSessionState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    public var onStateChanged: (@Sendable (VoiceSessionState) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onStateChanged
        }
        set {
            lock.lock()
            _onStateChanged = newValue
            lock.unlock()
        }
    }

    /// Zero-argument non-networked dry-run initializer preserved for M0 state-machine compatibility.
    public init() {
        self.isDryRun = true
        self.keychainStore = nil
        self.permissionChecker = nil
        self.audioCapture = nil
        self.textInjector = nil
        self.endpointURL = GeminiLiveClient.defaultEndpointURL
        self.transportFactory = nil
        self.transcriptionMode = .smart
        self.languageCodes = ["th-TH", "en-US"]
        self.setupTimeout = .seconds(8)
        self.flushTimeout = .seconds(3)
        self.diffThrottleInterval = .milliseconds(60)
        self.deletionGranularityProvider = { .unicodeScalar }
        self.silenceTailDurationMs = 500
    }

    public init(
        keychainStore: any KeychainStoring,
        permissionChecker: any MicrophonePermissionChecking = SystemMicrophonePermissionChecker(),
        audioCapture: any AudioCaptureProviding = AVAudioCaptureEngine(),
        textInjector: any TextInjecting,
        endpointURL: URL = GeminiLiveClient.defaultEndpointURL,
        transportFactory: GeminiLiveClient.TransportFactory? = nil,
        transcriptionMode: GeminiTranscriptionMode = .smart,
        languageCodes: [String] = ["th-TH", "en-US"],
        setupTimeout: Duration = .seconds(8),
        flushTimeout: Duration = .seconds(3),
        diffThrottleInterval: Duration = .milliseconds(60),
        deletionGranularityProvider: @escaping @Sendable () -> DeletionGranularity = { .unicodeScalar },
        silenceTailDurationMs: Int = 500
    ) {
        self.isDryRun = false
        self.keychainStore = keychainStore
        self.permissionChecker = permissionChecker
        self.audioCapture = audioCapture
        self.textInjector = textInjector
        self.endpointURL = endpointURL
        self.transportFactory = transportFactory
        self.transcriptionMode = transcriptionMode
        self.languageCodes = languageCodes
        self.setupTimeout = setupTimeout
        self.flushTimeout = flushTimeout
        self.diffThrottleInterval = diffThrottleInterval
        self.deletionGranularityProvider = deletionGranularityProvider
        self.silenceTailDurationMs = max(0, silenceTailDurationMs)
    }

    public static func live(
        keychainStore: any KeychainStoring = KeychainStore(),
        permissionChecker: any MicrophonePermissionChecking = SystemMicrophonePermissionChecker(),
        audioCapture: any AudioCaptureProviding = AVAudioCaptureEngine(),
        textInjector: any TextInjecting,
        deletionGranularityProvider: @escaping @Sendable () -> DeletionGranularity = { .unicodeScalar }
    ) -> VoiceTypingCoordinator {
        VoiceTypingCoordinator(
            keychainStore: keychainStore,
            permissionChecker: permissionChecker,
            audioCapture: audioCapture,
            textInjector: textInjector,
            deletionGranularityProvider: deletionGranularityProvider
        )
    }

    deinit {
        cancelPushToTalk()
    }

    public func beginPushToTalk(customVocabulary: [String], pasteboardFallback: Bool) {
        if isDryRun {
            _ = (customVocabulary, pasteboardFallback)
            let callback: (@Sendable (VoiceSessionState) -> Void)?
            lock.lock()
            let shouldStart = (_state == .idle || isErrorState(_state))
            if shouldStart {
                currentSessionID &+= 1
                _state = .listening
                callback = _onStateChanged
            } else {
                callback = nil
            }
            lock.unlock()
            callback?(.listening)
            return
        }

        var streamContinuation: AsyncStream<Data>.Continuation?
        let frameStream = AsyncStream<Data> { continuation in
            streamContinuation = continuation
        }

        let connectingCallback: (@Sendable (VoiceSessionState) -> Void)?
        let previousContinuation: AsyncStream<Data>.Continuation?
        let mySessionID: UInt64

        lock.lock()
        switch _state {
        case .connecting, .listening, .finishing:
            lock.unlock()
            streamContinuation?.finish()
            return
        case .idle, .error:
            break
        }

        currentSessionID &+= 1
        mySessionID = currentSessionID
        _state = .connecting
        startingSessionID = mySessionID
        sessionTask = nil
        frameRingBuffer = PCMFrameRingBuffer()
        isSetupComplete = false
        endRequested = false
        capturedAnyAudio = false
        previousContinuation = frameContinuation
        frameContinuation = streamContinuation
        connectingCallback = _onStateChanged
        lock.unlock()

        previousContinuation?.finish()
        connectingCallback?(.connecting)

        func abortStart(errorMessage: String? = nil, transitionIdle: Bool = false) {
            streamContinuation?.finish()
            if let errorMessage {
                transitionState(.error(errorMessage), expectedSessionID: mySessionID)
            } else if transitionIdle {
                transitionState(.idle, expectedSessionID: mySessionID)
            }
            let (_, waiters) = completeBeginningSession(sessionID: mySessionID, task: nil)
            for waiter in waiters {
                waiter.resume(returning: nil)
            }
        }

        guard let permissionChecker, let keychainStore, let audioCapture, let textInjector else {
            abortStart(errorMessage: "Voice typing is not configured.")
            return
        }

        let authStatus = permissionChecker.authorizationStatus()
        if authStatus == .denied || authStatus == .restricted {
            abortStart(errorMessage: "Microphone permission denied.")
            return
        }

        let apiKey: String
        do {
            guard let readKey = try keychainStore.readAPIKey(), !readKey.isEmpty else {
                abortStart(errorMessage: "Gemini API key is not configured.")
                return
            }
            apiKey = readKey
        } catch {
            abortStart(errorMessage: SecretScrubber.scrub(error.localizedDescription))
            return
        }

        enum PreCaptureStatus {
            case proceed
            case cancelled
            case endedBeforeCapture
        }
        let preCaptureStatus: PreCaptureStatus = lock.withLock {
            if currentSessionID != mySessionID {
                return .cancelled
            }
            if endRequested {
                return .endedBeforeCapture
            }
            return .proceed
        }
        switch preCaptureStatus {
        case .cancelled:
            abortStart()
            return
        case .endedBeforeCapture:
            abortStart(transitionIdle: true)
            return
        case .proceed:
            break
        }

        // Start microphone capture immediately so initial syllables are buffered during the ~1.4-2.5s setupComplete handshake.
        if authStatus == .authorized {
            do {
                let startedCapture = try captureLock.withLock { () -> Bool in
                    let shouldStart = lock.withLock {
                        currentSessionID == mySessionID && !endRequested
                    }
                    guard shouldStart else { return false }
                    if activeCaptureSessionID != nil {
                        _ = audioCapture.stopCapture()
                        activeCaptureSessionID = nil
                    }
                    try audioCapture.startCapture { [weak self] frame in
                        self?.handleCapturedFrame(frame, sessionID: mySessionID)
                    }
                    activeCaptureSessionID = mySessionID
                    return true
                }
                if !startedCapture {
                    let shouldIdle = lock.withLock {
                        currentSessionID == mySessionID && endRequested
                    }
                    abortStart(transitionIdle: shouldIdle)
                    return
                }
            } catch {
                let scrubbed = SecretScrubber.scrub(String(describing: error), apiKey: apiKey)
                abortStart(errorMessage: scrubbed)
                return
            }
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runLiveSession(
                sessionID: mySessionID,
                apiKey: apiKey,
                initialAuthStatus: authStatus,
                customVocabulary: customVocabulary,
                pasteboardFallback: pasteboardFallback,
                frameStream: frameStream,
                permissionChecker: permissionChecker,
                audioCapture: audioCapture,
                textInjector: textInjector
            )
        }

        let (attached, waiters) = completeBeginningSession(sessionID: mySessionID, task: task)
        if !attached {
            task.cancel()
            streamContinuation?.finish()
            captureLock.withLock {
                if activeCaptureSessionID == mySessionID {
                    _ = audioCapture.stopCapture()
                    activeCaptureSessionID = nil
                }
            }
        }
        let resolvedTask: Task<Void, Never>? = attached ? task : nil
        for waiter in waiters {
            waiter.resume(returning: resolvedTask)
        }
    }

    public func endPushToTalk() {
        _ = requestEndPushToTalk()
    }

    public func endPushToTalkAndWait() async {
        let initial = requestEndPushToTalk()
        let targetTask: Task<Void, Never>?
        if let task = initial.task {
            targetTask = task
        } else if let pendingID = initial.pendingSessionID {
            targetTask = await withCheckedContinuation { continuation in
                var immediateResult: Task<Void, Never>?
                var shouldResumeImmediately = false
                lock.lock()
                if startingSessionID == pendingID {
                    beginCompletionWaiters[pendingID, default: []].append(continuation)
                } else if currentSessionID == pendingID {
                    immediateResult = sessionTask
                    shouldResumeImmediately = true
                } else {
                    immediateResult = nil
                    shouldResumeImmediately = true
                }
                lock.unlock()
                if shouldResumeImmediately {
                    continuation.resume(returning: immediateResult)
                }
            }
        } else {
            targetTask = nil
        }

        if let targetTask {
            await targetTask.value
        }
    }

    public func cancelPushToTalk() {
        if isDryRun {
            lock.lock()
            let wasIdle = (_state == .idle)
            currentSessionID &+= 1
            let cancelID = currentSessionID
            lock.unlock()
            if !wasIdle {
                transitionState(.idle, expectedSessionID: cancelID)
            }
            return
        }

        let taskToCancel: Task<Void, Never>?
        let clientToClose: GeminiLiveClient?
        let continuationToFinish: AsyncStream<Data>.Continuation?
        let captureToStop: (any AudioCaptureProviding)?
        let waitersToCancel: [UInt64: [CheckedContinuation<Task<Void, Never>?, Never>]]
        let cancelID: UInt64

        lock.lock()
        currentSessionID &+= 1
        cancelID = currentSessionID
        startingSessionID = nil
        waitersToCancel = beginCompletionWaiters
        beginCompletionWaiters.removeAll()
        taskToCancel = sessionTask
        sessionTask = nil
        clientToClose = activeClient
        activeClient = nil
        continuationToFinish = frameContinuation
        frameContinuation = nil
        isSetupComplete = false
        endRequested = false
        frameRingBuffer.clear()
        captureToStop = audioCapture
        lock.unlock()

        for waiterList in waitersToCancel.values {
            for waiter in waiterList {
                waiter.resume(returning: nil)
            }
        }
        continuationToFinish?.finish()
        captureLock.withLock {
            if let capID = activeCaptureSessionID, capID < cancelID {
                _ = captureToStop?.stopCapture()
                activeCaptureSessionID = nil
            }
        }
        taskToCancel?.cancel()
        if let clientToClose {
            Task {
                await clientToClose.close()
            }
        }
        transitionState(.idle, expectedSessionID: cancelID)
    }

    // MARK: - Private Session Pipeline

    private func completeBeginningSession(
        sessionID: UInt64,
        task: Task<Void, Never>?
    ) -> (attached: Bool, waiters: [CheckedContinuation<Task<Void, Never>?, Never>]) {
        lock.withLock {
            if startingSessionID == sessionID {
                startingSessionID = nil
            }
            let waiters = beginCompletionWaiters.removeValue(forKey: sessionID) ?? []
            if let task, currentSessionID == sessionID {
                sessionTask = task
                return (true, waiters)
            }
            if currentSessionID == sessionID {
                frameContinuation = nil
            }
            return (false, waiters)
        }
    }

    private func requestEndPushToTalk() -> (task: Task<Void, Never>?, pendingSessionID: UInt64?) {
        if isDryRun {
            lock.lock()
            let wasIdle = (_state == .idle)
            lock.unlock()
            if !wasIdle {
                transitionState(.idle)
            }
            return (nil, nil)
        }

        var activeTask: Task<Void, Never>?
        var pendingStartID: UInt64?
        var continuationToFinish: AsyncStream<Data>.Continuation?
        var shouldTransitionFinishing = false
        var activeID: UInt64 = 0

        lock.lock()
        activeID = currentSessionID
        activeTask = sessionTask
        switch _state {
        case .connecting:
            endRequested = true
            continuationToFinish = frameContinuation
            frameContinuation = nil
            if activeTask == nil, startingSessionID == activeID {
                pendingStartID = activeID
            }
        case .listening:
            endRequested = true
            shouldTransitionFinishing = true
            continuationToFinish = frameContinuation
            frameContinuation = nil
        case .finishing:
            if activeTask == nil, startingSessionID == activeID {
                pendingStartID = activeID
            }
        case .idle, .error:
            activeTask = nil
        }
        lock.unlock()

        continuationToFinish?.finish()
        if shouldTransitionFinishing {
            transitionState(.finishing, expectedSessionID: activeID)
        }
        return (activeTask, pendingStartID)
    }

    private func handleCapturedFrame(_ frame: Data, sessionID: UInt64) {
        guard !frame.isEmpty else { return }

        var targetContinuation: AsyncStream<Data>.Continuation?
        lock.lock()
        guard currentSessionID == sessionID, !endRequested else {
            lock.unlock()
            return
        }
        capturedAnyAudio = true
        if isSetupComplete, let cont = frameContinuation {
            targetContinuation = cont
        } else {
            frameRingBuffer.enqueue(frame)
        }
        lock.unlock()

        targetContinuation?.yield(frame)
    }

    private func runLiveSession(
        sessionID: UInt64,
        apiKey: String,
        initialAuthStatus: AVAuthorizationStatus,
        customVocabulary: [String],
        pasteboardFallback: Bool,
        frameStream: AsyncStream<Data>,
        permissionChecker: any MicrophonePermissionChecking,
        audioCapture: any AudioCaptureProviding,
        textInjector: any TextInjecting
    ) async {
        let client = GeminiLiveClient(
            endpointURL: endpointURL,
            transportFactory: transportFactory
        )

        defer {
            captureLock.withLock {
                if activeCaptureSessionID == sessionID {
                    _ = audioCapture.stopCapture()
                    activeCaptureSessionID = nil
                }
            }
            clearSessionStateIfCurrent(sessionID)
        }

        let registered = lock.withLock { () -> Bool in
            guard currentSessionID == sessionID else { return false }
            activeClient = client
            return true
        }
        guard registered else { return }

        do {
            if initialAuthStatus == .notDetermined {
                let granted = await permissionChecker.requestAccess()
                try Task.checkCancellation()
                guard isSessionCurrent(sessionID) else { return }
                guard granted else {
                    transitionState(.error("Microphone permission denied."), expectedSessionID: sessionID)
                    return
                }
                let started = try captureLock.withLock { () -> Bool in
                    let shouldStart = lock.withLock { !endRequested && currentSessionID == sessionID }
                    guard shouldStart else { return false }
                    if activeCaptureSessionID != nil {
                        _ = audioCapture.stopCapture()
                        activeCaptureSessionID = nil
                    }
                    try audioCapture.startCapture { [weak self] frame in
                        self?.handleCapturedFrame(frame, sessionID: sessionID)
                    }
                    activeCaptureSessionID = sessionID
                    return true
                }
                guard started else {
                    await client.close()
                    transitionState(.idle, expectedSessionID: sessionID)
                    return
                }
            }

            try await client.reconnect(
                apiKey: apiKey,
                mode: transcriptionMode,
                languageCodes: languageCodes,
                customVocabulary: customVocabulary,
                setupTimeout: setupTimeout,
                maxAttempts: 2
            )
            try Task.checkCancellation()
            guard isSessionCurrent(sessionID) else {
                await client.close()
                return
            }

            let (preSetupFrames, alreadyEnded) = lock.withLock {
                isSetupComplete = true
                let drained = frameRingBuffer.drainAll()
                let ended = endRequested
                return (drained, ended)
            }

            transitionState(alreadyEnded ? .finishing : .listening, expectedSessionID: sessionID)

            for frame in preSetupFrames {
                try Task.checkCancellation()
                try await client.sendAudioFrame(frame)
            }

            let stateBox = SessionTranscriptBox(
                pasteboardFallback: pasteboardFallback,
                diffThrottleInterval: diffThrottleInterval,
                deletionGranularityProvider: deletionGranularityProvider,
                textInjector: textInjector
            )

            let receiveTask = Task {
                while !Task.isCancelled {
                    let events = try await client.receiveEvents()
                    for event in events {
                        let shouldStop = try stateBox.handle(event: event)
                        if shouldStop {
                            return
                        }
                    }
                }
            }
            defer {
                receiveTask.cancel()
            }

            do {
                for await frame in frameStream {
                    if Task.isCancelled || !isSessionCurrent(sessionID) {
                        break
                    }
                    try await client.sendAudioFrame(frame)
                }

                try Task.checkCancellation()
                guard isSessionCurrent(sessionID) else {
                    receiveTask.cancel()
                    await client.close()
                    return
                }

                let trailingPCM: Data? = captureLock.withLock {
                    guard !Task.isCancelled, isSessionCurrent(sessionID), activeCaptureSessionID == sessionID else {
                        return nil
                    }
                    activeCaptureSessionID = nil
                    return audioCapture.stopCapture()
                }
                try Task.checkCancellation()
                guard isSessionCurrent(sessionID) else {
                    receiveTask.cancel()
                    await client.close()
                    return
                }
                if let trailingPCM, !trailingPCM.isEmpty {
                    lock.withLock {
                        capturedAnyAudio = true
                    }
                    try await client.sendAudioFrame(trailingPCM)
                }

                let hadAudio = lock.withLock {
                    capturedAnyAudio || !preSetupFrames.isEmpty
                }

                if hadAudio && silenceTailDurationMs > 0 {
                    let silenceByteCount = (16_000 * 2 * silenceTailDurationMs) / 1_000
                    let silenceData = Data(count: silenceByteCount)
                    var offset = 0
                    while offset < silenceData.count {
                        try Task.checkCancellation()
                        guard isSessionCurrent(sessionID) else {
                            receiveTask.cancel()
                            await client.close()
                            return
                        }
                        let end = min(offset + AVAudioCaptureEngine.frameByteCount, silenceData.count)
                        try await client.sendAudioFrame(Data(silenceData[offset..<end]))
                        offset = end
                    }
                }

                try Task.checkCancellation()
                guard isSessionCurrent(sessionID) else {
                    receiveTask.cancel()
                    await client.close()
                    return
                }
                stateBox.markAudioStreamEndSent()
                try await client.sendAudioStreamEnd()
            } catch {
                receiveTask.cancel()
                await client.close()
                throw error
            }

            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await receiveTask.value
                    }
                    group.addTask {
                        try await Task.sleep(for: self.flushTimeout)
                        receiveTask.cancel()
                        await client.close()
                    }
                    _ = try await group.next()
                    group.cancelAll()
                }
            } catch is CancellationError {
                // Bounded drain timeout or explicit cancel; handled below.
            } catch let liveError as GeminiLiveError {
                if case .transportClosed = liveError, stateBox.hasReceivedTranscript {
                    // Server closed cleanly after delivering transcript.
                } else {
                    throw liveError
                }
            }

            try Task.checkCancellation()
            guard isSessionCurrent(sessionID) else {
                await client.close()
                return
            }

            try stateBox.flushFinalOutputIfNeeded()
            await client.close()
            clearSessionStateIfCurrent(sessionID)
            transitionState(.idle, expectedSessionID: sessionID)
        } catch is CancellationError {
            captureLock.withLock {
                if activeCaptureSessionID == sessionID {
                    _ = audioCapture.stopCapture()
                    activeCaptureSessionID = nil
                }
            }
            await client.close()
            if isSessionCurrent(sessionID) {
                clearSessionStateIfCurrent(sessionID)
                transitionState(
                    Task.isCancelled ? .idle : .error("Voice transcription cancelled."),
                    expectedSessionID: sessionID
                )
            }
        } catch {
            captureLock.withLock {
                if activeCaptureSessionID == sessionID {
                    _ = audioCapture.stopCapture()
                    activeCaptureSessionID = nil
                }
            }
            await client.close()
            guard isSessionCurrent(sessionID) else { return }
            clearSessionStateIfCurrent(sessionID)
            let scrubbed = SecretScrubber.scrub(String(describing: error), apiKey: apiKey)
            transitionState(.error(scrubbed), expectedSessionID: sessionID)
        }
    }

    private func clearSessionStateIfCurrent(_ sessionID: UInt64) {
        let continuationToFinish: AsyncStream<Data>.Continuation? = lock.withLock {
            guard currentSessionID == sessionID else { return nil }
            activeClient = nil
            let cont = frameContinuation
            frameContinuation = nil
            sessionTask = nil
            isSetupComplete = false
            endRequested = false
            frameRingBuffer.clear()
            return cont
        }
        continuationToFinish?.finish()
    }

    private func isSessionCurrent(_ sessionID: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return currentSessionID == sessionID
    }

    private func isErrorState(_ state: VoiceSessionState) -> Bool {
        if case .error = state {
            return true
        }
        return false
    }

    private func transitionState(_ newState: VoiceSessionState, expectedSessionID: UInt64? = nil) {
        let callback: (@Sendable (VoiceSessionState) -> Void)?
        lock.lock()
        if let expectedSessionID, currentSessionID != expectedSessionID {
            lock.unlock()
            return
        }
        let changed = (_state != newState)
        _state = newState
        callback = changed ? _onStateChanged : nil
        lock.unlock()

        if let callback {
            callback(newState)
        }
    }
}

private final class SessionTranscriptBox: @unchecked Sendable {
    private let lock = NSLock()
    private let pasteboardFallback: Bool
    private let diffThrottleInterval: Duration
    private let deletionGranularityProvider: @Sendable () -> DeletionGranularity
    private let textInjector: any TextInjecting

    private var differ = TranscriptDiffer()
    private var latestTranscript: String = ""
    private var pendingUninjectedInterim: String?
    private var finalizedSegments: [String] = []
    private var sawFinalTranscript = false
    private var sawCompletionSignal = false
    private var streamEndSent = false
    private var hasCompletedUtterance = false
    private var needsInterUtteranceSpace = false
    private var activeUtterancePrefix = ""
    private var didFlushFinalOutput = false
    private var lastLiveInjectionInstant: ContinuousClock.Instant?
    private let clock = ContinuousClock()

    var hasReceivedTranscript: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sawFinalTranscript || hasCompletedUtterance || !latestTranscript.isEmpty
    }

    init(
        pasteboardFallback: Bool,
        diffThrottleInterval: Duration,
        deletionGranularityProvider: @escaping @Sendable () -> DeletionGranularity,
        textInjector: any TextInjecting
    ) {
        self.pasteboardFallback = pasteboardFallback
        self.diffThrottleInterval = diffThrottleInterval
        self.deletionGranularityProvider = deletionGranularityProvider
        self.textInjector = textInjector
    }

    func markAudioStreamEndSent() {
        lock.lock()
        streamEndSent = true
        lock.unlock()
    }

    func handle(event: GeminiLiveEvent) throws -> Bool {
        switch event {
        case .setupComplete:
            return false
        case .activityStart:
            lock.lock()
            sawFinalTranscript = false
            sawCompletionSignal = false
            lock.unlock()
            return false
        case .interimTranscript(let text):
            try handleInterim(text)
            return false
        case .finalTranscript(let text, _):
            try handleFinal(text)
            return evaluateCompletionAfterEvent()
        case .generationComplete, .activityEnd, .turnComplete:
            lock.lock()
            sawCompletionSignal = true
            let done = evaluateCompletionLocked()
            lock.unlock()
            return done
        }
    }

    func flushFinalOutputIfNeeded() throws {
        lock.lock()
        if didFlushFinalOutput {
            lock.unlock()
            return
        }
        didFlushFinalOutput = true
        let fallbackPaste = pasteboardFallback
        var segments = finalizedSegments
        let trailingTranscript = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailingTranscript.isEmpty {
            VoiceTranscriptNormalizer.mergeSegment(into: &segments, incoming: trailingTranscript)
        }
        let finalText = VoiceTranscriptNormalizer.assembleFinalText(segments: segments)
        let pendingInterim = pendingUninjectedInterim
        pendingUninjectedInterim = nil
        let pendingEdit: TranscriptEdit?
        if !fallbackPaste, let pendingInterim {
            let trimmedTrailing = Self.trimmingTrailingWhitespace(pendingInterim)
            let normalizedTarget = trimmedTrailing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? ""
                : trimmedTrailing
            pendingEdit = differ.update(
                target: normalizedTarget,
                isFinal: true,
                deletionGranularity: deletionGranularityProvider()
            )
            activeUtterancePrefix = ""
        } else {
            pendingEdit = nil
        }
        lock.unlock()

        if fallbackPaste {
            if !finalText.isEmpty {
                try textInjector.pasteText(finalText)
            }
            return
        }

        if let pendingEdit, !pendingEdit.isNoOp {
            try textInjector.typeDiff(backspaceCount: pendingEdit.backspaceCount, appendText: pendingEdit.insertText)
        }
    }

    private func handleInterim(_ text: String) throws {
        lock.lock()
        sawFinalTranscript = false
        sawCompletionSignal = false
        latestTranscript = text
        if pasteboardFallback {
            lock.unlock()
            return
        }

        let committedFullText = VoiceTranscriptNormalizer.joinSegments(finalizedSegments)
        let overlap = VoiceTranscriptNormalizer.stripCommittedOverlap(
            incoming: text,
            committedFullText: committedFullText,
            lastFinalizedSegment: finalizedSegments.last
        )
        let normalizedLive = overlap.text
        let trimmed = normalizedLive.trimmingCharacters(in: .whitespacesAndNewlines)
        if needsInterUtteranceSpace {
            if !trimmed.isEmpty && !overlap.strippedOverlap {
                activeUtterancePrefix = (normalizedLive.first?.isWhitespace == true) ? "" : " "
            } else {
                activeUtterancePrefix = ""
            }
        } else {
            activeUtterancePrefix = ""
        }
        let targetText = trimmed.isEmpty ? "" : (activeUtterancePrefix + normalizedLive)

        let now = clock.now
        let canInjectNow: Bool
        if diffThrottleInterval <= .zero {
            canInjectNow = true
        } else if let last = lastLiveInjectionInstant {
            canInjectNow = (now - last) >= diffThrottleInterval
        } else {
            canInjectNow = true
        }

        if !canInjectNow {
            pendingUninjectedInterim = targetText
            lock.unlock()
            return
        }

        pendingUninjectedInterim = nil
        lastLiveInjectionInstant = now
        let edit = differ.update(
            target: targetText,
            isFinal: false,
            deletionGranularity: deletionGranularityProvider()
        )
        lock.unlock()

        if !edit.isNoOp {
            try textInjector.typeDiff(backspaceCount: edit.backspaceCount, appendText: edit.insertText)
        }
    }

    private func handleFinal(_ text: String) throws {
        lock.lock()
        let priorCommittedFullText = VoiceTranscriptNormalizer.joinSegments(finalizedSegments)
        let priorLastSegment = finalizedSegments.last
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            VoiceTranscriptNormalizer.mergeSegment(into: &finalizedSegments, incoming: trimmed)
        }
        latestTranscript = ""
        pendingUninjectedInterim = nil
        sawFinalTranscript = true

        if pasteboardFallback {
            lock.unlock()
            return
        }

        let overlap = VoiceTranscriptNormalizer.stripCommittedOverlap(
            incoming: text,
            committedFullText: priorCommittedFullText,
            lastFinalizedSegment: priorLastSegment
        )
        let normalizedLive = Self.trimmingTrailingWhitespace(overlap.text)
        let normalizedTrimmed = normalizedLive.trimmingCharacters(in: .whitespacesAndNewlines)

        let targetText: String
        if normalizedTrimmed.isEmpty {
            targetText = ""
        } else {
            if needsInterUtteranceSpace {
                if !overlap.strippedOverlap {
                    activeUtterancePrefix = (normalizedLive.first?.isWhitespace == true) ? "" : " "
                } else {
                    activeUtterancePrefix = ""
                }
            } else {
                activeUtterancePrefix = ""
            }
            targetText = activeUtterancePrefix + normalizedLive
            needsInterUtteranceSpace = false
        }
        activeUtterancePrefix = ""

        lastLiveInjectionInstant = clock.now
        let edit = differ.update(
            target: targetText,
            isFinal: true,
            deletionGranularity: deletionGranularityProvider()
        )
        lock.unlock()

        if !edit.isNoOp {
            try textInjector.typeDiff(backspaceCount: edit.backspaceCount, appendText: edit.insertText)
        }
    }

    private static func trimmingTrailingWhitespace(_ text: String) -> String {
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if text[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return String(text[..<end])
    }

    private func evaluateCompletionAfterEvent() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return evaluateCompletionLocked()
    }

    private func evaluateCompletionLocked() -> Bool {
        let utteranceComplete = sawFinalTranscript && sawCompletionSignal
        let postStreamEndDrainComplete = streamEndSent && sawCompletionSignal && hasCompletedUtterance && latestTranscript.isEmpty
        if streamEndSent && (utteranceComplete || postStreamEndDrainComplete) {
            hasCompletedUtterance = true
            return true
        }
        if utteranceComplete {
            hasCompletedUtterance = true
            if !finalizedSegments.isEmpty {
                needsInterUtteranceSpace = true
            }
            activeUtterancePrefix = ""
            sawFinalTranscript = false
            sawCompletionSignal = false
        }
        return false
    }
}
