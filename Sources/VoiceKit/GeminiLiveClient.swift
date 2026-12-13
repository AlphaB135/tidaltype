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
    private let lock = NSLock()
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let apiKey: String
    private var closed = false

    public init(
        endpointURL: URL,
        apiKey: String,
        requestTimeout: TimeInterval = 20,
        resourceTimeout: TimeInterval = 60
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
    }

    public func sendText(_ text: String) async throws {
        do {
            try await task.send(.string(text))
        } catch {
            let scrubbed = SecretScrubber.scrub(String(describing: error), apiKey: apiKey)
            throw GeminiLiveError.connectionFailed(scrubbed)
        }
    }

    public func receiveText() async throws -> String {
        let currentTask = task
        return try await withTaskCancellationHandler {
            do {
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
        let alreadyClosed = lock.withLock {
            let prev = closed
            closed = true
            return prev
        }

        if !alreadyClosed {
            task.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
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

        let transport = transportFactory(endpointURL, apiKey)
        stateLock.withLock {
            activeTransport = transport
            activeAPIKey = apiKey
        }

        let raceState = SetupRaceState()
        do {
            let setupJSON = try Self.buildSetupPayload(
                model: model,
                mode: mode,
                languageCodes: languageCodes,
                customVocabulary: customVocabulary
            )
            try await transport.sendText(setupJSON)

            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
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
            if let liveError = error as? GeminiLiveError {
                if case let .transportClosed(code, reason) = liveError {
                    throw GeminiLiveError.setupRejected(closeCode: code, reason: reason)
                }
                throw liveError
            }
            if error is CancellationError {
                throw CancellationError()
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
