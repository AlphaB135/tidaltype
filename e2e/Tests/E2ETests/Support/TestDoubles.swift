@preconcurrency import AVFoundation
import CryptoKit
import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import Network
import VoiceKit

// MARK: - TextInjecting Spy

public enum InjectedOperation: Equatable, Sendable {
    case replaceWord(backspaceCount: Int, text: String)
    case typeDiff(backspaceCount: Int, appendText: String)
    case pasteText(String)
}

public final class SpyTextInjector: TextInjecting, @unchecked Sendable {
    private let lock = NSLock()
    private var _operations: [InjectedOperation] = []

    public init() {}

    public var operations: [InjectedOperation] {
        lock.lock()
        defer { lock.unlock() }
        return _operations
    }

    public func replaceWord(backspaceCount: Int, text: String) throws {
        lock.lock()
        _operations.append(.replaceWord(backspaceCount: backspaceCount, text: text))
        lock.unlock()
    }

    public func typeDiff(backspaceCount: Int, appendText: String) throws {
        lock.lock()
        _operations.append(.typeDiff(backspaceCount: backspaceCount, appendText: appendText))
        lock.unlock()
    }

    public func pasteText(_ text: String) throws {
        lock.lock()
        _operations.append(.pasteText(text))
        lock.unlock()
    }

    public func renderedText() -> String {
        lock.lock()
        let ops = _operations
        lock.unlock()

        var chars: [Character] = []
        for op in ops {
            switch op {
            case .replaceWord(let backspaces, let text), .typeDiff(let backspaces, let text):
                if backspaces > 0 {
                    chars.removeLast(min(backspaces, chars.count))
                }
                chars.append(contentsOf: text)
            case .pasteText(let text):
                chars.append(contentsOf: text)
            }
        }
        return String(chars)
    }

    public func reset() {
        lock.lock()
        _operations.removeAll()
        lock.unlock()
    }
}

// MARK: - InputSourceControlling Mock

public final class MockInputSourceController: InputSourceControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Language?
    private let thaiInstalled: Bool
    private let englishInstalled: Bool
    private var _switchHistory: [Language] = []

    public init(
        initialLanguage: Language? = .english,
        thaiInstalled: Bool = true,
        englishInstalled: Bool = true
    ) {
        self.current = initialLanguage
        self.thaiInstalled = thaiInstalled
        self.englishInstalled = englishInstalled
    }

    public var switchHistory: [Language] {
        lock.lock()
        defer { lock.unlock() }
        return _switchHistory
    }

    public func currentLanguage() -> Language? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    public func selectLanguage(_ language: Language) throws {
        lock.lock()
        current = language
        _switchHistory.append(language)
        lock.unlock()
    }

    public func installedRequiredLanguages() -> (thai: Bool, english: Bool) {
        (thaiInstalled, englishInstalled)
    }
}

// MARK: - KeychainStoring In-Memory Double

public final class InMemoryKeychainStore: KeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    public init(initialValue: String? = nil) {
        self.value = initialValue
    }

    public func readAPIKey() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func saveAPIKey(_ key: String) throws {
        lock.lock()
        value = key
        lock.unlock()
    }

    public func deleteAPIKey() throws {
        lock.lock()
        value = nil
        lock.unlock()
    }
}

// MARK: - GeminiLiveTransport Mock

public actor MockGeminiLiveTransport: GeminiLiveTransport {
    public private(set) var sentMessages: [String] = []
    private var inboundQueue: [Result<String, Error>] = []
    public private(set) var isClosed = false

    public init(queuedResponses: [String] = []) {
        self.inboundQueue = queuedResponses.map { .success($0) }
    }

    public func enqueueResponse(_ text: String) {
        inboundQueue.append(.success(text))
    }

    public func enqueueError(_ error: Error) {
        inboundQueue.append(.failure(error))
    }

    public func sendText(_ text: String) async throws {
        if isClosed {
            throw CancellationError()
        }
        sentMessages.append(text)
    }

    public func receiveText() async throws -> String {
        if inboundQueue.isEmpty {
            throw EOFError()
        }
        let next = inboundQueue.removeFirst()
        return try next.get()
    }

    public func close() async {
        isClosed = true
    }

    public struct EOFError: Error, Sendable {}
}

// MARK: - CharacterDistanceProviding Fixed Double

public struct FixedCharacterDistanceProvider: CharacterDistanceProviding {
    public struct ScalarPair: Hashable, Sendable {
        public let from: UInt32
        public let to: UInt32

        public init(_ from: Unicode.Scalar, _ to: Unicode.Scalar) {
            self.from = from.value
            self.to = to.value
        }
    }

    private let overrides: [ScalarPair: Double]
    private let defaultSubstitutionCost: Double

    public init(
        overrides: [ScalarPair: Double] = [:],
        defaultSubstitutionCost: Double = 1.0
    ) {
        self.overrides = overrides
        self.defaultSubstitutionCost = defaultSubstitutionCost
    }

    public func distance(from a: Unicode.Scalar, to b: Unicode.Scalar) -> Double {
        if a == b {
            return 0.0
        }
        return overrides[ScalarPair(a, b)] ?? defaultSubstitutionCost
    }
}

// MARK: - Synthetic PCM16 Fixture & RIFF WAVE Parser

public enum SyntheticPCMFixtureError: Error, Sendable, Equatable {
    case invalidHeader
    case missingDataChunk
    case unsupportedFormat
}

public struct ExtractedWavePCM: Sendable, Equatable {
    public let pcmData: Data
    public let detectedFLLRChunk: Bool
}

public enum SyntheticPCMFixture {
    public static let sampleRate: Int = 16_000
    public static let bytesPerSample: Int = 2
    public static let bytesPer100msFrame: Int = 3_200

    public static func makeSineFrames(durationMs: Int, frequencyHz: Double = 440.0) -> [Data] {
        let totalSamples = max(0, (sampleRate * durationMs) / 1_000)
        var pcm = Data(capacity: totalSamples * bytesPerSample)
        for idx in 0..<totalSamples {
            let phase = (2.0 * Double.pi * frequencyHz * Double(idx)) / Double(sampleRate)
            let sample = Int16(clamping: Int((sin(phase) * 12_000.0).rounded()))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }

        var frames: [Data] = []
        var offset = 0
        while offset < pcm.count {
            let end = min(offset + bytesPer100msFrame, pcm.count)
            frames.append(Data(pcm[offset..<end]))
            offset = end
        }
        return frames
    }

    public static func makeSilenceBytes(ms: Int) -> Data {
        let count = max(0, (sampleRate * bytesPerSample * ms) / 1_000)
        return Data(count: count)
    }

    public static func makeRIFFWaveWithFLLR(pcmData: Data, fllrBytes: Int = 4_044) -> Data {
        var fmtPayload = Data()
        appendUInt16LE(1, to: &fmtPayload)         // PCM
        appendUInt16LE(1, to: &fmtPayload)         // Mono
        appendUInt32LE(UInt32(sampleRate), to: &fmtPayload)
        appendUInt32LE(UInt32(sampleRate * bytesPerSample), to: &fmtPayload)
        appendUInt16LE(UInt16(bytesPerSample), to: &fmtPayload)
        appendUInt16LE(16, to: &fmtPayload)        // Bits per sample

        var body = Data("WAVE".utf8)

        if fllrBytes > 0 {
            body.append(contentsOf: "FLLR".utf8)
            appendUInt32LE(UInt32(fllrBytes), to: &body)
            body.append(Data(count: fllrBytes))
            if fllrBytes % 2 == 1 {
                body.append(0)
            }
        }

        body.append(contentsOf: "fmt ".utf8)
        appendUInt32LE(UInt32(fmtPayload.count), to: &body)
        body.append(fmtPayload)

        body.append(contentsOf: "data".utf8)
        appendUInt32LE(UInt32(pcmData.count), to: &body)
        body.append(pcmData)
        if pcmData.count % 2 == 1 {
            body.append(0)
        }

        var riff = Data("RIFF".utf8)
        appendUInt32LE(UInt32(body.count), to: &riff)
        riff.append(body)
        return riff
    }

    public static func extractPCM(fromWaveData data: Data) throws -> ExtractedWavePCM {
        guard data.count >= 12,
              String(data: data[0..<4], encoding: .ascii) == "RIFF",
              String(data: data[8..<12], encoding: .ascii) == "WAVE" else {
            throw SyntheticPCMFixtureError.invalidHeader
        }

        var offset = 12
        var sawFLLR = false
        var verifiedFmt = false

        while offset + 8 <= data.count {
            let chunkID = String(data: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(data, at: offset + 4))
            let payloadStart = offset + 8
            let payloadEnd = payloadStart + chunkSize
            guard payloadEnd <= data.count else {
                throw SyntheticPCMFixtureError.invalidHeader
            }

            if chunkID == "FLLR" {
                sawFLLR = true
            } else if chunkID == "fmt " {
                guard chunkSize >= 16 else {
                    throw SyntheticPCMFixtureError.unsupportedFormat
                }
                let audioFormat = readUInt16LE(data, at: payloadStart)
                let channels = readUInt16LE(data, at: payloadStart + 2)
                let rate = readUInt32LE(data, at: payloadStart + 4)
                let bits = readUInt16LE(data, at: payloadStart + 14)
                guard audioFormat == 1, channels == 1, rate == UInt32(sampleRate), bits == 16 else {
                    throw SyntheticPCMFixtureError.unsupportedFormat
                }
                verifiedFmt = true
            } else if chunkID == "data" {
                guard verifiedFmt else {
                    throw SyntheticPCMFixtureError.unsupportedFormat
                }
                return ExtractedWavePCM(
                    pcmData: Data(data[payloadStart..<payloadEnd]),
                    detectedFLLRChunk: sawFLLR
                )
            }

            offset = payloadEnd + (chunkSize % 2)
        }

        throw SyntheticPCMFixtureError.missingDataChunk
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

// MARK: - NWListener Loopback RFC 6455 Mock Gemini Live Server

public final class MockGeminiLiveServer: @unchecked Sendable {
    public struct ScriptedResponse: Sendable {
        public let interimTranscripts: [String]
        public let finalTranscript: String
        public let languageCode: String?

        public init(
            interimTranscripts: [String] = ["Hello", "Hello, TidalType"],
            finalTranscript: String = "Hello, TidalType.",
            languageCode: String? = "en"
        ) {
            self.interimTranscripts = interimTranscripts
            self.finalTranscript = finalTranscript
            self.languageCode = languageCode
        }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.tidaltype.e2e.mock-gemini-server")
    private var listener: NWListener?
    private var activeConnections: [NWConnection] = []
    private let scriptedResponse: ScriptedResponse
    private let closeOnMalformedJSON: Bool

    private var _port: UInt16 = 0
    private var _requestHeaders: [String: String] = [:]
    private var _requestPath: String = ""
    private var _receivedSetupJSONs: [String] = []
    private var _receivedCustomVocabularyCount: Int?
    private var _receivedAudioFrameCount: Int = 0
    private var _receivedAudioStreamEnd: Bool = false

    public init(
        scriptedResponse: ScriptedResponse = .init(),
        closeOnMalformedJSON: Bool = false
    ) {
        self.scriptedResponse = scriptedResponse
        self.closeOnMalformedJSON = closeOnMalformedJSON
    }

    public var port: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return _port
    }

    public var webSocketURL: URL {
        URL(string: "ws://127.0.0.1:\(port)/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
    }

    public var requestHeaders: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return _requestHeaders
    }

    public var requestPath: String {
        lock.lock()
        defer { lock.unlock() }
        return _requestPath
    }

    public var receivedSetupJSONs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _receivedSetupJSONs
    }

    public var receivedCustomVocabularyCount: Int? {
        lock.lock()
        defer { lock.unlock() }
        return _receivedCustomVocabularyCount
    }

    public var receivedAudioFrameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _receivedAudioFrameCount
    }

    public var receivedAudioStreamEnd: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _receivedAudioStreamEnd
    }

    public func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        let nwListener = try NWListener(using: params, on: .any)
        lock.withLock {
            self.listener = nwListener
        }

        return try await withCheckedThrowingContinuation { continuation in
            let resumed = ResumeOnceFlag()
            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let assignedPort = nwListener.port?.rawValue {
                        self.lock.lock()
                        self._port = assignedPort
                        self.lock.unlock()
                        if resumed.tryClaim() {
                            continuation.resume(returning: assignedPort)
                        }
                    }
                case .failed(let error):
                    if resumed.tryClaim() {
                        continuation.resume(throwing: error)
                    }
                case .cancelled:
                    if resumed.tryClaim() {
                        continuation.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] connection in
                self?.handleNewConnection(connection)
            }

            nwListener.start(queue: self.queue)
        }
    }

    public func stop() {
        lock.lock()
        let currentListener = listener
        let conns = activeConnections
        listener = nil
        activeConnections.removeAll()
        lock.unlock()

        for conn in conns {
            conn.cancel()
        }
        currentListener?.cancel()
    }

    private func handleNewConnection(_ connection: NWConnection) {
        lock.lock()
        activeConnections.append(connection)
        lock.unlock()

        connection.start(queue: queue)
        let buffer = ConnectionBuffer()
        receiveHTTPUpgrade(connection: connection, buffer: buffer)
    }

    private func receiveHTTPUpgrade(connection: NWConnection, buffer: ConnectionBuffer) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data {
                buffer.data.append(data)
            }
            if let separatorRange = buffer.data.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buffer.data[..<separatorRange.lowerBound]
                let leftover = Data(buffer.data[separatorRange.upperBound...])
                buffer.data = leftover

                guard let headerText = String(data: headerData, encoding: .utf8),
                      let acceptKey = self.parseHandshakeHeaders(headerText) else {
                    connection.cancel()
                    return
                }

                let response = [
                    "HTTP/1.1 101 Switching Protocols",
                    "Upgrade: websocket",
                    "Connection: Upgrade",
                    "Sec-WebSocket-Accept: \(acceptKey)",
                    "",
                    "",
                ].joined(separator: "\r\n")

                connection.send(content: Data(response.utf8), completion: .contentProcessed { sendErr in
                    if sendErr != nil {
                        connection.cancel()
                        return
                    }
                    self.processBufferedFrames(connection: connection, buffer: buffer)
                    self.receiveWebSocketBytes(connection: connection, buffer: buffer)
                })
                return
            }

            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.receiveHTTPUpgrade(connection: connection, buffer: buffer)
        }
    }

    private func parseHandshakeHeaders(_ headerText: String) -> String? {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        if parts.count >= 2 {
            lock.lock()
            _requestPath = String(parts[1])
            lock.unlock()
        }

        var headers: [String: String] = [:]
        var webSocketKey: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
            if name == "sec-websocket-key" {
                webSocketKey = value
            }
        }

        lock.lock()
        _requestHeaders = headers
        lock.unlock()

        guard let key = webSocketKey else { return nil }
        let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        return Data(digest).base64EncodedString()
    }

    private func receiveWebSocketBytes(connection: NWConnection, buffer: ConnectionBuffer) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data {
                buffer.data.append(data)
                self.processBufferedFrames(connection: connection, buffer: buffer)
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.receiveWebSocketBytes(connection: connection, buffer: buffer)
        }
    }

    private func processBufferedFrames(connection: NWConnection, buffer: ConnectionBuffer) {
        while let frame = decodeNextWebSocketFrame(from: &buffer.data) {
            switch frame.opcode {
            case 0x0: // Continuation
                if buffer.accumulatingText {
                    buffer.pendingTextPayload.append(frame.payload)
                    if frame.isFin {
                        let fullPayload = buffer.pendingTextPayload
                        buffer.pendingTextPayload.removeAll(keepingCapacity: false)
                        buffer.accumulatingText = false
                        if let text = String(data: fullPayload, encoding: .utf8) {
                            handleClientText(text, on: connection)
                        }
                    }
                }
            case 0x1: // Text
                if frame.isFin {
                    if let text = String(data: frame.payload, encoding: .utf8) {
                        handleClientText(text, on: connection)
                    }
                } else {
                    buffer.accumulatingText = true
                    buffer.pendingTextPayload = frame.payload
                }
            case 0x8: // Close
                let closeFrame = encodeWebSocketFrame(opcode: 0x8, payload: Data())
                connection.send(content: closeFrame, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            case 0x9: // Ping -> Pong
                let pong = encodeWebSocketFrame(opcode: 0xA, payload: frame.payload)
                connection.send(content: pong, completion: .contentProcessed { _ in })
            default:
                break
            }
        }
    }

    private func sendCloseFrame(code: UInt16, reason: String, on connection: NWConnection) {
        var closePayload = Data()
        var bigEndianCode = code.bigEndian
        withUnsafeBytes(of: &bigEndianCode) { closePayload.append(contentsOf: $0) }
        closePayload.append(contentsOf: reason.utf8)
        let frame = encodeWebSocketFrame(opcode: 0x8, payload: closePayload)
        connection.send(content: frame, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func handleClientText(_ text: String, on connection: NWConnection) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if closeOnMalformedJSON {
                sendCloseFrame(
                    code: 1007,
                    reason: "Invalid JSON payload",
                    on: connection
                )
            }
            return
        }

        if let setup = json["setup"] as? [String: Any] {
            lock.lock()
            _receivedSetupJSONs.append(text)
            lock.unlock()

            guard let model = setup["model"] as? String,
                  model == "models/gemini-transcribe-live-1" else {
                sendCloseFrame(
                    code: 1007,
                    reason: "Invalid value at 'setup.model'",
                    on: connection
                )
                return
            }

            if let transcription = setup["inputAudioTranscription"] as? [String: Any] {
                guard let mode = transcription["mode"] as? String,
                      mode == "SMART" || mode == "VERBATIM" else {
                    sendCloseFrame(
                        code: 1007,
                        reason: "Invalid value at 'setup.input_audio_transcription.mode'",
                        on: connection
                    )
                    return
                }

                if let vocab = transcription["customVocabulary"] as? [Any] {
                    lock.lock()
                    _receivedCustomVocabularyCount = vocab.count
                    lock.unlock()
                    if vocab.count > 1_000 {
                        sendCloseFrame(
                            code: 1007,
                            reason: "Invalid value at 'setup.input_audio_transcription.custom_vocabulary': exceeds 1000 items",
                            on: connection
                        )
                        return
                    }
                }
            }

            sendText(#"{"setupComplete":{}}"#, on: connection)
            return
        }

        if let realtimeInput = json["realtimeInput"] as? [String: Any] {
            if realtimeInput["audio"] != nil || realtimeInput["mediaChunks"] != nil {
                lock.lock()
                _receivedAudioFrameCount += 1
                lock.unlock()
            }
            if let streamEnd = realtimeInput["audioStreamEnd"] as? Bool, streamEnd {
                lock.lock()
                _receivedAudioStreamEnd = true
                lock.unlock()
                emitScriptedTranscriptSequence(on: connection)
            }
        }
    }

    private func emitScriptedTranscriptSequence(on connection: NWConnection) {
        sendText(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_START","audioOffset":"0.200s"}}"#, on: connection)

        for interim in scriptedResponse.interimTranscripts {
            if let encoded = encodeJSON(["serverContent": ["interimInputTranscription": ["text": interim]]]) {
                sendText(encoded, on: connection)
            }
        }

        var inputTranscription: [String: Any] = ["text": scriptedResponse.finalTranscript]
        if let lang = scriptedResponse.languageCode {
            inputTranscription["languageCode"] = lang
        }
        if let encodedFinal = encodeJSON(["serverContent": ["inputTranscription": inputTranscription]]) {
            sendText(encodedFinal, on: connection)
        }

        sendText(#"{"serverContent":{"generationComplete":true}}"#, on: connection)
        sendText(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_END","audioOffset":"1.200s"}}"#, on: connection)
    }

    private func encodeJSON(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func sendText(_ text: String, on connection: NWConnection) {
        let frame = encodeWebSocketFrame(opcode: 0x1, payload: Data(text.utf8))
        connection.send(content: frame, completion: .contentProcessed { _ in })
    }

    private struct DecodedFrame {
        let isFin: Bool
        let opcode: UInt8
        let payload: Data
    }

    private func decodeNextWebSocketFrame(from buffer: inout Data) -> DecodedFrame? {
        guard buffer.count >= 2 else { return nil }
        let b0 = buffer[buffer.startIndex]
        let b1 = buffer[buffer.index(buffer.startIndex, offsetBy: 1)]
        let isFin = (b0 & 0x80) != 0
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        var payloadLength = Int(b1 & 0x7F)
        var offset = 2

        if payloadLength == 126 {
            guard buffer.count >= offset + 2 else { return nil }
            let hi = Int(buffer[buffer.index(buffer.startIndex, offsetBy: offset)])
            let lo = Int(buffer[buffer.index(buffer.startIndex, offsetBy: offset + 1)])
            payloadLength = (hi << 8) | lo
            offset += 2
        } else if payloadLength == 127 {
            guard buffer.count >= offset + 8 else { return nil }
            var length64: UInt64 = 0
            for i in 0..<8 {
                let byte = UInt64(buffer[buffer.index(buffer.startIndex, offsetBy: offset + i)])
                length64 = (length64 << 8) | byte
            }
            payloadLength = Int(length64)
            offset += 8
        }

        let maskLength = masked ? 4 : 0
        guard buffer.count >= offset + maskLength + payloadLength else { return nil }

        var maskKey: [UInt8] = []
        if masked {
            for i in 0..<4 {
                maskKey.append(buffer[buffer.index(buffer.startIndex, offsetBy: offset + i)])
            }
            offset += 4
        }

        let payloadStart = buffer.index(buffer.startIndex, offsetBy: offset)
        let payloadEnd = buffer.index(payloadStart, offsetBy: payloadLength)
        var payload = Data(buffer[payloadStart..<payloadEnd])
        if masked {
            for i in 0..<payload.count {
                payload[i] ^= maskKey[i % 4]
            }
        }

        buffer.removeSubrange(buffer.startIndex..<payloadEnd)
        return DecodedFrame(isFin: isFin, opcode: opcode, payload: payload)
    }

    private func encodeWebSocketFrame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F))
        let count = payload.count
        if count < 126 {
            frame.append(UInt8(count))
        } else if count <= 65_535 {
            frame.append(126)
            frame.append(UInt8((count >> 8) & 0xFF))
            frame.append(UInt8(count & 0xFF))
        } else {
            frame.append(127)
            let count64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((count64 >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        return frame
    }

    private final class ConnectionBuffer: @unchecked Sendable {
        var data = Data()
        var pendingTextPayload = Data()
        var accumulatingText = false
    }

    private final class ResumeOnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func tryClaim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

// MARK: - E2E KeyPipeline & VoiceKit Behavioral Doubles

public final class E2EMockSecureInputChecker: SecureInputChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _isSecure: Bool

    public init(isSecure: Bool = false) {
        self._isSecure = isSecure
    }

    public var isSecure: Bool {
        get { lock.withLock { _isSecure } }
        set { lock.withLock { _isSecure = newValue } }
    }

    public func isSecureInputActive() -> Bool {
        isSecure
    }

    public func isFastInProcessSecureInputActive() -> Bool? {
        isSecure
    }
}

public struct E2EStubAccessibilityTrustChecker: AccessibilityTrustChecking {
    public let trusted: Bool

    public init(trusted: Bool = false) {
        self.trusted = trusted
    }

    public func isProcessTrusted(prompt: Bool) -> Bool {
        _ = prompt
        return trusted
    }
}

public final class E2EMockWorkspaceObserver: WorkspaceObserving, @unchecked Sendable {
    private final class Token: @unchecked Sendable {}

    private let lock = NSLock()
    private var bundleID: String?
    private var handler: (@Sendable (String?) -> Void)?

    public init(frontmostBundleIdentifier: String? = "com.apple.TextEdit") {
        self.bundleID = frontmostBundleIdentifier
    }

    public func frontmostBundleIdentifier() -> String? {
        lock.withLock { bundleID }
    }

    public func startObservingActivations(_ handler: @escaping @Sendable (String?) -> Void) -> AnyObject? {
        lock.withLock { self.handler = handler }
        return Token()
    }

    public func stopObservingActivations(_ token: AnyObject) {
        _ = token
        lock.withLock { handler = nil }
    }

    public func simulateActivation(bundleIdentifier: String?) {
        let callback = lock.withLock { () -> (@Sendable (String?) -> Void)? in
            bundleID = bundleIdentifier
            return handler
        }
        callback?(bundleIdentifier)
    }
}

public final class E2EMockAccessibilitySelector: AccessibilitySelecting, @unchecked Sendable {
    private let lock = NSLock()
    public var selectedText: String?
    public var writeShouldSucceed: Bool
    public var secureFocused: Bool
    public private(set) var writtenTexts: [String] = []

    public init(
        selectedText: String? = nil,
        writeShouldSucceed: Bool = true,
        secureFocused: Bool = false
    ) {
        self.selectedText = selectedText
        self.writeShouldSucceed = writeShouldSucceed
        self.secureFocused = secureFocused
    }

    public func readSelectedText() -> String? {
        lock.withLock { selectedText }
    }

    public func writeSelectedText(_ text: String) -> Bool {
        lock.withLock {
            if writeShouldSucceed {
                writtenTexts.append(text)
                selectedText = text
            }
            return writeShouldSucceed
        }
    }

    public func isFocusedElementSecure() -> Bool {
        lock.withLock { secureFocused }
    }
}

public final class E2EMockPasteboardAccessor: PasteboardAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var _changeCount = 1
    private var clipboard: String?
    public var copiedTextToSimulate: String?

    public init(initialClipboard: String? = nil) {
        self.clipboard = initialClipboard
    }

    public var changeCount: Int {
        lock.withLock { _changeCount }
    }

    public func snapshot() -> [[String: Data]] {
        lock.withLock {
            guard let clipboard else { return [] }
            return [["public.utf8-plain-text": Data(clipboard.utf8)]]
        }
    }

    public func restore(_ snapshot: [[String: Data]], expectedChangeCount: Int) {
        lock.withLock {
            guard _changeCount == expectedChangeCount else { return }
            if let data = snapshot.first?["public.utf8-plain-text"],
               let restored = String(data: data, encoding: .utf8) {
                clipboard = restored
            } else {
                clipboard = nil
            }
            _changeCount += 1
        }
    }

    public func readString() -> String? {
        lock.withLock { clipboard }
    }

    public func writeString(_ text: String) {
        lock.withLock {
            clipboard = text
            _changeCount += 1
        }
    }

    public func postTaggedCopy() throws {
        lock.withLock {
            if let sim = copiedTextToSimulate {
                clipboard = sim
                _changeCount += 1
            }
        }
    }

    public func postTaggedPaste() throws {}
}

public struct E2EMockMicrophonePermissionChecker: MicrophonePermissionChecking {
    public let status: AVAuthorizationStatus
    public let requestResult: Bool

    public init(status: AVAuthorizationStatus = .authorized, requestResult: Bool = true) {
        self.status = status
        self.requestResult = requestResult
    }

    public func authorizationStatus() -> AVAuthorizationStatus {
        status
    }

    public func requestAccess() async -> Bool {
        requestResult
    }
}

public final class E2EMockAudioCaptureEngine: AudioCaptureProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let initialFrames: [Data]
    private let trailingChunk: Data?
    private var _startCount = 0
    private var _stopCount = 0

    public init(
        initialFrames: [Data] = SyntheticPCMFixture.makeSineFrames(durationMs: 300),
        trailingChunk: Data? = nil
    ) {
        self.initialFrames = initialFrames
        self.trailingChunk = trailingChunk
    }

    public var startCount: Int { lock.withLock { _startCount } }
    public var stopCount: Int { lock.withLock { _stopCount } }

    public func startCapture(onFrame: @escaping @Sendable (Data) -> Void) throws {
        lock.withLock { _startCount += 1 }
        for frame in initialFrames {
            onFrame(frame)
        }
    }

    public func stopCapture() -> Data? {
        lock.withLock {
            _stopCount += 1
            return trailingChunk
        }
    }
}

public func feedSimulatedString(
    _ text: String,
    from layout: KeyboardLayoutID,
    into controller: KeyPipelineController,
    mapper: LayoutMapper = LayoutMapper()
) throws {
    for scalar in text.unicodeScalars {
        if scalar == " " {
            _ = try controller.processSimulatedKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)
            )
            continue
        }
        guard let kc = mapper.keyCode(for: scalar, in: layout) else {
            continue
        }
        let mods: KeyModifiers = kc.isShifted ? [.shift] : []
        _ = try controller.processSimulatedKeyEvent(
            RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
        )
    }
}
