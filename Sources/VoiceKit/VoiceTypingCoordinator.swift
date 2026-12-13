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
    private var activeSignalBox: SessionLoopSignalBox?
    private var captureFailure: AudioCaptureError?
    private var frameRingBuffer = PCMFrameRingBuffer()
    private var isSetupComplete = false
    private var endRequested = false
    private var capturedAnyAudio = false
    private var frameContinuation: AsyncStream<Data>.Continuation?
    private var _onBeforeCompleteBeginningSessionForTesting: (@Sendable () -> Void)?

    internal var onBeforeCompleteBeginningSessionForTesting: (@Sendable () -> Void)? {
        get {
            lock.withLock { _onBeforeCompleteBeginningSessionForTesting }
        }
        set {
            lock.withLock { _onBeforeCompleteBeginningSessionForTesting = newValue }
        }
    }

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
        let frameStream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(120)) { continuation in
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
        activeSignalBox = nil
        captureFailure = nil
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

        guard keychainStore.hasAPIKey() else {
            abortStart(errorMessage: "Gemini API key is not configured.")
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
                    try audioCapture.startCapture(
                        onFrame: { [weak self] frame in
                            self?.handleCapturedFrame(frame, sessionID: mySessionID)
                        },
                        onError: { [weak self] error in
                            self?.handleCaptureError(error, sessionID: mySessionID)
                        }
                    )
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
                let scrubbed = SecretScrubber.scrub(String(describing: error))
                abortStart(errorMessage: scrubbed)
                return
            }
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runLiveSession(
                sessionID: mySessionID,
                keychainStore: keychainStore,
                initialAuthStatus: authStatus,
                customVocabulary: customVocabulary,
                pasteboardFallback: pasteboardFallback,
                frameStream: frameStream,
                permissionChecker: permissionChecker,
                audioCapture: audioCapture,
                textInjector: textInjector
            )
        }

        let beforeAttachHook = lock.withLock { _onBeforeCompleteBeginningSessionForTesting }
        beforeAttachHook?()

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
        let signalBoxToFinish: SessionLoopSignalBox?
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
        signalBoxToFinish = activeSignalBox
        activeSignalBox = nil
        captureFailure = nil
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
        signalBoxToFinish?.finish()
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
            if activeTask == nil, startingSessionID == activeID {
                pendingStartID = activeID
            }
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

    private func handleCaptureError(_ error: AudioCaptureError, sessionID: UInt64) {
        let signalBox: SessionLoopSignalBox? = lock.withLock {
            guard currentSessionID == sessionID, !endRequested else { return nil }
            if captureFailure == nil {
                captureFailure = error
            }
            return activeSignalBox
        }
        signalBox?.signalCaptureError(error)
    }

    private static func readAPIKeyAsync(from keychainStore: any KeychainStoring) async throws -> String? {
        try Task.checkCancellation()

        final class ReadContinuationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<String?, Error>?
            private var outcome: Result<String?, Error>?

            var isResolved: Bool {
                lock.withLock { outcome != nil }
            }

            func attach(_ cont: CheckedContinuation<String?, Error>) {
                let immediate: Result<String?, Error>? = lock.withLock {
                    if let existing = outcome { return existing }
                    continuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(with: immediate)
                }
            }

            func resolve(_ result: Result<String?, Error>) {
                let pending: CheckedContinuation<String?, Error>? = lock.withLock {
                    guard outcome == nil else { return nil }
                    outcome = result
                    let cont = continuation
                    continuation = nil
                    return cont
                }
                pending?.resume(with: result)
            }
        }

        let box = ReadContinuationBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.attach(continuation)
                DispatchQueue.global(qos: .userInitiated).async {
                    guard !box.isResolved else { return }
                    do {
                        let key = try keychainStore.readAPIKey()
                        box.resolve(.success(key))
                    } catch {
                        box.resolve(.failure(error))
                    }
                }
            }
        } onCancel: {
            box.resolve(.failure(CancellationError()))
        }
    }

    private func runLiveSession(
        sessionID: UInt64,
        keychainStore: any KeychainStoring,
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

        let stateBox = SessionTranscriptBox(
            pasteboardFallback: pasteboardFallback,
            diffThrottleInterval: diffThrottleInterval,
            deletionGranularityProvider: deletionGranularityProvider,
            textInjector: textInjector
        )

        var resolvedAPIKey: String?
        do {
            if initialAuthStatus == .notDetermined {
                let granted = await permissionChecker.requestAccess()
                try Task.checkCancellation()
                guard isSessionCurrent(sessionID) else { return }
                guard granted else {
                    clearSessionStateIfCurrent(sessionID)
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
                    try audioCapture.startCapture(
                        onFrame: { [weak self] frame in
                            self?.handleCapturedFrame(frame, sessionID: sessionID)
                        },
                        onError: { [weak self] error in
                            self?.handleCaptureError(error, sessionID: sessionID)
                        }
                    )
                    activeCaptureSessionID = sessionID
                    return true
                }
                guard started else {
                    await client.close()
                    clearSessionStateIfCurrent(sessionID)
                    transitionState(.idle, expectedSessionID: sessionID)
                    return
                }
            }

            let apiKey: String
            do {
                guard let readKey = try await Self.readAPIKeyAsync(from: keychainStore), !readKey.isEmpty else {
                    captureLock.withLock {
                        if activeCaptureSessionID == sessionID {
                            _ = audioCapture.stopCapture()
                            activeCaptureSessionID = nil
                        }
                    }
                    if isSessionCurrent(sessionID) {
                        clearSessionStateIfCurrent(sessionID)
                        transitionState(.error("Gemini API key is not configured."), expectedSessionID: sessionID)
                    }
                    return
                }
                apiKey = readKey
                resolvedAPIKey = readKey
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                captureLock.withLock {
                    if activeCaptureSessionID == sessionID {
                        _ = audioCapture.stopCapture()
                        activeCaptureSessionID = nil
                    }
                }
                if isSessionCurrent(sessionID) {
                    clearSessionStateIfCurrent(sessionID)
                    transitionState(
                        .error(SecretScrubber.scrub(error.localizedDescription)),
                        expectedSessionID: sessionID
                    )
                }
                return
            }

            try Task.checkCancellation()
            guard isSessionCurrent(sessionID) else { return }

            if let preConnectCaptureError = lock.withLock({ captureFailure }) {
                throw preConnectCaptureError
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

            let signalBox = SessionLoopSignalBox(maxBufferedFrames: 120)
            let (preSetupFrames, alreadyEnded, preLoopCaptureError) = lock.withLock { () -> ([Data], Bool, AudioCaptureError?) in
                isSetupComplete = true
                activeSignalBox = signalBox
                let drained = frameRingBuffer.drainAll()
                let ended = endRequested
                return (drained, ended, captureFailure)
            }

            let forwardTask = Task {
                for await frame in frameStream {
                    signalBox.pushAudioFrame(frame)
                }
                signalBox.markAudioEnded()
            }
            defer {
                lock.withLock {
                    if activeSignalBox === signalBox {
                        activeSignalBox = nil
                    }
                }
                forwardTask.cancel()
                signalBox.finish()
            }

            if let preLoopCaptureError {
                await client.close()
                throw preLoopCaptureError
            }

            transitionState(alreadyEnded ? .finishing : .listening, expectedSessionID: sessionID)

            func spawnReceiveTask(generation: UInt64) -> Task<Void, Error> {
                Task {
                    do {
                        while !Task.isCancelled {
                            let events = try await client.receiveEvents()
                            for event in events {
                                if case .goAway = event {
                                    signalBox.signalGoAway(generation: generation)
                                    continue
                                }
                                let shouldStop = try stateBox.handle(event: event)
                                if shouldStop {
                                    return
                                }
                            }
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if !stateBox.isAudioStreamEndSent {
                            signalBox.signalInterrupt(generation: generation, error: error)
                        }
                        throw error
                    }
                }
            }

            var transportGeneration: UInt64 = 1
            var midHoldReconnectCount = 0
            let maxMidHoldReconnects = 10
            var transportClosedAfterEnd = false
            var activeReceiveTask = spawnReceiveTask(generation: transportGeneration)
            defer {
                activeReceiveTask.cancel()
            }

            func performMidHoldReconnect(failedFrame: Data?) async throws {
                midHoldReconnectCount += 1
                transportGeneration &+= 1
                let nextGeneration = transportGeneration

                activeReceiveTask.cancel()
                await client.close()
                _ = await activeReceiveTask.result

                try Task.checkCancellation()
                guard isSessionCurrent(sessionID) else { return }

                try stateBox.commitInFlightUtteranceForReconnect()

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

                activeReceiveTask = spawnReceiveTask(generation: nextGeneration)
                if let failedFrame {
                    try await client.sendAudioFrame(failedFrame)
                }
            }

            do {
                for frame in preSetupFrames {
                    try Task.checkCancellation()
                    guard isSessionCurrent(sessionID) else { break }
                    do {
                        try await client.sendAudioFrame(frame)
                    } catch {
                        if !Task.isCancelled,
                           isSessionCurrent(sessionID),
                           !isEndRequested(sessionID),
                           Self.isRetryableMidHoldError(error),
                           midHoldReconnectCount < maxMidHoldReconnects {
                            try await performMidHoldReconnect(failedFrame: frame)
                        } else {
                            throw error
                        }
                    }
                }

                streamingLoop: while !Task.isCancelled && isSessionCurrent(sessionID) {
                    let action = await signalBox.nextAction(currentGeneration: transportGeneration)
                    switch action {
                    case .cancelled, .audioEnded:
                        break streamingLoop
                    case let .captureFailed(captureError):
                        throw captureError
                    case .serverGoAway:
                        guard !isEndRequested(sessionID) else { continue }
                        guard midHoldReconnectCount < maxMidHoldReconnects else { continue }
                        try await performMidHoldReconnect(failedFrame: nil)
                    case let .transportInterrupted(error):
                        if isEndRequested(sessionID) {
                            transportClosedAfterEnd = true
                            break streamingLoop
                        }
                        guard Self.isRetryableMidHoldError(error), midHoldReconnectCount < maxMidHoldReconnects else {
                            throw error
                        }
                        try await performMidHoldReconnect(failedFrame: nil)
                    case let .audioFrame(frame):
                        do {
                            try await client.sendAudioFrame(frame)
                        } catch {
                            if Task.isCancelled || !isSessionCurrent(sessionID) {
                                throw error
                            }
                            if !isEndRequested(sessionID),
                               Self.isRetryableMidHoldError(error),
                               midHoldReconnectCount < maxMidHoldReconnects {
                                try await performMidHoldReconnect(failedFrame: frame)
                            } else {
                                throw error
                            }
                        }
                    }
                }

                try Task.checkCancellation()
                guard isSessionCurrent(sessionID) else {
                    activeReceiveTask.cancel()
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
                    activeReceiveTask.cancel()
                    await client.close()
                    return
                }

                if !transportClosedAfterEnd {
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
                                activeReceiveTask.cancel()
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
                        activeReceiveTask.cancel()
                        await client.close()
                        return
                    }
                    stateBox.markAudioStreamEndSent()
                    try await client.sendAudioStreamEnd()
                } else {
                    stateBox.markAudioStreamEndSent()
                }
            } catch {
                activeReceiveTask.cancel()
                await client.close()
                _ = await activeReceiveTask.result
                throw error
            }

            final class FlushTimeoutFlag: @unchecked Sendable {
                private let lock = NSLock()
                private var timedOut = false
                func markTimedOut() { lock.withLock { timedOut = true } }
                var didTimeout: Bool { lock.withLock { timedOut } }
            }

            let drainTask = activeReceiveTask
            let flushTimeoutFlag = FlushTimeoutFlag()
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await withTaskCancellationHandler {
                            try await drainTask.value
                        } onCancel: {
                            drainTask.cancel()
                        }
                    }
                    group.addTask {
                        try await Task.sleep(for: self.flushTimeout)
                        try Task.checkCancellation()
                        flushTimeoutFlag.markTimedOut()
                        drainTask.cancel()
                        await client.close()
                    }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
            } catch is CancellationError {
                // Bounded drain timeout or explicit cancel; handled below.
            } catch let liveError as GeminiLiveError {
                if flushTimeoutFlag.didTimeout {
                    // Timeout-triggered client.close() unblocked drainTask before cancellation landed.
                } else if case .transportClosed = liveError, stateBox.hasReceivedTranscript {
                    // Server closed cleanly after delivering transcript.
                } else {
                    throw liveError
                }
            } catch {
                if flushTimeoutFlag.didTimeout {
                    // Timeout-triggered close raced with drainTask error.
                } else {
                    throw error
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
            if !Task.isCancelled && stateBox.hasReceivedTranscript {
                // Preserve already-transcribed text (especially in pasteboard mode) even if
                // reconnect failed permanently due to an offline network.
                try? stateBox.flushFinalOutputIfNeeded()
            }
            clearSessionStateIfCurrent(sessionID)
            let scrubbed = SecretScrubber.scrub(String(describing: error), apiKey: resolvedAPIKey)
            transitionState(.error(scrubbed), expectedSessionID: sessionID)
        }
    }

    private func isEndRequested(_ sessionID: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return currentSessionID == sessionID && endRequested
    }

    private static func isRetryableMidHoldError(_ error: Error) -> Bool {
        if error is CancellationError {
            return false
        }
        guard let liveError = error as? GeminiLiveError else {
            return false
        }
        switch liveError {
        case .connectionFailed, .setupTimeout, .notConnected:
            return true
        case let .transportClosed(closeCode, _):
            // Do not blindly retry non-recoverable protocol / auth policy rejections.
            if let code = closeCode, code == 1003 || code == 1007 || code == 1008 {
                return false
            }
            return true
        case let .setupRejected(closeCode, _):
            if let code = closeCode, code == 1003 || code == 1007 || code == 1008 {
                return false
            }
            return true
        case .invalidPayload:
            return false
        }
    }

    private func clearSessionStateIfCurrent(_ sessionID: UInt64) {
        let continuationToFinish: AsyncStream<Data>.Continuation? = lock.withLock {
            guard currentSessionID == sessionID else { return nil }
            activeClient = nil
            activeSignalBox = nil
            captureFailure = nil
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

private enum SessionLoopAction: Sendable {
    case audioFrame(Data)
    case audioEnded
    case serverGoAway
    case transportInterrupted(any Error)
    case captureFailed(AudioCaptureError)
    case cancelled
}

/// Control-plane + bounded audio-frame multiplexer for `VoiceTypingCoordinator.runLiveSession`.
/// High-frequency audio frames are bounded independently so they can NEVER evict or delay
/// `.serverGoAway`, `.transportInterrupted`, `.captureFailed`, or `.audioEnded` control signals.
private final class SessionLoopSignalBox: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBufferedFrames: Int
    private var audioFrames: [Data] = []
    private var audioEnded = false
    private var pendingGoAwayGeneration: UInt64?
    private var pendingInterrupt: (generation: UInt64, error: any Error)?
    private var pendingCaptureError: AudioCaptureError?
    private var finished = false
    private var cancelled = false
    private var waiter: CheckedContinuation<SessionLoopAction, Never>?
    private var waiterGeneration: UInt64 = 0

    init(maxBufferedFrames: Int = 120) {
        self.maxBufferedFrames = max(1, maxBufferedFrames)
    }

    func pushAudioFrame(_ frame: Data) {
        let wake: (CheckedContinuation<SessionLoopAction, Never>, SessionLoopAction)? = lock.withLock {
            guard !finished && !cancelled else { return nil }
            if audioFrames.count >= maxBufferedFrames {
                audioFrames.removeFirst()
            }
            audioFrames.append(frame)
            return wakeWaiterLocked()
        }
        wake?.0.resume(returning: wake!.1)
    }

    func markAudioEnded() {
        let wake: (CheckedContinuation<SessionLoopAction, Never>, SessionLoopAction)? = lock.withLock {
            audioEnded = true
            return wakeWaiterLocked()
        }
        wake?.0.resume(returning: wake!.1)
    }

    func signalGoAway(generation: UInt64) {
        let wake: (CheckedContinuation<SessionLoopAction, Never>, SessionLoopAction)? = lock.withLock {
            if let existing = pendingGoAwayGeneration, existing >= generation {
                return nil
            }
            pendingGoAwayGeneration = generation
            return wakeWaiterLocked()
        }
        wake?.0.resume(returning: wake!.1)
    }

    func signalInterrupt(generation: UInt64, error: any Error) {
        let wake: (CheckedContinuation<SessionLoopAction, Never>, SessionLoopAction)? = lock.withLock {
            if let existing = pendingInterrupt, existing.generation > generation {
                return nil
            }
            pendingInterrupt = (generation, error)
            return wakeWaiterLocked()
        }
        wake?.0.resume(returning: wake!.1)
    }

    func signalCaptureError(_ error: AudioCaptureError) {
        let wake: (CheckedContinuation<SessionLoopAction, Never>, SessionLoopAction)? = lock.withLock {
            if pendingCaptureError == nil {
                pendingCaptureError = error
            }
            return wakeWaiterLocked()
        }
        wake?.0.resume(returning: wake!.1)
    }

    func finish() {
        let pending: CheckedContinuation<SessionLoopAction, Never>? = lock.withLock {
            finished = true
            let w = waiter
            waiter = nil
            return w
        }
        pending?.resume(returning: .cancelled)
    }

    func nextAction(currentGeneration: UInt64) async -> SessionLoopAction {
        if Task.isCancelled { return .cancelled }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: SessionLoopAction? = lock.withLock {
                    if let action = dequeueLocked(currentGeneration: currentGeneration) {
                        return action
                    }
                    waiter = continuation
                    waiterGeneration = currentGeneration
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            self.cancelWaiter()
        }
    }

    private func cancelWaiter() {
        let pending: CheckedContinuation<SessionLoopAction, Never>? = lock.withLock {
            cancelled = true
            let w = waiter
            waiter = nil
            return w
        }
        pending?.resume(returning: .cancelled)
    }

    private func wakeWaiterLocked() -> (CheckedContinuation<SessionLoopAction, Never>, SessionLoopAction)? {
        guard let w = waiter else { return nil }
        guard let action = dequeueLocked(currentGeneration: waiterGeneration) else { return nil }
        waiter = nil
        return (w, action)
    }

    private func dequeueLocked(currentGeneration: UInt64) -> SessionLoopAction? {
        if cancelled || finished {
            return .cancelled
        }
        // Strict priority: control signals always preempt queued audio frames.
        if let captureError = pendingCaptureError {
            pendingCaptureError = nil
            return .captureFailed(captureError)
        }
        if let interrupt = pendingInterrupt {
            pendingInterrupt = nil
            if interrupt.generation == currentGeneration {
                return .transportInterrupted(interrupt.error)
            }
        }
        if let goAwayGen = pendingGoAwayGeneration {
            pendingGoAwayGeneration = nil
            if goAwayGen == currentGeneration {
                return .serverGoAway
            }
        }
        if !audioFrames.isEmpty {
            return .audioFrame(audioFrames.removeFirst())
        }
        if audioEnded {
            return .audioEnded
        }
        return nil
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
    private var lastInjectedLiveTarget: String = ""
    private var finalizedSegments: [String] = []
    private var sawFinalTranscript = false
    private var sawCompletionSignal = false
    private var hasActiveUnfinalizedSpeech = false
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
        return sawFinalTranscript || hasCompletedUtterance || !latestTranscript.isEmpty || !finalizedSegments.isEmpty
    }

    var isAudioStreamEndSent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return streamEndSent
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

    /// Commits any in-flight interim transcript before reconnecting mid-hold so the fresh
    /// WebSocket appends after already-spoken text instead of backspacing or dropping it.
    func commitInFlightUtteranceForReconnect() throws {
        lock.lock()
        let trailing = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailing.isEmpty {
            VoiceTranscriptNormalizer.mergeSegment(into: &finalizedSegments, incoming: trailing)
        }
        latestTranscript = ""
        let pendingInterim = pendingUninjectedInterim
        pendingUninjectedInterim = nil

        let pendingEdit: TranscriptEdit?
        if !pasteboardFallback {
            if let liveSource = pendingInterim ?? (lastInjectedLiveTarget.isEmpty ? nil : lastInjectedLiveTarget) {
                let trimmedTrailing = Self.trimmingTrailingWhitespace(liveSource)
                let normalizedTarget = trimmedTrailing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? ""
                    : trimmedTrailing
                pendingEdit = differ.update(
                    target: normalizedTarget,
                    isFinal: true,
                    deletionGranularity: deletionGranularityProvider()
                )
            } else {
                differ.reset()
                pendingEdit = nil
            }
            lastInjectedLiveTarget = ""
        } else {
            pendingEdit = nil
        }

        if !finalizedSegments.isEmpty {
            needsInterUtteranceSpace = true
            hasCompletedUtterance = true
        }
        activeUtterancePrefix = ""
        sawFinalTranscript = false
        sawCompletionSignal = false
        hasActiveUnfinalizedSpeech = false
        lock.unlock()

        if let pendingEdit, !pendingEdit.isNoOp {
            try textInjector.typeDiff(backspaceCount: pendingEdit.backspaceCount, appendText: pendingEdit.insertText)
        }
    }

    func handle(event: GeminiLiveEvent) throws -> Bool {
        switch event {
        case .setupComplete, .goAway:
            return false
        case .activityStart:
            lock.lock()
            sawFinalTranscript = false
            sawCompletionSignal = false
            hasActiveUnfinalizedSpeech = true
            lock.unlock()
            return false
        case .interimTranscript(let text):
            try handleInterim(text)
            return false
        case .finalTranscript(let text, _):
            try handleFinal(text)
            return evaluateCompletionAfterEvent()
        case .activityEnd:
            lock.lock()
            sawCompletionSignal = true
            let done = evaluateCompletionLocked(isTurnOrGenerationComplete: false)
            lock.unlock()
            return done
        case .generationComplete, .turnComplete:
            lock.lock()
            sawCompletionSignal = true
            let done = evaluateCompletionLocked(isTurnOrGenerationComplete: true)
            hasActiveUnfinalizedSpeech = false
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
            lastInjectedLiveTarget = ""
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
        lastInjectedLiveTarget = targetText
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
        hasActiveUnfinalizedSpeech = false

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
        lastInjectedLiveTarget = ""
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
        return evaluateCompletionLocked(isTurnOrGenerationComplete: false)
    }

    private func evaluateCompletionLocked(isTurnOrGenerationComplete: Bool = false) -> Bool {
        let utteranceComplete = sawFinalTranscript && sawCompletionSignal
        let postStreamEndDrainComplete =
            streamEndSent &&
            isTurnOrGenerationComplete &&
            hasCompletedUtterance &&
            latestTranscript.isEmpty &&
            !hasActiveUnfinalizedSpeech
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
            hasActiveUnfinalizedSpeech = false
        }
        return false
    }
}
