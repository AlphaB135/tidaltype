import Foundation

public enum GeminiTranscriptionMode: String, Codable, Sendable, CaseIterable {
    case smart = "SMART"
    case verbatim = "VERBATIM"
}

public enum GeminiLiveEvent: Equatable, Sendable {
    case setupComplete
    case activityStart(audioOffset: String?)
    case activityEnd(audioOffset: String?)
    case interimTranscript(String)
    case finalTranscript(text: String, languageCode: String?)
    case generationComplete
    case turnComplete
    case goAway(timeLeft: String?)
}

public enum GeminiLiveError: Error, Equatable, Sendable {
    case notConnected
    case setupTimeout
    case setupRejected(closeCode: Int?, reason: String)
    case connectionFailed(String)
    case transportClosed(closeCode: Int?, reason: String)
    case invalidPayload(String)
}

public final class URLSessionGeminiLiveTransport: GeminiLiveTransport, @unchecked Sendable {
    /// Generous idle read timeout (5 minutes). Handshake timeout (`setupTimeout`) and post-release
    /// drain timeout (`flushTimeout`) are enforced explicitly by `GeminiLiveClient` and
    /// `VoiceTypingCoordinator`, so `URLSession` timeouts must not prematurely kill long holds.
    public static let defaultRequestTimeout: TimeInterval = 300

    /// Generous total WebSocket lifetime (60 minutes) so long push-to-talk dictations are never
    /// forcibly killed by `URLSessionConfiguration.timeoutIntervalForResource` at the 60s mark.
    public static let defaultResourceTimeout: TimeInterval = 3_600

    /// Periodic WebSocket ping interval (seconds) to keep NAT/TLS connections alive during pauses
    /// and detect half-open dead sockets promptly.
    public static let defaultPingInterval: TimeInterval = 15

    /// Bounded timeout (seconds) to wait for a WebSocket pong before treating the socket as dead
    /// and cancelling it so mid-hold reconnect can take over immediately.
    public static let defaultPingTimeout: TimeInterval = 10

    private let lock = NSLock()
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let apiKey: String
    private var closed = false
    private var pingTask: Task<Void, Never>?

    public init(
        endpointURL: URL,
        apiKey: String,
        requestTimeout: TimeInterval = URLSessionGeminiLiveTransport.defaultRequestTimeout,
        resourceTimeout: TimeInterval = URLSessionGeminiLiveTransport.defaultResourceTimeout,
        pingInterval: TimeInterval = URLSessionGeminiLiveTransport.defaultPingInterval,
        pingTimeout: TimeInterval = URLSessionGeminiLiveTransport.defaultPingTimeout
    ) {
        self.apiKey = apiKey
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        let session = URLSession(configuration: config)
        var request = URLRequest(url: endpointURL)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        let wsTask = session.webSocketTask(with: request)
        self.session = session
        self.task = wsTask
        wsTask.resume()

        if pingInterval > 0 {
            let intervalNanos = UInt64(max(0.05, pingInterval) * 1_000_000_000)
            let effectivePingTimeout = max(0.05, pingTimeout)
            let keepalive = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: intervalNanos)
                    guard !Task.isCancelled, let self, !self.isClosed() else { return }
                    let alive = await self.sendKeepalivePing(timeout: effectivePingTimeout)
                    if !alive {
                        if !Task.isCancelled && !self.isClosed() {
                            self.task.cancel(with: .abnormalClosure, reason: nil)
                        }
                        return
                    }
                }
            }
            lock.withLock {
                pingTask = keepalive
            }
        }
    }

    deinit {
        pingTask?.cancel()
    }

    public func sendText(_ text: String) async throws {
        try Task.checkCancellation()
        let currentTask = task
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await currentTask.send(.string(text))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                let scrubbed = SecretScrubber.scrub(String(describing: error), apiKey: apiKey)
                throw GeminiLiveError.connectionFailed(scrubbed)
            }
        } onCancel: {
            currentTask.cancel(with: .normalClosure, reason: nil)
        }
    }

    public func receiveText() async throws -> String {
        try Task.checkCancellation()
        let currentTask = task
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let message = try await currentTask.receive()
                switch message {
                case .string(let text):
                    return text
                case .data(let data):
                    guard let text = String(data: data, encoding: .utf8) else {
                        throw GeminiLiveError.invalidPayload("Non-UTF8 binary WebSocket frame")
                    }
                    return text
                @unknown default:
                    throw GeminiLiveError.invalidPayload("Unsupported WebSocket message frame")
                }
            } catch let liveError as GeminiLiveError {
                throw liveError
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                let rawCode = currentTask.closeCode.rawValue
                let closeCode: Int? = rawCode == 0 ? nil : rawCode
                let reason = currentTask.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? String(describing: error)
                let scrubbed = SecretScrubber.scrub(reason, apiKey: apiKey)
                throw GeminiLiveError.transportClosed(closeCode: closeCode, reason: scrubbed)
            }
        } onCancel: {
            currentTask.cancel(with: .normalClosure, reason: nil)
        }
    }

    public func close() async {
        let (alreadyClosed, pingToCancel) = lock.withLock { () -> (Bool, Task<Void, Never>?) in
            let prev = closed
            closed = true
            let existingPing = pingTask
            pingTask = nil
            return (prev, existingPing)
        }

        pingToCancel?.cancel()
        if !alreadyClosed {
            task.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }
    }

    private func isClosed() -> Bool {
        lock.withLock { closed }
    }

    private func sendKeepalivePing(timeout: TimeInterval) async -> Bool {
        guard !isClosed(), !Task.isCancelled else { return false }
        let wsTask = task
        let timeoutNanos = UInt64(timeout * 1_000_000_000)

        final class PingContinuationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Bool, Never>?
            private var resolved = false
            private var result = false

            func attach(_ cont: CheckedContinuation<Bool, Never>) {
                let immediate: Bool? = lock.withLock {
                    if resolved { return result }
                    continuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }

            func resolve(_ value: Bool) {
                let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
                    guard !resolved else { return nil }
                    resolved = true
                    result = value
                    let pending = continuation
                    continuation = nil
                    return pending
                }
                cont?.resume(returning: value)
            }
        }

        let box = PingContinuationBox()
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: timeoutNanos)
            box.resolve(false)
        }
        defer {
            timeoutTask.cancel()
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.attach(continuation)
                wsTask.sendPing { error in
                    box.resolve(error == nil)
                }
            }
        } onCancel: {
            timeoutTask.cancel()
            box.resolve(false)
        }
    }
}

public final class GeminiLiveClient: @unchecked Sendable {
    public static let defaultEndpointURL = URL(
        string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    )!
    public static let defaultModel = "models/gemini-transcribe-live-1"
    public static let maxCustomVocabularyCount = 1_000

    public typealias TransportFactory = @Sendable (_ endpointURL: URL, _ apiKey: String) -> any GeminiLiveTransport

    private let stateLock = NSLock()
    private let endpointURL: URL
    private let model: String
    private let transportFactory: TransportFactory
    private var activeTransport: (any GeminiLiveTransport)?
    private var activeAPIKey: String?

    public init(
        endpointURL: URL = GeminiLiveClient.defaultEndpointURL,
        model: String = GeminiLiveClient.defaultModel,
        transportFactory: TransportFactory? = nil
    ) {
        self.endpointURL = endpointURL
        self.model = model
        self.transportFactory = transportFactory ?? { url, apiKey in
            URLSessionGeminiLiveTransport(endpointURL: url, apiKey: apiKey)
        }
    }

    public static func prepareCustomVocabulary(_ raw: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for entry in raw {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
                if result.count >= maxCustomVocabularyCount {
                    break
                }
            }
        }
        return result
    }

    public static func buildSetupPayload(
        model: String = defaultModel,
        mode: GeminiTranscriptionMode = .smart,
        languageCodes: [String] = ["th-TH", "en-US"],
        customVocabulary: [String] = []
    ) throws -> String {
        let preparedVocab = prepareCustomVocabulary(customVocabulary)
        var transcription: [String: Any] = [
            "languageCodes": languageCodes,
            "mode": mode.rawValue,
        ]
        if !preparedVocab.isEmpty {
            transcription["customVocabulary"] = preparedVocab
        }
        let payload: [String: Any] = [
            "setup": [
                "model": model,
                "generationConfig": [
                    "responseModalities": ["TEXT"]
                ],
                "inputAudioTranscription": transcription,
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else {
            throw GeminiLiveError.invalidPayload("Failed to encode UTF-8 setup JSON")
        }
        return json
    }

    public static func buildAudioPayload(pcm16Data: Data) throws -> String {
        let b64 = pcm16Data.base64EncodedString()
        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": b64,
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else {
            throw GeminiLiveError.invalidPayload("Failed to encode audio frame JSON")
        }
        return json
    }

    public static func buildAudioStreamEndPayload() -> String {
        #"{"realtimeInput":{"audioStreamEnd":true}}"#
    }

    public static func parseServerEvents(from jsonText: String) -> [GeminiLiveEvent] {
        guard let data = jsonText.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var events: [GeminiLiveEvent] = []

        if root["setupComplete"] != nil {
            events.append(.setupComplete)
        }

        if let goAway = root["goAway"] as? [String: Any] {
            events.append(.goAway(timeLeft: goAway["timeLeft"] as? String))
        }

        if let voiceActivity = root["voiceActivity"] as? [String: Any],
           let type = voiceActivity["type"] as? String {
            let offset = voiceActivity["audioOffset"] as? String
            if type == "ACTIVITY_START" {
                events.append(.activityStart(audioOffset: offset))
            } else if type == "ACTIVITY_END" {
                events.append(.activityEnd(audioOffset: offset))
            }
        }

        if let serverContent = root["serverContent"] as? [String: Any] {
            if let interim = serverContent["interimInputTranscription"] as? [String: Any],
               let text = interim["text"] as? String {
                events.append(.interimTranscript(text))
            }
            if let final = serverContent["inputTranscription"] as? [String: Any],
               let text = final["text"] as? String {
                let lang = final["languageCode"] as? String
                events.append(.finalTranscript(text: text, languageCode: lang))
            }
            if (serverContent["generationComplete"] as? Bool) == true {
                events.append(.generationComplete)
            }
            if (serverContent["turnComplete"] as? Bool) == true {
                events.append(.turnComplete)
            }
        }

        return events
    }

    public func connect(
        apiKey: String,
        mode: GeminiTranscriptionMode = .smart,
        languageCodes: [String] = ["th-TH", "en-US"],
        customVocabulary: [String] = [],
        setupTimeout: Duration = .seconds(8)
    ) async throws {
        await close()
        try Task.checkCancellation()

        let setupJSON = try Self.buildSetupPayload(
            model: model,
            mode: mode,
            languageCodes: languageCodes,
            customVocabulary: customVocabulary
        )

        let transport = transportFactory(endpointURL, apiKey)
        stateLock.withLock {
            activeTransport = transport
            activeAPIKey = apiKey
        }

        let raceState = SetupRaceState()
        do {
            try Task.checkCancellation()
            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    try Task.checkCancellation()
                    try await transport.sendText(setupJSON)
                    while !Task.isCancelled {
                        let raw = try await transport.receiveText()
                        let events = Self.parseServerEvents(from: raw)
                        if events.contains(.setupComplete) {
                            if raceState.tryMarkCompleted() {
                                return true
                            }
                            throw GeminiLiveError.setupTimeout
                        }
                    }
                    throw CancellationError()
                }
                group.addTask {
                    try await Task.sleep(for: setupTimeout)
                    try Task.checkCancellation()
                    guard raceState.tryMarkTimedOut() else {
                        throw CancellationError()
                    }
                    await transport.close()
                    throw GeminiLiveError.setupTimeout
                }

                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch {
            await close()
            if raceState.didTimeout {
                throw GeminiLiveError.setupTimeout
            }
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            if let liveError = error as? GeminiLiveError {
                if case let .transportClosed(code, reason) = liveError {
                    throw GeminiLiveError.setupRejected(closeCode: code, reason: reason)
                }
                throw liveError
            }
            let scrubbed = SecretScrubber.scrub(String(describing: error), apiKey: apiKey)
            throw GeminiLiveError.connectionFailed(scrubbed)
        }
    }

    public func reconnect(
        apiKey: String,
        mode: GeminiTranscriptionMode = .smart,
        languageCodes: [String] = ["th-TH", "en-US"],
        customVocabulary: [String] = [],
        setupTimeout: Duration = .seconds(8),
        maxAttempts: Int = 2
    ) async throws {
        let attempts = max(1, maxAttempts)
        var lastError: Error?

        for attempt in 0..<attempts {
            try Task.checkCancellation()
            do {
                try await connect(
                    apiKey: apiKey,
                    mode: mode,
                    languageCodes: languageCodes,
                    customVocabulary: customVocabulary,
                    setupTimeout: setupTimeout
                )
                return
            } catch let liveError as GeminiLiveError {
                if case let .setupRejected(code, _) = liveError, code == 1007 {
                    throw liveError
                }
                lastError = liveError
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }

            if attempt + 1 < attempts {
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        if let lastError {
            throw lastError
        }
    }

    public func sendAudioFrame(_ pcm16Data: Data) async throws {
        guard let transport = currentTransport() else {
            throw GeminiLiveError.notConnected
        }
        let payload = try Self.buildAudioPayload(pcm16Data: pcm16Data)
        do {
            try await transport.sendText(payload)
        } catch let liveError as GeminiLiveError {
            throw liveError
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GeminiLiveError.connectionFailed(scrubError(error))
        }
    }

    public func sendAudioStreamEnd() async throws {
        guard let transport = currentTransport() else {
            throw GeminiLiveError.notConnected
        }
        do {
            try await transport.sendText(Self.buildAudioStreamEndPayload())
        } catch let liveError as GeminiLiveError {
            throw liveError
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GeminiLiveError.connectionFailed(scrubError(error))
        }
    }

    public func receiveEvents() async throws -> [GeminiLiveEvent] {
        guard let transport = currentTransport() else {
            throw GeminiLiveError.notConnected
        }
        do {
            let text = try await transport.receiveText()
            return Self.parseServerEvents(from: text)
        } catch let liveError as GeminiLiveError {
            throw liveError
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GeminiLiveError.transportClosed(closeCode: nil, reason: scrubError(error))
        }
    }

    public func close() async {
        let transport: (any GeminiLiveTransport)? = stateLock.withLock {
            let current = activeTransport
            activeTransport = nil
            return current
        }

        if let transport {
            await transport.close()
        }
    }

    private func currentTransport() -> (any GeminiLiveTransport)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeTransport
    }

    private func scrubError(_ error: Error) -> String {
        stateLock.lock()
        let key = activeAPIKey
        stateLock.unlock()
        return SecretScrubber.scrub(String(describing: error), apiKey: key)
    }
}

private final class SetupRaceState: @unchecked Sendable {
    private enum Status {
        case pending
        case completed
        case timedOut
    }

    private let lock = NSLock()
    private var status: Status = .pending

    var didTimeout: Bool {
        lock.withLock { status == .timedOut }
    }

    func tryMarkCompleted() -> Bool {
        lock.withLock {
            guard status == .pending else { return false }
            status = .completed
            return true
        }
    }

    func tryMarkTimedOut() -> Bool {
        lock.withLock {
            guard status == .pending else { return false }
            status = .timedOut
            return true
        }
    }
}
