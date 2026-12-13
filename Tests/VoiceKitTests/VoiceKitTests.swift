@preconcurrency import AVFoundation
import CryptoKit
import Foundation
import LayoutKit
import LocalAuthentication
import Network
import Security
import Testing
@testable import VoiceKit

private final class MockKeychainStore: KeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    init(initial: String? = nil) {
        self.stored = initial
    }

    func readAPIKey() throws -> String? {
        lock.withLock { stored }
    }

    func saveAPIKey(_ key: String) throws {
        lock.withLock {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            stored = trimmed.isEmpty ? nil : trimmed
        }
    }

    func deleteAPIKey() throws {
        lock.withLock { stored = nil }
    }
}

private struct MockMicPermissionChecker: MicrophonePermissionChecking {
    let status: AVAuthorizationStatus
    let requestResult: Bool

    init(status: AVAuthorizationStatus = .authorized, requestResult: Bool = true) {
        self.status = status
        self.requestResult = requestResult
    }

    func authorizationStatus() -> AVAuthorizationStatus { status }
    func requestAccess() async -> Bool { requestResult }
}

private final class MockAudioCaptureEngine: AudioCaptureProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (Data) -> Void)?
    private let initialFrames: [Data]
    private let trailingChunk: Data?
    private(set) var startCount = 0
    private(set) var stopCount = 0

    init(initialFrames: [Data] = [], trailingChunk: Data? = nil) {
        self.initialFrames = initialFrames
        self.trailingChunk = trailingChunk
    }

    func startCapture(onFrame: @escaping @Sendable (Data) -> Void) throws {
        lock.withLock {
            startCount += 1
            handler = onFrame
        }
        for frame in initialFrames {
            onFrame(frame)
        }
    }

    func emitFrame(_ frame: Data) {
        let cb = lock.withLock { handler }
        cb?(frame)
    }

    func stopCapture() -> Data? {
        lock.withLock {
            stopCount += 1
            handler = nil
            return trailingChunk
        }
    }
}

private final class SpyVoiceTextInjector: TextInjecting, @unchecked Sendable {
    enum Op: Equatable, Sendable {
        case replaceWord(Int, String)
        case typeDiff(Int, String)
        case pasteText(String)
    }

    private let lock = NSLock()
    private var ops: [Op] = []

    var operations: [Op] {
        lock.withLock { ops }
    }

    func replaceWord(backspaceCount: Int, text: String) throws {
        lock.withLock { ops.append(.replaceWord(backspaceCount, text)) }
    }

    func typeDiff(backspaceCount: Int, appendText: String) throws {
        lock.withLock { ops.append(.typeDiff(backspaceCount, appendText)) }
    }

    func pasteText(_ text: String) throws {
        lock.withLock { ops.append(.pasteText(text)) }
    }

    func renderedText() -> String {
        let snapshot = operations
        var chars: [Character] = []
        for op in snapshot {
            switch op {
            case .replaceWord(let bs, let text), .typeDiff(let bs, let text):
                if bs > 0 {
                    chars.removeLast(min(bs, chars.count))
                }
                chars.append(contentsOf: text)
            case .pasteText(let text):
                chars.append(contentsOf: text)
            }
        }
        return String(chars)
    }
}

private final class ScriptedTransport: GeminiLiveTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _sentTexts: [String] = []
    private var responses: [Result<String, Error>]
    private let waitForStreamEnd: Bool
    private var streamEndSeen = false
    private var _isClosed = false

    init(responses: [Result<String, Error>], waitForStreamEnd: Bool = true) {
        self.responses = responses
        self.waitForStreamEnd = waitForStreamEnd
    }

    var sentTexts: [String] { lock.withLock { _sentTexts } }
    var isClosed: Bool { lock.withLock { _isClosed } }

    func sendText(_ text: String) async throws {
        lock.withLock {
            _sentTexts.append(text)
            if text.contains("audioStreamEnd") {
                streamEndSeen = true
            }
        }
    }

    func receiveText() async throws -> String {
        while true {
            let outcome: Result<String, Error>? = lock.withLock {
                if _isClosed {
                    return .failure(CancellationError())
                }
                guard !responses.isEmpty else {
                    return .failure(GeminiLiveError.transportClosed(closeCode: 1000, reason: "EOF"))
                }
                if case .success(let first) = responses[0],
                   waitForStreamEnd,
                   !first.contains("setupComplete"),
                   !streamEndSeen {
                    return nil
                }
                return responses.removeFirst()
            }
            if let outcome {
                return try outcome.get()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func close() async {
        lock.withLock { _isClosed = true }
    }
}

private final class LoopbackGeminiServer: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.tidaltype.voicekit.tests.ws")
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var _port: UInt16 = 0
    private var _requestHeaders: [String: String] = [:]
    private var _requestPath: String = ""
    private var _setupPayloads: [String] = []
    private var _audioFrameCount = 0
    private var _audioStreamEndSeen = false
    private let hangOnSetup: Bool
    private let silentAfterSetup: Bool
    private let rejectWith1007: Bool
    private let emitAsBinaryDataFrame: Bool
    private let scriptedInterims: [String]
    private let scriptedFinal: String
    private let scriptedLanguageCode: String?

    init(
        hangOnSetup: Bool = false,
        silentAfterSetup: Bool = false,
        rejectWith1007: Bool = false,
        emitAsBinaryDataFrame: Bool = false,
        scriptedInterims: [String] = ["Hello wrld", "Hello world"],
        scriptedFinal: String = "Hello world!",
        scriptedLanguageCode: String? = "en"
    ) {
        self.hangOnSetup = hangOnSetup
        self.silentAfterSetup = silentAfterSetup
        self.rejectWith1007 = rejectWith1007
        self.emitAsBinaryDataFrame = emitAsBinaryDataFrame
        self.scriptedInterims = scriptedInterims
        self.scriptedFinal = scriptedFinal
        self.scriptedLanguageCode = scriptedLanguageCode
    }

    var webSocketURL: URL {
        let port = lock.withLock { _port }
        return URL(string: "ws://127.0.0.1:\(port)/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
    }

    var requestHeaders: [String: String] { lock.withLock { _requestHeaders } }
    var requestPath: String { lock.withLock { _requestPath } }
    var setupPayloads: [String] { lock.withLock { _setupPayloads } }
    var audioFrameCount: Int { lock.withLock { _audioFrameCount } }
    var audioStreamEndSeen: Bool { lock.withLock { _audioStreamEndSeen } }

    func start() async throws {
        let nwListener = try NWListener(using: .tcp, on: .any)
        lock.withLock { self.listener = nwListener }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let flag = ResumeFlag()
            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let p = nwListener.port?.rawValue {
                        self.lock.withLock { self._port = p }
                        if flag.claim() { cont.resume() }
                    }
                case .failed(let error):
                    if flag.claim() { cont.resume(throwing: error) }
                case .cancelled:
                    if flag.claim() { cont.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            nwListener.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            nwListener.start(queue: queue)
        }
    }

    func stop() {
        let (activeListener, activeConns) = lock.withLock {
            let l = listener
            let c = connections
            listener = nil
            connections.removeAll()
            return (l, c)
        }
        activeConns.forEach { $0.cancel() }
        activeListener?.cancel()
    }

    private func accept(_ conn: NWConnection) {
        lock.withLock { connections.append(conn) }
        conn.start(queue: queue)
        let buf = ConnBuf()
        readUpgrade(conn: conn, buf: buf)
    }

    private func readUpgrade(conn: NWConnection, buf: ConnBuf) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data { buf.data.append(data) }
            if let range = buf.data.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buf.data[..<range.lowerBound]
                buf.data = Data(buf.data[range.upperBound...])
                guard let headerText = String(data: headerData, encoding: .utf8),
                      let accept = self.parseHandshake(headerText) else {
                    conn.cancel()
                    return
                }
                let reply = [
                    "HTTP/1.1 101 Switching Protocols",
                    "Upgrade: websocket",
                    "Connection: Upgrade",
                    "Sec-WebSocket-Accept: \(accept)",
                    "",
                    "",
                ].joined(separator: "\r\n")
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { sendErr in
                    if sendErr != nil { conn.cancel(); return }
                    self.drainFrames(conn: conn, buf: buf)
                    self.readFrames(conn: conn, buf: buf)
                })
                return
            }
            if done || err != nil { conn.cancel(); return }
            self.readUpgrade(conn: conn, buf: buf)
        }
    }

    private func parseHandshake(_ text: String) -> String? {
        let lines = text.components(separatedBy: "\r\n")
        if let reqLine = lines.first {
            let parts = reqLine.split(separator: " ")
            if parts.count >= 2 {
                lock.withLock { _requestPath = String(parts[1]) }
            }
        }
        var headers: [String: String] = [:]
        var key: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = val
            if name == "sec-websocket-key" { key = val }
        }
        lock.withLock { _requestHeaders = headers }
        guard let key else { return nil }
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        return Data(digest).base64EncodedString()
    }

    private func readFrames(conn: NWConnection, buf: ConnBuf) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data {
                buf.data.append(data)
                self.drainFrames(conn: conn, buf: buf)
            }
            if done || err != nil { conn.cancel(); return }
            self.readFrames(conn: conn, buf: buf)
        }
    }

    private func drainFrames(conn: NWConnection, buf: ConnBuf) {
        while let frame = decodeFrame(&buf.data) {
            switch frame.opcode {
            case 0x1:
                if let text = String(data: frame.payload, encoding: .utf8) {
                    handleText(text, on: conn)
                }
            case 0x8:
                conn.send(content: encodeFrame(opcode: 0x8, payload: Data()), completion: .contentProcessed { _ in conn.cancel() })
                return
            case 0x9:
                conn.send(content: encodeFrame(opcode: 0xA, payload: frame.payload), completion: .contentProcessed { _ in })
            default:
                break
            }
        }
    }

    private func handleText(_ text: String, on conn: NWConnection) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        if json["setup"] != nil {
            lock.withLock { _setupPayloads.append(text) }
            if hangOnSetup { return }
            if rejectWith1007 {
                var payload = Data()
                var code = UInt16(1007).bigEndian
                withUnsafeBytes(of: &code) { payload.append(contentsOf: $0) }
                payload.append(contentsOf: "Invalid setup".utf8)
                conn.send(content: encodeFrame(opcode: 0x8, payload: payload), completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            sendMessage(#"{"setupComplete":{}}"#, on: conn)
            return
        }

        if let rt = json["realtimeInput"] as? [String: Any] {
            if rt["audio"] != nil {
                lock.withLock { _audioFrameCount += 1 }
            }
            if (rt["audioStreamEnd"] as? Bool) == true {
                lock.withLock { _audioStreamEndSeen = true }
                if silentAfterSetup { return }
                sendMessage(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_START","audioOffset":"0.1s"}}"#, on: conn)
                for interim in scriptedInterims {
                    if let jsonData = try? JSONSerialization.data(withJSONObject: ["serverContent": ["interimInputTranscription": ["text": interim]]]),
                       let str = String(data: jsonData, encoding: .utf8) {
                        sendMessage(str, on: conn)
                    }
                }
                var finalObj: [String: Any] = ["text": scriptedFinal]
                if let lang = scriptedLanguageCode {
                    finalObj["languageCode"] = lang
                }
                if let jsonData = try? JSONSerialization.data(withJSONObject: ["serverContent": ["inputTranscription": finalObj]]),
                   let str = String(data: jsonData, encoding: .utf8) {
                    sendMessage(str, on: conn)
                }
                sendMessage(#"{"serverContent":{"generationComplete":true}}"#, on: conn)
                sendMessage(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_END","audioOffset":"1.0s"}}"#, on: conn)
            }
        }
    }

    private func sendMessage(_ text: String, on conn: NWConnection) {
        let opcode: UInt8 = emitAsBinaryDataFrame ? 0x2 : 0x1
        conn.send(content: encodeFrame(opcode: opcode, payload: Data(text.utf8)), completion: .contentProcessed { _ in })
    }

    private func decodeFrame(_ buffer: inout Data) -> (opcode: UInt8, payload: Data)? {
        guard buffer.count >= 2 else { return nil }
        let b0 = buffer[buffer.startIndex]
        let b1 = buffer[buffer.index(buffer.startIndex, offsetBy: 1)]
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        var len = Int(b1 & 0x7F)
        var offset = 2
        if len == 126 {
            guard buffer.count >= offset + 2 else { return nil }
            len = (Int(buffer[buffer.index(buffer.startIndex, offsetBy: offset)]) << 8)
                | Int(buffer[buffer.index(buffer.startIndex, offsetBy: offset + 1)])
            offset += 2
        } else if len == 127 {
            guard buffer.count >= offset + 8 else { return nil }
            var l64: UInt64 = 0
            for i in 0..<8 {
                l64 = (l64 << 8) | UInt64(buffer[buffer.index(buffer.startIndex, offsetBy: offset + i)])
            }
            len = Int(l64)
            offset += 8
        }
        let maskLen = masked ? 4 : 0
        guard buffer.count >= offset + maskLen + len else { return nil }
        var mask: [UInt8] = []
        if masked {
            for i in 0..<4 { mask.append(buffer[buffer.index(buffer.startIndex, offsetBy: offset + i)]) }
            offset += 4
        }
        let start = buffer.index(buffer.startIndex, offsetBy: offset)
        let end = buffer.index(start, offsetBy: len)
        var payload = Data(buffer[start..<end])
        if masked {
            for i in 0..<payload.count { payload[i] ^= mask[i % 4] }
        }
        buffer.removeSubrange(buffer.startIndex..<end)
        return (opcode, payload)
    }

    private func encodeFrame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data([0x80 | (opcode & 0x0F)])
        let count = payload.count
        if count < 126 {
            frame.append(UInt8(count))
        } else if count <= 65_535 {
            frame.append(126)
            frame.append(UInt8((count >> 8) & 0xFF))
            frame.append(UInt8(count & 0xFF))
        } else {
            frame.append(127)
            let c64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((c64 >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        return frame
    }

    private final class ConnBuf: @unchecked Sendable { var data = Data() }
    private final class ResumeFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool { lock.withLock { if claimed { return false }; claimed = true; return true } }
    }
}

@Suite("VoiceKit Core Contract, Differ, Audio, WS Client & Coordinator Tests")
struct VoiceKitTests {
    @Test("KeychainStore defaults match specification without touching real Keychain item")
    func keychainStoreDefaultIdentifiers() throws {
        let store = KeychainStore()
        #expect(store.service == "tidaltype.gemini-api-key")
        #expect(store.account == "mac")

        let mock = MockKeychainStore()
        #expect(try mock.readAPIKey() == nil)
        try mock.saveAPIKey("dummy-test-value")
        #expect(try mock.readAPIKey() == "dummy-test-value")
        try mock.deleteAPIKey()
        #expect(try mock.readAPIKey() == nil)
    }

    @Test("M-12/L-08: Real isolated KeychainStore handles CRUD, trimming, empty-delete, and concurrent TaskGroup writes")
    func isolatedRealKeychainStoreCRUDAndConcurrency() async throws {
        let isolatedService = "com.tidaltype.tests.voicekit.\(UUID().uuidString)"
        let store = KeychainStore(service: isolatedService, account: "test-mac")
        defer { try? store.deleteAPIKey() }

        #expect(try store.readAPIKey() == nil)
        try store.saveAPIKey("  DUMMY_ISO_KEY_1  \n")
        #expect(try store.readAPIKey() == "DUMMY_ISO_KEY_1")

        try store.saveAPIKey("DUMMY_ISO_KEY_2")
        #expect(try store.readAPIKey() == "DUMMY_ISO_KEY_2")

        // Saving whitespace-only deletes the Keychain item
        try store.saveAPIKey("   \n\t ")
        #expect(try store.readAPIKey() == nil)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<12 {
                group.addTask {
                    try store.saveAPIKey("CONCURRENT_\(idx)")
                    _ = try store.readAPIKey()
                }
            }
            try await group.waitForAll()
        }
        let finalRead = try store.readAPIKey()
        #expect(finalRead?.hasPrefix("CONCURRENT_") == true)

        try store.deleteAPIKey()
        try store.deleteAPIKey()
        #expect(try store.readAPIKey() == nil)
    }

    @Test("H-08/L-08: SecretScrubber redacts literal, RFC 3986 percent-encoded, JSON-quoted headers, and Bearer tokens")
    func secretScrubberRedactsCredentials() {
        let fakeSecret = "TEST+FAKE/KEY=98765"
        let strictEncoded = "TEST%2BFAKE%2FKEY%3D98765"
        let lowerEncoded = "TEST%2bfake%2fkey%3d98765"
        let raw = "wss://example.com/ws?key=\(fakeSecret)&foo=bar strict=\(strictEncoded) lower=\(lowerEncoded)"
        let scrubbed = SecretScrubber.scrub(raw, apiKey: fakeSecret)

        #expect(!scrubbed.contains(fakeSecret))
        #expect(!scrubbed.contains(strictEncoded))
        #expect(!scrubbed.contains(lowerEncoded))
        #expect(scrubbed.contains("?key=[REDACTED]&foo=bar"))

        let jsonNilScrubbed = SecretScrubber.scrub(
            #"{"x-goog-api-key":"DUMMY_JSON_NIL_999","Authorization": "Bearer DUMMY_BEARER_NIL_777"}"#,
            apiKey: nil
        )
        #expect(!jsonNilScrubbed.contains("DUMMY_JSON_NIL_999"))
        #expect(!jsonNilScrubbed.contains("DUMMY_BEARER_NIL_777"))
        #expect(jsonNilScrubbed.contains(#""x-goog-api-key":"[REDACTED]""#))
        #expect(jsonNilScrubbed.contains(#""Authorization": "Bearer [REDACTED]""#))
    }

    @Test("TranscriptDiffer computes Character and scalar-aware common-prefix edits for Thai combining marks")
    func transcriptDifferPrefixDiffAndGranularity() {
        var differ = TranscriptDiffer()
        #expect(differ.update(target: "hello wrld", isFinal: false) == TranscriptEdit(backspaceCount: 0, insertText: "hello wrld"))
        #expect(differ.update(target: "hello world!", isFinal: false) == TranscriptEdit(backspaceCount: 3, insertText: "orld!"))
        let noOp = differ.update(target: "hello world!", isFinal: true)
        #expect(noOp == TranscriptEdit(backspaceCount: 0, insertText: ""))
        #expect(noOp.isNoOp)

        // Thai combining marks: "สวัสดี" -> "สวัสดิ"
        var graphemeDiffer = TranscriptDiffer()
        _ = graphemeDiffer.update(target: "สวัสดี", isFinal: false, deletionGranularity: .graphemeCluster)
        #expect(graphemeDiffer.update(target: "สวัสดิ", isFinal: false, deletionGranularity: .graphemeCluster)
            == TranscriptEdit(backspaceCount: 1, insertText: "ดิ"))

        var scalarDiffer = TranscriptDiffer()
        _ = scalarDiffer.update(target: "สวัสดี", isFinal: false, deletionGranularity: .unicodeScalar)
        #expect(scalarDiffer.update(target: "สวัสดิ", isFinal: false, deletionGranularity: .unicodeScalar)
            == TranscriptEdit(backspaceCount: 2, insertText: "ดิ"))

        // "ก่า" -> "ก้า" (2 grapheme clusters, 3 scalars)
        var toneScalarDiffer = TranscriptDiffer()
        _ = toneScalarDiffer.update(target: "ก่า", isFinal: false, deletionGranularity: .unicodeScalar)
        #expect(toneScalarDiffer.update(target: "ก้า", isFinal: true, deletionGranularity: .unicodeScalar)
            == TranscriptEdit(backspaceCount: 3, insertText: "ก้า"))
    }

    @Test("AudioCaptureEngine converts Float32 48 kHz audio to 16 kHz mono PCM16 LE 3200-byte frames and PCMFrameRingBuffer bounds FIFO")
    func audioConverterAndRingBufferContract() throws {
        let ring = PCMFrameRingBuffer(capacityFrames: 3)
        for i in 1...5 {
            ring.enqueue(Data([UInt8(i)]))
        }
        #expect(ring.count == 3)
        #expect(ring.drainAll().map { $0[0] } == [3, 4, 5])
        #expect(ring.count == 0)

        let inputFormat = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let targetFormat = AVAudioCaptureEngine.makeTargetFormat()
        let converter = try #require(AVAudioConverter(from: inputFormat, to: targetFormat))

        // 0.25 s @ 48 kHz = 12,000 frames -> 4,000 samples @ 16 kHz = 8,000 bytes (2 x 3200 + 1600 remainder)
        let pcmBuffer = try #require(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 12_000))
        pcmBuffer.frameLength = 12_000
        if let ch0 = pcmBuffer.floatChannelData?[0], let ch1 = pcmBuffer.floatChannelData?[1] {
            for idx in 0..<12_000 {
                let sample = Float(sin(2.0 * Double.pi * 440.0 * Double(idx) / 48_000.0) * 0.5)
                ch0[idx] = sample
                ch1[idx] = sample
            }
        }

        let converted = try #require(AVAudioCaptureEngine.convertPCMBuffer(pcmBuffer, converter: converter, targetFormat: targetFormat))
        #expect(converted.count >= 1_000 && converted.count <= 8_200, "actual converted.count=\(converted.count)")
        #expect(converted.count % 2 == 0)

        var chunker = PCMChunkAccumulator(frameByteCount: AVAudioCaptureEngine.frameByteCount)
        let frames = chunker.append(Data(repeating: 0x11, count: 7_001))
        #expect(frames.count == 2)
        #expect(frames.allSatisfy { $0.count == 3_200 })
        let maybeTail = chunker.flushEvenAligned()
        let tail = try #require(maybeTail)
        #expect(tail.count == 600)
        let afterFlush = chunker.flushEvenAligned()
        #expect(afterFlush == nil)
    }

    @Test("GeminiLiveClient connects over NWListener loopback with x-goog-api-key header, 1000-term vocab cap, and binary/text frames")
    func geminiLiveClientLoopbackEndToEnd() async throws {
        let server = LoopbackGeminiServer(emitAsBinaryDataFrame: true)
        try await server.start()
        defer { server.stop() }

        let client = GeminiLiveClient(endpointURL: server.webSocketURL)
        var rawVocab = (0..<1_050).map { "  Term\($0)  " }
        rawVocab.append(contentsOf: ["Term0", "", "   "])

        try await client.connect(
            apiKey: "DUMMY_CLIENT_HEADER_KEY",
            mode: .smart,
            languageCodes: ["th-TH", "en-US"],
            customVocabulary: rawVocab
        )

        #expect(server.requestHeaders["x-goog-api-key"] == "DUMMY_CLIENT_HEADER_KEY")
        #expect(!server.requestPath.contains("key="))

        let setupText = try #require(server.setupPayloads.first)
        let setupObj = try #require(JSONSerialization.jsonObject(with: Data(setupText.utf8)) as? [String: Any])
        let setup = try #require(setupObj["setup"] as? [String: Any])
        let transcription = try #require(setup["inputAudioTranscription"] as? [String: Any])
        let vocab = try #require(transcription["customVocabulary"] as? [String])
        #expect(vocab.count == 1_000)
        #expect(vocab.first == "Term0")

        try await client.sendAudioFrame(Data(repeating: 0x12, count: 3_200))
        try await client.sendAudioStreamEnd()

        var events: [GeminiLiveEvent] = []
        while events.last != .activityEnd(audioOffset: "1.0s") {
            let batch = try await client.receiveEvents()
            events.append(contentsOf: batch)
        }
        await client.close()

        #expect(server.audioFrameCount == 1)
        #expect(server.audioStreamEndSeen)
        #expect(events.contains(.interimTranscript("Hello wrld")))
        #expect(events.contains(.interimTranscript("Hello world")))
        #expect(events.contains(.finalTranscript(text: "Hello world!", languageCode: "en")))
        #expect(events.contains(.generationComplete))
    }

    @Test("GeminiLiveClient cancels WebSocket task on setupTimeout, rejects 1007 without infinite loop, and supports reconnect")
    func geminiLiveClientTimeoutRejectionAndReconnect() async throws {
        // 1. Setup timeout cancels underlying URLSessionWebSocketTask cleanly
        let hangingServer = LoopbackGeminiServer(hangOnSetup: true)
        try await hangingServer.start()
        defer { hangingServer.stop() }

        let timeoutClient = GeminiLiveClient(endpointURL: hangingServer.webSocketURL)
        do {
            try await timeoutClient.connect(apiKey: "DUMMY_TIMEOUT_KEY", setupTimeout: .milliseconds(120))
            Issue.record("Expected setupTimeout")
        } catch let error as GeminiLiveError {
            #expect(error == .setupTimeout)
        }

        // 2. 1007 close maps to setupRejected and scrubs secret
        let rejectServer = LoopbackGeminiServer(rejectWith1007: true)
        try await rejectServer.start()
        defer { rejectServer.stop() }

        let rejectClient = GeminiLiveClient(endpointURL: rejectServer.webSocketURL)
        do {
            try await rejectClient.reconnect(apiKey: "DUMMY_REJECT_KEY", maxAttempts: 2)
            Issue.record("Expected setupRejected")
        } catch let error as GeminiLiveError {
            guard case let .setupRejected(code, _) = error else {
                Issue.record("Expected setupRejected, got \(error)")
                return
            }
            #expect(code == 1007)
        }

        // 3. Reconnect succeeds when first transport fails transiently and second succeeds
        final class AttemptBox: @unchecked Sendable {
            private let lock = NSLock()
            var attempts = 0
            func next() -> Int { lock.withLock { attempts += 1; return attempts } }
        }
        let attemptBox = AttemptBox()
        let reconnectClient = GeminiLiveClient(transportFactory: { _, _ in
            if attemptBox.next() == 1 {
                return ScriptedTransport(
                    responses: [.failure(GeminiLiveError.connectionFailed("transient"))],
                    waitForStreamEnd: false
                )
            }
            return ScriptedTransport(responses: [.success(#"{"setupComplete":{}}"#)], waitForStreamEnd: false)
        })
        try await reconnectClient.reconnect(apiKey: "DUMMY_RECONNECT_KEY", maxAttempts: 2)
        await reconnectClient.close()
        #expect(attemptBox.attempts == 2)
    }

    @Test("VoiceTypingCoordinator dry-run zero-arg init maintains M0 synchronous transitions")
    func coordinatorStateTransitions() {
        let coordinator = VoiceTypingCoordinator()
        #expect(coordinator.state == .idle)
        coordinator.beginPushToTalk(customVocabulary: ["TidalType"], pasteboardFallback: false)
        #expect(coordinator.state == .listening)
        coordinator.endPushToTalk()
        #expect(coordinator.state == .idle)
        coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)
        coordinator.cancelPushToTalk()
        #expect(coordinator.state == .idle)
    }

    @Test("VoiceTypingCoordinator buffers pre-setupComplete audio, throttles diffs, handles Thai marks, pasteboard fallback, cancel, and error states")
    func coordinatorLivePipelineFullBehavior() async throws {
        // 1. Live streaming + pre-setupComplete buffer drain + 60ms throttle + Thai combining marks
        let server = LoopbackGeminiServer(
            scriptedInterims: ["สวัสดี ครับ", "สวัสดีครับ"],
            scriptedFinal: "สวัสดีครับ",
            scriptedLanguageCode: nil
        )
        try await server.start()
        defer { server.stop() }

        let preSetupFrame = Data(repeating: 0x05, count: 3_200)
        let capture = MockAudioCaptureEngine(initialFrames: [preSetupFrame], trailingChunk: Data(repeating: 0x06, count: 640))
        let spy = SpyVoiceTextInjector()
        let keychain = MockKeychainStore(initial: "DUMMY_COORD_LIVE_KEY")

        let coordinator = VoiceTypingCoordinator(
            keychainStore: keychain,
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: capture,
            textInjector: spy,
            endpointURL: server.webSocketURL,
            diffThrottleInterval: .milliseconds(60),
            deletionGranularityProvider: { .graphemeCluster },
            silenceTailDurationMs: 500
        )

        coordinator.beginPushToTalk(customVocabulary: ["ไทดัลไทป์"], pasteboardFallback: false)
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.state != .listening && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coordinator.state == .listening)
        #expect(capture.startCount == 1)

        await coordinator.endPushToTalkAndWait()
        #expect(coordinator.state == .idle)
        // preSetupFrame (1) + trailingChunk (1) + 500ms silence tail (5 x 3200 = 16000 bytes) = 7 frames
        #expect(server.audioFrameCount == 7)
        #expect(server.audioStreamEndSeen)
        #expect(spy.renderedText() == "สวัสดีครับ")

        // Also verify .unicodeScalar mode passes scalar-counted backspaces for Thai combining marks ("สวัสดี ครับ" -> "สวัสดีครับ" = 5 scalars)
        let scalarSpy = SpyVoiceTextInjector()
        let scalarCapture = MockAudioCaptureEngine(initialFrames: [preSetupFrame])
        let scalarCoordinator = VoiceTypingCoordinator(
            keychainStore: keychain,
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: scalarCapture,
            textInjector: scalarSpy,
            endpointURL: server.webSocketURL,
            diffThrottleInterval: .zero,
            deletionGranularityProvider: { .unicodeScalar },
            silenceTailDurationMs: 0
        )
        scalarCoordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let scalarDeadline = ContinuousClock.now + .seconds(2)
        while scalarCoordinator.state != .listening && ContinuousClock.now < scalarDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await scalarCoordinator.endPushToTalkAndWait()
        #expect(scalarSpy.operations == [
            .typeDiff(0, "สวัสดี ครับ"),
            .typeDiff(5, "ครับ"),
        ])

        // 2. Pasteboard fallback mode sends single pasteText on completion
        let pasteSpy = SpyVoiceTextInjector()
        let pasteCapture = MockAudioCaptureEngine(initialFrames: [preSetupFrame])
        let pasteCoordinator = VoiceTypingCoordinator(
            keychainStore: keychain,
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: pasteCapture,
            textInjector: pasteSpy,
            endpointURL: server.webSocketURL,
            silenceTailDurationMs: 0
        )
        pasteCoordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)
        let pasteDeadline = ContinuousClock.now + .seconds(2)
        while pasteCoordinator.state != .listening && ContinuousClock.now < pasteDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await pasteCoordinator.endPushToTalkAndWait()
        #expect(pasteSpy.operations == [.pasteText("สวัสดีครับ")])

        // 3. Cancel discards buffered transcript without pasteText
        let cancelSpy = SpyVoiceTextInjector()
        let cancelTransport = ScriptedTransport(responses: [
            .success(#"{"setupComplete":{}}"#),
            .success(#"{"serverContent":{"inputTranscription":{"text":"Should not paste"}}}"#),
        ])
        let cancelCoordinator = VoiceTypingCoordinator(
            keychainStore: keychain,
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(),
            textInjector: cancelSpy,
            transportFactory: { _, _ in cancelTransport },
            silenceTailDurationMs: 0
        )
        cancelCoordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)
        try await Task.sleep(for: .milliseconds(25))
        cancelCoordinator.cancelPushToTalk()
        #expect(cancelCoordinator.state == .idle)
        #expect(cancelSpy.operations.isEmpty)

        // 4. Missing API key and denied mic permission surface .error
        let noKeyCoordinator = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: nil),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(),
            textInjector: SpyVoiceTextInjector()
        )
        noKeyCoordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        if case .error = noKeyCoordinator.state {
            // Expected
        } else {
            Issue.record("Expected .error when API key is missing, got \(noKeyCoordinator.state)")
        }

        let deniedMicCoordinator = VoiceTypingCoordinator(
            keychainStore: keychain,
            permissionChecker: MockMicPermissionChecker(status: .denied, requestResult: false),
            audioCapture: MockAudioCaptureEngine(),
            textInjector: SpyVoiceTextInjector()
        )
        deniedMicCoordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        #expect(deniedMicCoordinator.state == .error("Microphone permission denied."))
    }

    @Test("RACE 1: cancelPushToTalk followed immediately by beginPushToTalk never stops Session 2 active capture")
    func cancelFollowedImmediatelyByBeginDoesNotStopNewSessionCapture() async throws {
        final class TrackingCaptureEngine: AudioCaptureProviding, @unchecked Sendable {
            private let lock = NSLock()
            private var _currentlyCapturing = false
            private var _events: [String] = []
            private var nextID = 0

            var currentlyCapturing: Bool { lock.withLock { _currentlyCapturing } }
            var events: [String] { lock.withLock { _events } }

            func startCapture(onFrame: @escaping @Sendable (Data) -> Void) throws {
                lock.withLock {
                    nextID += 1
                    _currentlyCapturing = true
                    _events.append("start#\(nextID)")
                }
                onFrame(Data(repeating: 0x01, count: 3_200))
            }

            func stopCapture() -> Data? {
                lock.withLock {
                    _currentlyCapturing = false
                    _events.append("stop#\(nextID)")
                    return nil
                }
            }
        }

        final class SequencedTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private let setupDelayMs: Int
            private var _sentTexts: [String] = []
            private var setupSent = false
            private var streamEndSeen = false
            private var finalSent = false
            private var closed = false

            init(setupDelayMs: Int) {
                self.setupDelayMs = setupDelayMs
            }

            var sentAudioStreamEndCount: Int {
                lock.withLock { _sentTexts.filter { $0.contains("audioStreamEnd") }.count }
            }

            func sendText(_ text: String) async throws {
                lock.withLock {
                    _sentTexts.append(text)
                    if text.contains("audioStreamEnd") {
                        streamEndSeen = true
                    }
                }
            }

            func receiveText() async throws -> String {
                while true {
                    let action: String? = lock.withLock {
                        if closed { return "CLOSED" }
                        if !setupSent {
                            setupSent = true
                            return "SETUP"
                        }
                        if streamEndSeen && !finalSent {
                            finalSent = true
                            return "FINAL"
                        }
                        return nil
                    }
                    switch action {
                    case "CLOSED":
                        throw CancellationError()
                    case "SETUP":
                        if setupDelayMs > 0 {
                            try await Task.sleep(for: .milliseconds(setupDelayMs))
                        }
                        return #"{"setupComplete":{}}"#
                    case "FINAL":
                        return #"{"serverContent":{"inputTranscription":{"text":"Session 2 ok"}}}"#
                    default:
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
            }

            func close() async {
                lock.withLock { closed = true }
            }
        }

        final class TransportRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [SequencedTransport] = []
            func append(_ t: SequencedTransport) { lock.withLock { items.append(t) } }
            var first: SequencedTransport? { lock.withLock { items.first } }
        }
        let recorder = TransportRecorder()
        let capture = TrackingCaptureEngine()
        let spy = SpyVoiceTextInjector()
        let coordinator = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_RACE1_KEY"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: capture,
            textInjector: spy,
            transportFactory: { _, _ in
                let t = SequencedTransport(setupDelayMs: 40)
                recorder.append(t)
                return t
            },
            flushTimeout: .milliseconds(100),
            silenceTailDurationMs: 0
        )

        coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)
        try await Task.sleep(for: .milliseconds(10))
        coordinator.cancelPushToTalk()
        coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)

        // Allow Session 1 unwind / defer and Session 2 setupComplete to complete.
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.state != .listening && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))

        #expect(coordinator.state == .listening)
        #expect(capture.currentlyCapturing == true)
        #expect(capture.events == ["start#1", "stop#1", "start#2"])
        #expect(recorder.first?.sentAudioStreamEndCount == 0)

        await coordinator.endPushToTalkAndWait()
        #expect(coordinator.state == .idle)
        #expect(capture.currentlyCapturing == false)
        #expect(capture.events == ["start#1", "stop#1", "start#2", "stop#2"])
        #expect(spy.operations == [.pasteText("Session 2 ok")])
    }

    @Test("RACE 2: endPushToTalk during .notDetermined permission prompt never starts capture")
    func endPushToTalkDuringPendingPermissionPromptNeverStartsCapture() async throws {
        final class GatedMicPermissionChecker: MicrophonePermissionChecking, @unchecked Sendable {
            private let lock = NSLock()
            private var enteredContinuation: CheckedContinuation<Void, Never>?
            private var resultContinuation: CheckedContinuation<Bool, Never>?
            private var entered = false

            func authorizationStatus() -> AVAuthorizationStatus { .notDetermined }

            func waitUntilEntered() async {
                let alreadyEntered = lock.withLock { entered }
                if alreadyEntered { return }
                await withCheckedContinuation { cont in
                    lock.withLock {
                        if entered {
                            cont.resume()
                        } else {
                            enteredContinuation = cont
                        }
                    }
                }
            }

            func resolve(granted: Bool) {
                let cont = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                    let c = resultContinuation
                    resultContinuation = nil
                    return c
                }
                cont?.resume(returning: granted)
            }

            func requestAccess() async -> Bool {
                await withCheckedContinuation { cont in
                    let toResume = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                        entered = true
                        resultContinuation = cont
                        let r = enteredContinuation
                        enteredContinuation = nil
                        return r
                    }
                    toResume?.resume()
                }
            }
        }

        let gate = GatedMicPermissionChecker()
        let capture = MockAudioCaptureEngine()
        let spy = SpyVoiceTextInjector()
        let coordinator = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_RACE2_KEY"),
            permissionChecker: gate,
            audioCapture: capture,
            textInjector: spy
        )

        coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        await gate.waitUntilEntered()
        coordinator.endPushToTalk()
        gate.resolve(granted: true)

        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.state != .idle && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(coordinator.state == .idle)
        #expect(capture.startCount == 0)
        #expect(capture.stopCount == 0)
        #expect(spy.operations.isEmpty)
    }

    @Test("RACE 4: Multi-finalTranscript session preserves all segments in pasteboardFallback mode")
    func multiFinalTranscriptSessionPreservesAllSegmentsWithPasteboardFallback() async throws {
        let responses: [Result<String, Error>] = [
            .success(#"{"setupComplete":{}}"#),
            .success(#"{"serverContent":{"interimInputTranscription":{"text":"First"}}}"#),
            .success(#"{"serverContent":{"inputTranscription":{"text":"First sentence.","languageCode":"en"}}}"#),
            .success(#"{"serverContent":{"interimInputTranscription":{"text":"Second"}}}"#),
            .success(#"{"serverContent":{"inputTranscription":{"text":"Second sentence.","languageCode":"en"}}}"#),
            .success(#"{"serverContent":{"generationComplete":true}}"#),
            .success(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_END","audioOffset":"2.0s"}}"#),
        ]
        let transport = ScriptedTransport(responses: responses, waitForStreamEnd: true)
        let spy = SpyVoiceTextInjector()
        let coordinator = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_RACE4_KEY"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x07, count: 3_200)]),
            textInjector: spy,
            transportFactory: { _, _ in transport },
            silenceTailDurationMs: 0
        )

        coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.state != .listening && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await coordinator.endPushToTalkAndWait()

        #expect(coordinator.state == .idle)
        #expect(spy.operations == [.pasteText("First sentence. Second sentence.")])

        // Also confirm pasteboardFallback: false preserves live TranscriptDiffer segments untouched.
        let liveTransport = ScriptedTransport(responses: responses, waitForStreamEnd: true)
        let liveSpy = SpyVoiceTextInjector()
        let liveCoordinator = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_RACE4_LIVE_KEY"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x07, count: 3_200)]),
            textInjector: liveSpy,
            transportFactory: { _, _ in liveTransport },
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )
        liveCoordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let liveDeadline = ContinuousClock.now + .seconds(2)
        while liveCoordinator.state != .listening && ContinuousClock.now < liveDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await liveCoordinator.endPushToTalkAndWait()
        #expect(liveCoordinator.state == .idle)
        #expect(liveSpy.renderedText() == "First sentence.Second sentence.")
    }

    @Test("RACE 5: Concurrent beginPushToTalk storm starts at most one capture per session with zero leaks")
    func concurrentBeginPushToTalkStormSingleStartAndZeroCaptureLeak() async throws {
        final class CountingCaptureEngine: AudioCaptureProviding, @unchecked Sendable {
            private let lock = NSLock()
            private var _starts = 0
            private var _stops = 0
            private var _active = false

            var starts: Int { lock.withLock { _starts } }
            var stops: Int { lock.withLock { _stops } }
            var isActive: Bool { lock.withLock { _active } }

            func startCapture(onFrame: @escaping @Sendable (Data) -> Void) throws {
                lock.withLock {
                    _starts += 1
                    _active = true
                }
            }

            func stopCapture() -> Data? {
                lock.withLock {
                    _stops += 1
                    _active = false
                    return nil
                }
            }
        }

        final class DelayedKeychainStore: KeychainStoring, @unchecked Sendable {
            private let delayUs: useconds_t
            init(delayUs: useconds_t = 1_000) { self.delayUs = delayUs }
            func readAPIKey() throws -> String? {
                if delayUs > 0 { usleep(delayUs) }
                return "DUMMY_RACE5_STORM_KEY"
            }
            func saveAPIKey(_ key: String) throws {}
            func deleteAPIKey() throws {}
        }

        for trial in 0..<50 {
            let capture = CountingCaptureEngine()
            let coordinator = VoiceTypingCoordinator(
                keychainStore: DelayedKeychainStore(delayUs: 1_500),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: capture,
                textInjector: SpyVoiceTextInjector(),
                transportFactory: { _, _ in
                    ScriptedTransport(
                        responses: [
                            .success(#"{"setupComplete":{}}"#),
                            .success(#"{"serverContent":{"inputTranscription":{"text":"ok"}}}"#),
                            .success(#"{"serverContent":{"generationComplete":true}}"#),
                        ],
                        waitForStreamEnd: true
                    )
                },
                flushTimeout: .milliseconds(50),
                silenceTailDurationMs: 0
            )

            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        await withCheckedContinuation { cont in
                            DispatchQueue.global(qos: .userInitiated).async {
                                coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
                                cont.resume()
                            }
                        }
                    }
                }
            }

            #expect(capture.starts == 1, "trial \(trial) double-started capture: starts=\(capture.starts)")

            if trial % 2 == 0 {
                coordinator.cancelPushToTalk()
                try await Task.sleep(for: .milliseconds(10))
            } else {
                await coordinator.endPushToTalkAndWait()
            }

            #expect(coordinator.state == .idle, "trial \(trial) stuck in \(coordinator.state)")
            #expect(capture.isActive == false, "trial \(trial) left capture active")
            #expect(capture.starts == capture.stops, "trial \(trial) leaked capture: starts=\(capture.starts) stops=\(capture.stops)")
        }

        // Also verify concurrent endPushToTalkAndWait while beginPushToTalk is still in readAPIKey() settles cleanly to .idle.
        for _ in 0..<15 {
            let capture = CountingCaptureEngine()
            let coordinator = VoiceTypingCoordinator(
                keychainStore: DelayedKeychainStore(delayUs: 8_000),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: capture,
                textInjector: SpyVoiceTextInjector(),
                transportFactory: { _, _ in
                    ScriptedTransport(
                        responses: [
                            .success(#"{"setupComplete":{}}"#),
                            .success(#"{"serverContent":{"inputTranscription":{"text":"ok"}}}"#),
                            .success(#"{"serverContent":{"generationComplete":true}}"#),
                        ],
                        waitForStreamEnd: true
                    )
                },
                flushTimeout: .milliseconds(50),
                silenceTailDurationMs: 0
            )

            let beginTask = Task.detached {
                coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
            }
            try await Task.sleep(for: .milliseconds(2))
            await coordinator.endPushToTalkAndWait()
            await beginTask.value

            #expect(coordinator.state == .idle)
            #expect(capture.isActive == false)
            #expect(capture.starts == capture.stops)
        }
    }

    @Test("RACE 6: Concurrent beginPushToTalk with failing readAPIKey, denied permission, or reconnect error never leaks active capture")
    func concurrentBeginWithFailingKeychainOrDeniedPermissionNeverLeaksCapture() async throws {
        final class CountingCaptureEngine: AudioCaptureProviding, @unchecked Sendable {
            private let lock = NSLock()
            private var _starts = 0
            private var _stops = 0
            private var _active = false

            var starts: Int { lock.withLock { _starts } }
            var stops: Int { lock.withLock { _stops } }
            var isActive: Bool { lock.withLock { _active } }

            func startCapture(onFrame: @escaping @Sendable (Data) -> Void) throws {
                lock.withLock {
                    _starts += 1
                    _active = true
                }
            }

            func stopCapture() -> Data? {
                lock.withLock {
                    _stops += 1
                    _active = false
                    return nil
                }
            }
        }

        final class AlternatingKeychainStore: KeychainStoring, @unchecked Sendable {
            private let lock = NSLock()
            private let firstReturnsNil: Bool
            private var callCount = 0

            init(firstReturnsNil: Bool) {
                self.firstReturnsNil = firstReturnsNil
            }

            func readAPIKey() throws -> String? {
                let idx = lock.withLock {
                    callCount += 1
                    return callCount
                }
                if firstReturnsNil {
                    if idx == 1 { return nil }
                    usleep(5_000)
                    return "DUMMY_RACE6_KEY"
                } else {
                    if idx == 1 { return "DUMMY_RACE6_KEY" }
                    usleep(5_000)
                    return nil
                }
            }

            func saveAPIKey(_ key: String) throws {}
            func deleteAPIKey() throws {}
        }

        final class AlternatingPermissionChecker: MicrophonePermissionChecking, @unchecked Sendable {
            private let lock = NSLock()
            private let firstDenied: Bool
            private var callCount = 0

            init(firstDenied: Bool) {
                self.firstDenied = firstDenied
            }

            func authorizationStatus() -> AVAuthorizationStatus {
                let idx = lock.withLock {
                    callCount += 1
                    return callCount
                }
                if firstDenied {
                    if idx == 1 { return .denied }
                    usleep(5_000)
                    return .authorized
                } else {
                    if idx == 1 { return .authorized }
                    usleep(5_000)
                    return .denied
                }
            }

            func requestAccess() async -> Bool { false }
        }

        // Case A: Concurrent beginPushToTalk where one call succeeds readAPIKey() and a racing call returns nil
        for trial in 0..<30 {
            let capture = CountingCaptureEngine()
            let coordinator = VoiceTypingCoordinator(
                keychainStore: AlternatingKeychainStore(firstReturnsNil: trial % 2 == 1),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: capture,
                textInjector: SpyVoiceTextInjector(),
                transportFactory: { _, _ in
                    ScriptedTransport(
                        responses: [
                            .success(#"{"setupComplete":{}}"#),
                            .success(#"{"serverContent":{"inputTranscription":{"text":"ok"}}}"#),
                            .success(#"{"serverContent":{"generationComplete":true}}"#),
                        ],
                        waitForStreamEnd: true
                    )
                },
                flushTimeout: .milliseconds(50),
                silenceTailDurationMs: 0
            )

            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        await withCheckedContinuation { cont in
                            DispatchQueue.global(qos: .userInitiated).async {
                                coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
                                cont.resume()
                            }
                        }
                    }
                }
            }

            await coordinator.endPushToTalkAndWait()

            #expect(capture.starts <= 1, "trial \(trial) started capture multiple times: \(capture.starts)")
            #expect(capture.isActive == false, "trial \(trial) leaked active capture in state \(coordinator.state)")
            #expect(capture.starts == capture.stops, "trial \(trial) starts=\(capture.starts) != stops=\(capture.stops) in state \(coordinator.state)")
        }

        // Case B: Concurrent beginPushToTalk where authorizationStatus() races between .authorized and .denied
        for trial in 0..<30 {
            let capture = CountingCaptureEngine()
            let coordinator = VoiceTypingCoordinator(
                keychainStore: MockKeychainStore(initial: "DUMMY_RACE6_PERM_KEY"),
                permissionChecker: AlternatingPermissionChecker(firstDenied: trial % 2 == 1),
                audioCapture: capture,
                textInjector: SpyVoiceTextInjector(),
                transportFactory: { _, _ in
                    ScriptedTransport(
                        responses: [
                            .success(#"{"setupComplete":{}}"#),
                            .success(#"{"serverContent":{"inputTranscription":{"text":"ok"}}}"#),
                            .success(#"{"serverContent":{"generationComplete":true}}"#),
                        ],
                        waitForStreamEnd: true
                    )
                },
                flushTimeout: .milliseconds(50),
                silenceTailDurationMs: 0
            )

            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        await withCheckedContinuation { cont in
                            DispatchQueue.global(qos: .userInitiated).async {
                                coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
                                cont.resume()
                            }
                        }
                    }
                }
            }

            await coordinator.endPushToTalkAndWait()

            #expect(capture.starts <= 1, "perm trial \(trial) started capture multiple times: \(capture.starts)")
            #expect(capture.isActive == false, "perm trial \(trial) leaked active capture in state \(coordinator.state)")
            #expect(capture.starts == capture.stops, "perm trial \(trial) starts=\(capture.starts) != stops=\(capture.stops) in state \(coordinator.state)")
        }

        // Case C: Capture starts, then reconnect fails -> coordinator enters .error(...) with capture stopped
        for trial in 0..<10 {
            let capture = CountingCaptureEngine()
            let coordinator = VoiceTypingCoordinator(
                keychainStore: MockKeychainStore(initial: "DUMMY_RACE6_ERR_KEY"),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: capture,
                textInjector: SpyVoiceTextInjector(),
                transportFactory: { _, _ in
                    ScriptedTransport(
                        responses: [.failure(GeminiLiveError.connectionFailed("boom"))],
                        waitForStreamEnd: false
                    )
                },
                flushTimeout: .milliseconds(50),
                silenceTailDurationMs: 0
            )

            coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                if case .error = coordinator.state { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard case .error = coordinator.state else {
                Issue.record("reconnect trial \(trial) expected .error state, got \(coordinator.state)")
                continue
            }
            #expect(capture.starts == 1)
            #expect(capture.isActive == false)
            #expect(capture.stops == 1)
        }
    }

    @Test("Tier 5 Gap 5: Multi-utterance PTT keeps receive loop alive across mid-hold finalization in both pasteboard and live modes")
    func multiUtteranceHoldBeforeAudioStreamEndPreservesUtteranceTwo() async throws {
        final class MultiUtteranceTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private let includeUtterance2Interims: Bool
            private var setupSent = false
            private var sawAudio = false
            private var sentUtterance1 = false
            private var streamEndSeen = false
            private var sentUtterance2 = false
            private var closed = false
            private var step = 0

            init(includeUtterance2Interims: Bool = false) {
                self.includeUtterance2Interims = includeUtterance2Interims
            }

            func sendText(_ text: String) async throws {
                lock.withLock {
                    if text.contains("audio") && text.contains("realtimeInput") {
                        sawAudio = true
                    }
                    if text.contains("audioStreamEnd") {
                        streamEndSeen = true
                    }
                }
            }

            func receiveText() async throws -> String {
                while true {
                    let payload: String? = lock.withLock {
                        if closed { return "CLOSED" }
                        if !setupSent {
                            setupSent = true
                            return #"{"setupComplete":{}}"#
                        }
                        if sawAudio && !sentUtterance1 {
                            if step == 0 {
                                step = 1
                                return #"{"serverContent":{"inputTranscription":{"text":"Hello.","languageCode":"en"}}}"#
                            }
                            if step == 1 {
                                step = 2
                                sentUtterance1 = true
                                return #"{"serverContent":{"generationComplete":true}}"#
                            }
                        }
                        if streamEndSeen && !sentUtterance2 {
                            if includeUtterance2Interims && step == 2 {
                                step = 3
                                return #"{"serverContent":{"interimInputTranscription":{"text":"Wor"}}}"#
                            }
                            if step <= 3 {
                                step = 4
                                return #"{"serverContent":{"inputTranscription":{"text":"World.","languageCode":"en"}}}"#
                            }
                            if step == 4 {
                                step = 5
                                sentUtterance2 = true
                                return #"{"serverContent":{"generationComplete":true}}"#
                            }
                        }
                        return nil
                    }
                    if payload == "CLOSED" {
                        throw CancellationError()
                    }
                    if let payload {
                        return payload
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }

            func close() async {
                lock.withLock { closed = true }
            }
        }

        // 1. Pasteboard fallback mode
        let pasteSpy = SpyVoiceTextInjector()
        let pasteCoord = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_MULTI_PTT_PASTE"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
            textInjector: pasteSpy,
            transportFactory: { _, _ in MultiUtteranceTransport() },
            flushTimeout: .milliseconds(500),
            silenceTailDurationMs: 0
        )
        pasteCoord.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)
        let d1 = ContinuousClock.now + .seconds(2)
        while pasteCoord.state != .listening && ContinuousClock.now < d1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(40))
        await pasteCoord.endPushToTalkAndWait()
        #expect(pasteCoord.state == .idle)
        #expect(pasteSpy.operations == [.pasteText("Hello. World.")])

        // 2. Live TranscriptDiffer mode (with interim revision on Utterance 2)
        let liveSpy = SpyVoiceTextInjector()
        let liveCoord = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_MULTI_PTT_LIVE"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
            textInjector: liveSpy,
            transportFactory: { _, _ in MultiUtteranceTransport(includeUtterance2Interims: true) },
            flushTimeout: .milliseconds(500),
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )
        liveCoord.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let d2 = ContinuousClock.now + .seconds(2)
        while liveCoord.state != .listening && ContinuousClock.now < d2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(40))
        await liveCoord.endPushToTalkAndWait()
        #expect(liveCoord.state == .idle)
        #expect(liveSpy.renderedText() == "Hello. World.")
    }

    @Test("Tier 5 Gap 6: SecretScrubber redacts Apple ASCII plist and NSDictionary header dumps when apiKey is nil")
    func secretScrubberRedactsASCIIPlistHeaderDumpsWithNilAPIKey() {
        let asciiPlist = #"{ "x-goog-api-key" = "DUMMY_SECRET_12345"; Authorization = "Bearer DUMMY_BEARER_999"; }"#
        let scrubbed = SecretScrubber.scrub(asciiPlist, apiKey: nil)
        #expect(!scrubbed.contains("DUMMY_SECRET_12345"))
        #expect(!scrubbed.contains("DUMMY_BEARER_999"))
        #expect(scrubbed.contains(#""x-goog-api-key" = "[REDACTED]""#))
        #expect(scrubbed.contains(#"Authorization = "Bearer [REDACTED]""#))

        let unquotedPlist = #"{ x-goog-api-key = DUMMY_RAW_555; "Authorization" = DUMMY_TOKEN_888; }"#
        let scrubbedUnquoted = SecretScrubber.scrub(unquotedPlist, apiKey: nil)
        #expect(!scrubbedUnquoted.contains("DUMMY_RAW_555"))
        #expect(!scrubbedUnquoted.contains("DUMMY_TOKEN_888"))
        #expect(scrubbedUnquoted.contains("x-goog-api-key = [REDACTED]"))
        #expect(scrubbedUnquoted.contains(#""Authorization" = [REDACTED]"#))
    }

    @Test("Tier 5 Iter 3 Gap 5: Empty final transcript after inter-utterance interim erases tentative space cleanly")
    func emptyFinalAfterInterUtteranceInterimAvoidsDoubleSpace() async throws {
        final class EmptySecondUtteranceTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var setupSent = false
            private var sawAudio = false
            private var streamEndSeen = false
            private var closed = false
            private var step = 0

            func sendText(_ text: String) async throws {
                lock.withLock {
                    if text.contains("audio") && text.contains("realtimeInput") {
                        sawAudio = true
                    }
                    if text.contains("audioStreamEnd") {
                        streamEndSeen = true
                    }
                }
            }

            func receiveText() async throws -> String {
                while true {
                    let payload: String? = lock.withLock {
                        if closed { return "CLOSED" }
                        if !setupSent {
                            setupSent = true
                            return #"{"setupComplete":{}}"#
                        }
                        if sawAudio && step < 5 {
                            step += 1
                            switch step {
                            case 1:
                                return #"{"serverContent":{"inputTranscription":{"text":"First.","languageCode":"en"}}}"#
                            case 2:
                                return #"{"serverContent":{"generationComplete":true}}"#
                            case 3:
                                return #"{"serverContent":{"interimInputTranscription":{"text":"Second"}}}"#
                            case 4:
                                return #"{"serverContent":{"inputTranscription":{"text":"","languageCode":"en"}}}"#
                            case 5:
                                return #"{"serverContent":{"generationComplete":true}}"#
                            default:
                                return nil
                            }
                        }
                        if streamEndSeen && step >= 5 && step < 7 {
                            step += 1
                            switch step {
                            case 6:
                                return #"{"serverContent":{"inputTranscription":{"text":"Third.","languageCode":"en"}}}"#
                            case 7:
                                return #"{"serverContent":{"generationComplete":true}}"#
                            default:
                                return nil
                            }
                        }
                        return nil
                    }
                    if payload == "CLOSED" {
                        throw CancellationError()
                    }
                    if let payload {
                        return payload
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }

            func close() async {
                lock.withLock { closed = true }
            }
        }

        let spy = SpyVoiceTextInjector()
        let coordinator = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_EMPTY_FINAL_KEY"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
            textInjector: spy,
            transportFactory: { _, _ in EmptySecondUtteranceTransport() },
            flushTimeout: .milliseconds(500),
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )

        coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let deadline = ContinuousClock.now + .seconds(2)
        while spy.operations.count < 3 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        await coordinator.endPushToTalkAndWait()

        #expect(coordinator.state == .idle)
        #expect(spy.renderedText() == "First. Third.")
        #expect(spy.operations == [
            .typeDiff(0, "First."),
            .typeDiff(0, " Second"),
            .typeDiff(7, ""),
            .typeDiff(0, " Third."),
        ])
    }

    @Test("Tier 5 Iter 4 Gap 2: Whitespace-only or leading-space interims preserve inter-utterance space across subsequent revisions")
    func whitespaceAndLeadingSpaceInterimsPreserveInterUtteranceSpace() async throws {
        final class SequenceTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private let preEndPayloads: [String]
            private let postEndPayloads: [String]
            private var setupSent = false
            private var sawAudio = false
            private var streamEndSeen = false
            private var closed = false
            private var preIdx = 0
            private var postIdx = 0

            init(preEndPayloads: [String], postEndPayloads: [String]) {
                self.preEndPayloads = preEndPayloads
                self.postEndPayloads = postEndPayloads
            }

            func sendText(_ text: String) async throws {
                lock.withLock {
                    if text.contains("audio") && text.contains("realtimeInput") {
                        sawAudio = true
                    }
                    if text.contains("audioStreamEnd") {
                        streamEndSeen = true
                    }
                }
            }

            func receiveText() async throws -> String {
                while true {
                    let payload: String? = lock.withLock {
                        if closed { return "CLOSED" }
                        if !setupSent {
                            setupSent = true
                            return #"{"setupComplete":{}}"#
                        }
                        if sawAudio && preIdx < preEndPayloads.count {
                            let next = preEndPayloads[preIdx]
                            preIdx += 1
                            return next
                        }
                        if streamEndSeen && preIdx >= preEndPayloads.count && postIdx < postEndPayloads.count {
                            let next = postEndPayloads[postIdx]
                            postIdx += 1
                            return next
                        }
                        return nil
                    }
                    if payload == "CLOSED" {
                        throw CancellationError()
                    }
                    if let payload {
                        return payload
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }

            func close() async {
                lock.withLock { closed = true }
            }
        }

        // Case 1: final("First.") -> generationComplete -> interim("   ") -> interim("Second") -> final("Second.") -> generationComplete
        let spy1 = SpyVoiceTextInjector()
        let coord1 = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_WS_INTERIM_1"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
            textInjector: spy1,
            transportFactory: { _, _ in
                SequenceTransport(
                    preEndPayloads: [
                        #"{"serverContent":{"inputTranscription":{"text":"First.","languageCode":"en"}}}"#,
                        #"{"serverContent":{"generationComplete":true}}"#,
                        #"{"serverContent":{"interimInputTranscription":{"text":"   "}}}"#,
                        #"{"serverContent":{"interimInputTranscription":{"text":"Second"}}}"#,
                    ],
                    postEndPayloads: [
                        #"{"serverContent":{"inputTranscription":{"text":"Second.","languageCode":"en"}}}"#,
                        #"{"serverContent":{"generationComplete":true}}"#,
                    ]
                )
            },
            flushTimeout: .milliseconds(500),
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )
        coord1.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let d1 = ContinuousClock.now + .seconds(2)
        while spy1.operations.count < 3 && ContinuousClock.now < d1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        await coord1.endPushToTalkAndWait()
        #expect(coord1.state == .idle)
        #expect(spy1.renderedText() == "First. Second.")

        // Case 2: final("First.") -> generationComplete -> interim("   ") -> final("") -> generationComplete -> final("Third.") -> generationComplete
        let spy2 = SpyVoiceTextInjector()
        let coord2 = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_WS_INTERIM_2"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
            textInjector: spy2,
            transportFactory: { _, _ in
                SequenceTransport(
                    preEndPayloads: [
                        #"{"serverContent":{"inputTranscription":{"text":"First.","languageCode":"en"}}}"#,
                        #"{"serverContent":{"generationComplete":true}}"#,
                        #"{"serverContent":{"interimInputTranscription":{"text":"   "}}}"#,
                        #"{"serverContent":{"inputTranscription":{"text":"","languageCode":"en"}}}"#,
                        #"{"serverContent":{"generationComplete":true}}"#,
                    ],
                    postEndPayloads: [
                        #"{"serverContent":{"inputTranscription":{"text":"Third.","languageCode":"en"}}}"#,
                        #"{"serverContent":{"generationComplete":true}}"#,
                    ]
                )
            },
            flushTimeout: .milliseconds(500),
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )
        coord2.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let d2 = ContinuousClock.now + .seconds(2)
        while spy2.operations.count < 3 && ContinuousClock.now < d2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        await coord2.endPushToTalkAndWait()
        #expect(coord2.state == .idle)
        #expect(spy2.renderedText() == "First. Third.")

        // Case 3: leading-space interim (" Second") revised to non-leading-space final ("Second."), and vice versa ("Second" -> " Second.")
        for (interim, finalText, tag) in [
            (" Second", "Second.", "LEAD_TO_PLAIN"),
            ("Second", " Second.", "PLAIN_TO_LEAD"),
        ] {
            let spy3 = SpyVoiceTextInjector()
            let coord3 = VoiceTypingCoordinator(
                keychainStore: MockKeychainStore(initial: "DUMMY_WS_INTERIM_\(tag)"),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
                textInjector: spy3,
                transportFactory: { _, _ in
                    SequenceTransport(
                        preEndPayloads: [
                            #"{"serverContent":{"inputTranscription":{"text":"First.","languageCode":"en"}}}"#,
                            #"{"serverContent":{"generationComplete":true}}"#,
                            #"{"serverContent":{"interimInputTranscription":{"text":"\#(interim)"}}}"#,
                        ],
                        postEndPayloads: [
                            #"{"serverContent":{"inputTranscription":{"text":"\#(finalText)","languageCode":"en"}}}"#,
                            #"{"serverContent":{"generationComplete":true}}"#,
                        ]
                    )
                },
                flushTimeout: .milliseconds(500),
                diffThrottleInterval: .zero,
                silenceTailDurationMs: 0
            )
            coord3.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
            let d3 = ContinuousClock.now + .seconds(2)
            while spy3.operations.count < 2 && ContinuousClock.now < d3 {
                try await Task.sleep(for: .milliseconds(5))
            }
            try await Task.sleep(for: .milliseconds(30))
            await coord3.endPushToTalkAndWait()
            #expect(coord3.state == .idle)
            #expect(spy3.renderedText() == "First. Second.", "Failed for \(tag)")
        }
    }

    @Test("Tier 5 Iter 5: Throttled whitespace-only interim does not leave trailing spaces on flushTimeout")
    func throttledWhitespaceOnlyInterimDoesNotLeaveTrailingSpacesOnTimeout() async throws {
        final class PreEndSequenceTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private let payloads: [String]
            private var setupSent = false
            private var sawAudio = false
            private var closed = false
            private var idx = 0

            init(payloads: [String]) {
                self.payloads = payloads
            }

            var allPreEndDelivered: Bool {
                lock.withLock { idx >= payloads.count }
            }

            func sendText(_ text: String) async throws {
                lock.withLock {
                    if text.contains("audio") && text.contains("realtimeInput") {
                        sawAudio = true
                    }
                }
            }

            func receiveText() async throws -> String {
                while true {
                    let next: String? = lock.withLock {
                        if closed { return "CLOSED" }
                        if !setupSent {
                            setupSent = true
                            return #"{"setupComplete":{}}"#
                        }
                        if sawAudio && idx < payloads.count {
                            let item = payloads[idx]
                            idx += 1
                            return item
                        }
                        return nil
                    }
                    if next == "CLOSED" {
                        throw CancellationError()
                    }
                    if let next {
                        return next
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }

            func close() async {
                lock.withLock { closed = true }
            }
        }

        // Case A: final("First.") -> generationComplete -> throttled interim("   ") -> flushTimeout
        let spyA = SpyVoiceTextInjector()
        let transportA = PreEndSequenceTransport(payloads: [
            #"{"serverContent":{"inputTranscription":{"text":"First.","languageCode":"en"}}}"#,
            #"{"serverContent":{"generationComplete":true}}"#,
            #"{"serverContent":{"interimInputTranscription":{"text":"   "}}}"#,
        ])
        let coordA = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_ITER5_WS_A"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
            textInjector: spyA,
            transportFactory: { _, _ in transportA },
            flushTimeout: .milliseconds(80),
            diffThrottleInterval: .milliseconds(60),
            silenceTailDurationMs: 0
        )
        coordA.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let dA = ContinuousClock.now + .seconds(2)
        while (!transportA.allPreEndDelivered || spyA.operations.isEmpty) && ContinuousClock.now < dA {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(10))
        await coordA.endPushToTalkAndWait()
        #expect(coordA.state == .idle)
        #expect(spyA.renderedText() == "First.")

        // Case B: final("First.") -> generationComplete -> live interim("Second") -> throttled interim("   ") -> flushTimeout backspaces " Second" cleanly
        final class DelayedWhitespaceTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var setupSent = false
            private var sawAudio = false
            private var closed = false
            private var step = 0
            private var deliveredTrailingWhitespace = false

            var allDelivered: Bool {
                lock.withLock { deliveredTrailingWhitespace }
            }

            func sendText(_ text: String) async throws {
                lock.withLock {
                    if text.contains("audio") && text.contains("realtimeInput") {
                        sawAudio = true
                    }
                }
            }

            func receiveText() async throws -> String {
                while true {
                    let currentStep: Int? = lock.withLock {
                        if closed { return -1 }
                        if !setupSent {
                            setupSent = true
                            return 0
                        }
                        if sawAudio && step < 4 {
                            step += 1
                            return step
                        }
                        return nil
                    }
                    switch currentStep {
                    case -1:
                        throw CancellationError()
                    case 0:
                        return #"{"setupComplete":{}}"#
                    case 1:
                        return #"{"serverContent":{"inputTranscription":{"text":"First.","languageCode":"en"}}}"#
                    case 2:
                        return #"{"serverContent":{"generationComplete":true}}"#
                    case 3:
                        try await Task.sleep(for: .milliseconds(75))
                        return #"{"serverContent":{"interimInputTranscription":{"text":"Second"}}}"#
                    case 4:
                        lock.withLock { deliveredTrailingWhitespace = true }
                        return #"{"serverContent":{"interimInputTranscription":{"text":"   "}}}"#
                    default:
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
            }

            func close() async {
                lock.withLock { closed = true }
            }
        }

        let spyB = SpyVoiceTextInjector()
        let transportB = DelayedWhitespaceTransport()
        let coordB = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_ITER5_WS_B"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
            textInjector: spyB,
            transportFactory: { _, _ in transportB },
            flushTimeout: .milliseconds(80),
            diffThrottleInterval: .milliseconds(60),
            silenceTailDurationMs: 0
        )
        coordB.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let dB = ContinuousClock.now + .seconds(2)
        while (!transportB.allDelivered || spyB.operations.count < 2) && ContinuousClock.now < dB {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(10))
        await coordB.endPushToTalkAndWait()
        #expect(coordB.state == .idle)
        #expect(spyB.renderedText() == "First.")
    }

    @Test("Tier 5 Iter 6 Gap 1: GeminiLiveClient.connect throws setupTimeout and reconnect retries even when transport.close() unblocks receiveText() first")
    func geminiLiveClientSetupTimeoutBeatsTransportCloseRace() async throws {
        enum UnblockMode: Sendable {
            case cancellationError
            case transportClosed
        }

        final class HangingYieldTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private let unblockMode: UnblockMode
            private var receiveContinuation: CheckedContinuation<String, Error>?
            private var closed = false

            init(unblockMode: UnblockMode) {
                self.unblockMode = unblockMode
            }

            func sendText(_ text: String) async throws {}

            func receiveText() async throws -> String {
                try await withCheckedThrowingContinuation { cont in
                    let immediateError: Error? = lock.withLock {
                        if closed {
                            return Self.error(for: unblockMode)
                        }
                        receiveContinuation = cont
                        return nil
                    }
                    if let immediateError {
                        cont.resume(throwing: immediateError)
                    }
                }
            }

            func close() async {
                let cont: CheckedContinuation<String, Error>? = lock.withLock {
                    closed = true
                    let c = receiveContinuation
                    receiveContinuation = nil
                    return c
                }
                cont?.resume(throwing: Self.error(for: unblockMode))
                // Yield so the unblocked receiveText() task wins group.next() ahead of throw GeminiLiveError.setupTimeout.
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(15))
            }

            private static func error(for mode: UnblockMode) -> Error {
                switch mode {
                case .cancellationError:
                    CancellationError()
                case .transportClosed:
                    GeminiLiveError.transportClosed(closeCode: 1000, reason: "closed during timeout")
                }
            }
        }

        for mode in [UnblockMode.cancellationError, UnblockMode.transportClosed] {
            let client = GeminiLiveClient(transportFactory: { _, _ in
                HangingYieldTransport(unblockMode: mode)
            })
            do {
                try await client.connect(apiKey: "DUMMY_RACE_TIMEOUT_KEY", setupTimeout: .milliseconds(30))
                Issue.record("Expected GeminiLiveError.setupTimeout for \(mode)")
            } catch let error as GeminiLiveError {
                #expect(error == .setupTimeout)
            }
        }

        // Verify reconnect() retries setupTimeout (does not abort on CancellationError) and succeeds on attempt 2.
        final class AttemptCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func next() -> Int { lock.withLock { count += 1; return count } }
        }
        let counter = AttemptCounter()
        let reconnectClient = GeminiLiveClient(transportFactory: { _, _ in
            if counter.next() == 1 {
                return HangingYieldTransport(unblockMode: .cancellationError)
            }
            return ScriptedTransport(responses: [.success(#"{"setupComplete":{}}"#)], waitForStreamEnd: false)
        })
        try await reconnectClient.reconnect(
            apiKey: "DUMMY_RACE_RECONNECT_KEY",
            setupTimeout: .milliseconds(30),
            maxAttempts: 2
        )
        await reconnectClient.close()
        #expect(counter.next() == 3)
    }

    @Test("Tier 5 Iter 6 Gap 1: VoiceTypingCoordinator recovers cleanly from transport CancellationError and timeout close race without wedging")
    func coordinatorRecoversFromTransportCancellationErrorAndTimeoutRace() async throws {
        final class CancelThrowingTransport: GeminiLiveTransport, @unchecked Sendable {
            func sendText(_ text: String) async throws {}
            func receiveText() async throws -> String {
                throw CancellationError()
            }
            func close() async {}
        }

        final class HangingYieldCancelTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var cont: CheckedContinuation<String, Error>?
            private var closed = false

            func sendText(_ text: String) async throws {}

            func receiveText() async throws -> String {
                try await withCheckedThrowingContinuation { continuation in
                    let alreadyClosed = lock.withLock {
                        if closed { return true }
                        cont = continuation
                        return false
                    }
                    if alreadyClosed {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            }

            func close() async {
                let pending = lock.withLock { () -> CheckedContinuation<String, Error>? in
                    closed = true
                    let c = cont
                    cont = nil
                    return c
                }
                pending?.resume(throwing: CancellationError())
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(15))
            }
        }

        final class ModeCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var attempt = 0
            func next() -> Int { lock.withLock { attempt += 1; return attempt } }
        }

        // Scenario 1: Transport throws CancellationError directly without cancelPushToTalk().
        let counter1 = ModeCounter()
        let capture1 = MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)])
        let spy1 = SpyVoiceTextInjector()
        let coord1 = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_CANCEL_RECOVER_1"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: capture1,
            textInjector: spy1,
            transportFactory: { _, _ in
                if counter1.next() == 1 {
                    return CancelThrowingTransport()
                }
                return ScriptedTransport(
                    responses: [
                        .success(#"{"setupComplete":{}}"#),
                        .success(#"{"serverContent":{"inputTranscription":{"text":"Recovered ok","languageCode":"en"}}}"#),
                        .success(#"{"serverContent":{"generationComplete":true}}"#),
                    ],
                    waitForStreamEnd: true
                )
            },
            setupTimeout: .milliseconds(60),
            flushTimeout: .milliseconds(300),
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )

        coord1.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        await coord1.endPushToTalkAndWait()
        #expect(coord1.state == .error("Voice transcription cancelled."))
        #expect(capture1.startCount == 1)
        #expect(capture1.stopCount == 1)

        // Subsequent beginPushToTalk must NOT be ignored and must complete normally.
        coord1.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let d1 = ContinuousClock.now + .seconds(2)
        while coord1.state != .listening && ContinuousClock.now < d1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(coord1.state == .listening)
        #expect(capture1.startCount == 2)
        await coord1.endPushToTalkAndWait()
        #expect(coord1.state == .idle)
        #expect(capture1.stopCount == 2)
        #expect(spy1.renderedText() == "Recovered ok")

        // Scenario 2: All reconnect attempts hit setupTimeout where transport.close() yields and resumes receiveText() with CancellationError.
        let counter2 = ModeCounter()
        let capture2 = MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)])
        let spy2 = SpyVoiceTextInjector()
        let coord2 = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_TIMEOUT_RACE_2"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: capture2,
            textInjector: spy2,
            transportFactory: { _, _ in
                if counter2.next() <= 2 {
                    return HangingYieldCancelTransport()
                }
                return ScriptedTransport(
                    responses: [
                        .success(#"{"setupComplete":{}}"#),
                        .success(#"{"serverContent":{"inputTranscription":{"text":"After timeout","languageCode":"en"}}}"#),
                        .success(#"{"serverContent":{"generationComplete":true}}"#),
                    ],
                    waitForStreamEnd: true
                )
            },
            setupTimeout: .milliseconds(35),
            flushTimeout: .milliseconds(300),
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )

        coord2.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        await coord2.endPushToTalkAndWait()
        if case .error(let message) = coord2.state {
            #expect(message.contains("setupTimeout"))
        } else {
            Issue.record("Expected .error(setupTimeout), got \(coord2.state)")
        }
        #expect(capture2.startCount == 1)
        #expect(capture2.stopCount == 1)

        // Subsequent session recovers cleanly.
        coord2.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let d2 = ContinuousClock.now + .seconds(2)
        while coord2.state != .listening && ContinuousClock.now < d2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(coord2.state == .listening)
        #expect(capture2.startCount == 2)
        await coord2.endPushToTalkAndWait()
        #expect(coord2.state == .idle)
        #expect(capture2.stopCount == 2)
        #expect(spy2.renderedText() == "After timeout")
    }

    @Test("VoiceTranscriptNormalizer deduplicates cumulative Thai prefixes and normalizes word-segmented Thai spaces without altering normal prose")
    func transcriptNormalizerDedupAndThaiSpacing() {
        // 1. Cumulative extension dedup (exact bug from live dictation)
        var segs1: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &segs1, incoming: "ตอนแรกคิดว่ามันจะรีมิตแค่ 500,000 token")
        VoiceTranscriptNormalizer.mergeSegment(
            into: &segs1,
            incoming: "ตอนแรกคิดว่ามันจะรีมิตแค่ 500,000 token แต่ไม่ใช่ เพราะของจริงมันก็คือตัว TPM"
        )
        #expect(
            VoiceTranscriptNormalizer.assembleFinalText(segments: segs1)
                == "ตอนแรกคิดว่ามันจะรีมิตแค่ 500,000 token แต่ไม่ใช่ เพราะของจริงมันก็คือตัว TPM"
        )

        // 2. Exact duplicate clause echo dedup
        var segs2: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &segs2, incoming: "เดี๋ยวขอไปเอาของก่อน")
        VoiceTranscriptNormalizer.mergeSegment(into: &segs2, incoming: "เดี๋ยวขอไปเอาของก่อน")
        VoiceTranscriptNormalizer.mergeSegment(into: &segs2, incoming: "ค่อยมาแก้")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: segs2) == "เดี๋ยวขอไปเอาของก่อน ค่อยมาแก้")

        // 3. Word-by-word Thai ASR spacing artifact collapsed while keeping English/mixed spaces intact
        let tokenizedThai = "ว่า แต่ ไอ้ ตัว แอป เรา มัน ไม่ ใช่ ไอ้ ตัว app key longer ไม่ งั้น โดน ด่า ยับ แน่ นอน"
        #expect(
            VoiceTranscriptNormalizer.normalizeThaiWordSpacing(tokenizedThai)
                == "ว่าแต่ไอ้ตัวแอปเรามันไม่ใช่ไอ้ตัว app key longer ไม่งั้นโดนด่ายับแน่นอน"
        )

        let tokenizedThai2 = "เอา จริง แทบ ไม่ ต้อง พิมพ์ แล้ว ตอน นี้ มี ฟีเจอร์ ที่ เรา ทำ แก้ คำ แค่ ไอ้ ตัว ที่ พิมพ์ ตาม เสียง นี่ ก็ แม่น สุด ๆ แล้ว ตาม สไตล์ ของ Google"
        #expect(
            VoiceTranscriptNormalizer.normalizeThaiWordSpacing(tokenizedThai2)
                == "เอาจริงแทบไม่ต้องพิมพ์แล้วตอนนี้มีฟีเจอร์ที่เราทำแก้คำแค่ไอ้ตัวที่พิมพ์ตามเสียงนี่ก็แม่นสุดๆแล้วตามสไตล์ของ Google"
        )

        // 4. Normal Thai clause spacing is preserved untouched
        let normalThai = "อันนี้เทสพิมพ์ผ่านด้วยเสียง ไม่รู้ว่าโอเคไหม ลองเช็คดู ผ่านๆๆๆ"
        #expect(VoiceTranscriptNormalizer.normalizeThaiWordSpacing(normalThai) == normalThai)

        // 5. Latin mid-word overlap is never clipped (both prefix and suffix/prefix)
        var latinSegs: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &latinSegs, incoming: "application")
        VoiceTranscriptNormalizer.mergeSegment(into: &latinSegs, incoming: "cationic")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: latinSegs) == "application cationic")

        // 6. Short exact duplicates (< 6 scalars) are preserved identically in both modes
        var shortOkSegs: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &shortOkSegs, incoming: "ok")
        VoiceTranscriptNormalizer.mergeSegment(into: &shortOkSegs, incoming: "ok")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: shortOkSegs) == "ok ok")
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "ok",
                committedFullText: "ok",
                lastFinalizedSegment: "ok"
            ) == .init(text: "ok", strippedOverlap: false, strippedTrailingPunctuation: false)
        )

        var shortHelloSegs: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &shortHelloSegs, incoming: "Hello")
        VoiceTranscriptNormalizer.mergeSegment(into: &shortHelloSegs, incoming: "Hello")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: shortHelloSegs) == "Hello Hello")
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "Hello",
                committedFullText: "Hello",
                lastFinalizedSegment: "Hello"
            ) == .init(text: "Hello", strippedOverlap: false, strippedTrailingPunctuation: false)
        )

        // 7. Short & ASCII alphanumeric mid-word prefixes are never stripped
        for (first, second) in [
            ("ok", "okay"),
            ("I", "It works"),
            ("server", "servers are down"),
            ("application", "applications"),
        ] {
            var segs: [String] = []
            VoiceTranscriptNormalizer.mergeSegment(into: &segs, incoming: first)
            VoiceTranscriptNormalizer.mergeSegment(into: &segs, incoming: second)
            #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: segs) == "\(first) \(second)")
            let liveResult = VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: second,
                committedFullText: first,
                lastFinalizedSegment: first
            )
            #expect(liveResult == .init(text: second, strippedOverlap: false, strippedTrailingPunctuation: false))
        }

        // 8. Thai no-space continuation & suffix-prefix overlap preserve exact spacing (no bogus space)
        var thaiContSegs: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &thaiContSegs, incoming: "เดี๋ยวขอไปเอาของก่อน")
        VoiceTranscriptNormalizer.mergeSegment(into: &thaiContSegs, incoming: "เดี๋ยวขอไปเอาของก่อนนะครับ")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: thaiContSegs) == "เดี๋ยวขอไปเอาของก่อนนะครับ")
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "เดี๋ยวขอไปเอาของก่อนนะครับ",
                committedFullText: "เดี๋ยวขอไปเอาของก่อน",
                lastFinalizedSegment: "เดี๋ยวขอไปเอาของก่อน"
            ) == .init(text: "นะครับ", strippedOverlap: true, strippedTrailingPunctuation: false)
        )

        var suffixNoSpaceSegs: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &suffixNoSpaceSegs, incoming: "เดี๋ยวไปเอาของก่อน")
        VoiceTranscriptNormalizer.mergeSegment(into: &suffixNoSpaceSegs, incoming: "เอาของก่อนนะครับ")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: suffixNoSpaceSegs) == "เดี๋ยวไปเอาของก่อนนะครับ")
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "เอาของก่อนนะครับ",
                committedFullText: "เดี๋ยวไปเอาของก่อน",
                lastFinalizedSegment: "เดี๋ยวไปเอาของก่อน"
            ) == .init(text: "นะครับ", strippedOverlap: true, strippedTrailingPunctuation: false)
        )

        var suffixWithSpaceSegs: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &suffixWithSpaceSegs, incoming: "เดี๋ยวไปเอาของก่อน")
        VoiceTranscriptNormalizer.mergeSegment(into: &suffixWithSpaceSegs, incoming: "เอาของก่อน ค่อยมาแก้")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: suffixWithSpaceSegs) == "เดี๋ยวไปเอาของก่อน ค่อยมาแก้")
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "เอาของก่อน ค่อยมาแก้",
                committedFullText: "เดี๋ยวไปเอาของก่อน",
                lastFinalizedSegment: "เดี๋ยวไปเอาของก่อน"
            ) == .init(text: " ค่อยมาแก้", strippedOverlap: true, strippedTrailingPunctuation: false)
        )

        // 9. English punctuation revisions & equal-length punctuationless echo preservation
        var echoPunctSegs: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &echoPunctSegs, incoming: "Hello world.")
        VoiceTranscriptNormalizer.mergeSegment(into: &echoPunctSegs, incoming: "Hello world")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: echoPunctSegs) == "Hello world.")
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "Hello world",
                committedFullText: "Hello world.",
                lastFinalizedSegment: "Hello world."
            ) == .init(text: "", strippedOverlap: true, strippedTrailingPunctuation: true)
        )
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "Hello world.",
                committedFullText: "Hello world",
                lastFinalizedSegment: "Hello world"
            ) == .init(text: ".", strippedOverlap: true, strippedTrailingPunctuation: false)
        )
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "Hello world, how are you?",
                committedFullText: "Hello world",
                lastFinalizedSegment: "Hello world"
            ) == .init(text: ", how are you?", strippedOverlap: true, strippedTrailingPunctuation: false)
        )
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "Hello world?",
                committedFullText: "Hello world.",
                lastFinalizedSegment: "Hello world."
            ) == .init(text: "", strippedOverlap: true, strippedTrailingPunctuation: true)
        )
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "Hello world, how are you?",
                committedFullText: "Hello world.",
                lastFinalizedSegment: "Hello world."
            ) == .init(text: " how are you?", strippedOverlap: true, strippedTrailingPunctuation: true)
        )
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "Hello world , how are you?",
                committedFullText: "Hello world.",
                lastFinalizedSegment: "Hello world."
            ) == .init(text: " how are you?", strippedOverlap: true, strippedTrailingPunctuation: true)
        )
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "Hello world ,how are you?",
                committedFullText: "Hello world.",
                lastFinalizedSegment: "Hello world."
            ) == .init(text: " how are you?", strippedOverlap: true, strippedTrailingPunctuation: true)
        )

        // 10. Consistent joinSegments + cross-format tokenized <-> merged Thai deduplication
        #expect(VoiceTranscriptNormalizer.joinSegments(["สวัสดี", "ครับ"]) == "สวัสดี ครับ")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: ["เอา", "จริง", "แทบ", "ไม่"]) == "เอาจริงแทบไม่")

        var crossFormatSegs: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &crossFormatSegs, incoming: "เอา จริง แทบ ไม่")
        VoiceTranscriptNormalizer.mergeSegment(into: &crossFormatSegs, incoming: "เอาจริงแทบไม่ต้องพิมพ์แล้ว")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: crossFormatSegs) == "เอาจริงแทบไม่ต้องพิมพ์แล้ว")
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "เอาจริงแทบไม่ต้องพิมพ์แล้ว",
                committedFullText: "เอา จริง แทบ ไม่",
                lastFinalizedSegment: "เอา จริง แทบ ไม่"
            ) == .init(text: "ต้องพิมพ์แล้ว", strippedOverlap: true, strippedTrailingPunctuation: false)
        )

        // Continuing tokenized Thai run across utterances collapses boundary identically to pasteboard
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "ว่า แต่ ไอ้ ตัว แอป เรา มัน",
                committedFullText: "ว่า แต่ ไอ้ ตัว แอป",
                lastFinalizedSegment: "ว่า แต่ ไอ้ ตัว แอป"
            ) == .init(text: "เรามัน", strippedOverlap: true, strippedTrailingPunctuation: false)
        )

        // Tail-overlap from collapsed Thai run into <4-token continuation collapses identically to pasteboard
        var tailOverlapThaiSegs: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &tailOverlapThaiSegs, incoming: "เอา จริง แทบ ไม่")
        VoiceTranscriptNormalizer.mergeSegment(into: &tailOverlapThaiSegs, incoming: "แทบ ไม่ ต้อง")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: tailOverlapThaiSegs) == "เอาจริงแทบไม่ต้อง")
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "แทบ ไม่ ต้อง",
                committedFullText: "เอา จริง แทบ ไม่",
                lastFinalizedSegment: "เอา จริง แทบ ไม่"
            ) == .init(text: "ต้อง", strippedOverlap: true, strippedTrailingPunctuation: false)
        )

        // Tail-overlap into mixed English retains space before Latin token
        var tailOverlapMixedSegs: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &tailOverlapMixedSegs, incoming: "ว่า แต่ ไอ้ ตัว แอป เรา")
        VoiceTranscriptNormalizer.mergeSegment(into: &tailOverlapMixedSegs, incoming: "แอป เรา app ใหม่")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: tailOverlapMixedSegs) == "ว่าแต่ไอ้ตัวแอปเรา app ใหม่")
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "แอป เรา app ใหม่",
                committedFullText: "ว่า แต่ ไอ้ ตัว แอป เรา",
                lastFinalizedSegment: "ว่า แต่ ไอ้ ตัว แอป เรา"
            ) == .init(text: " app ใหม่", strippedOverlap: true, strippedTrailingPunctuation: false)
        )

        // Short 4-token Thai run (raw >= 6 scalars, normalized < 6 scalars) stays aligned across Pass 2 fallback
        var shortThaiRunSegs: [String] = []
        VoiceTranscriptNormalizer.mergeSegment(into: &shortThaiRunSegs, incoming: "ก ข ค ง")
        VoiceTranscriptNormalizer.mergeSegment(into: &shortThaiRunSegs, incoming: "ก ข ค ง จ")
        #expect(VoiceTranscriptNormalizer.assembleFinalText(segments: shortThaiRunSegs) == "กขคงจ")
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "ก ข ค ง จ",
                committedFullText: "ก ข ค ง",
                lastFinalizedSegment: "ก ข ค ง"
            ) == .init(text: "จ", strippedOverlap: true, strippedTrailingPunctuation: false)
        )

        // <4-token tokenized utterance extended into >=4-token incoming never duplicates in live mode
        #expect(
            VoiceTranscriptNormalizer.stripCommittedOverlap(
                incoming: "เอา จริง แทบ ไม่ ต้อง พิมพ์ แล้ว",
                committedFullText: "เอา จริง แทบ",
                lastFinalizedSegment: "เอา จริง แทบ"
            ) == .init(text: " ไม่ต้องพิมพ์แล้ว", strippedOverlap: true, strippedTrailingPunctuation: false)
        )

        // 11. Trailing sentence punctuation preserves short-Thai run collapse without gluing next clause
        #expect(
            VoiceTranscriptNormalizer.normalizeThaiWordSpacing("เอา จริง แทบ ไม่.")
                == "เอาจริงแทบไม่."
        )
        #expect(
            VoiceTranscriptNormalizer.normalizeThaiWordSpacing("เอา จริง แทบ ไม่, แต่ เรา ทำ ได้ นะ")
                == "เอาจริงแทบไม่, แต่เราทำได้นะ"
        )
        #expect(
            VoiceTranscriptNormalizer.normalizeThaiWordSpacing("สวัสดี. ครับ เรา ไป")
                == "สวัสดี. ครับ เรา ไป"
        )
    }

    @Test("VoiceTypingCoordinator prevents cumulative clause duplication in both pasteboard and live modes")
    func voiceCoordinatorPreventsCumulativeClauseDuplicationInBothModes() async throws {
        // Mirrors real mid-hold PTT: Utterance 1 finalizes + completes DURING hold (before audioStreamEnd),
        // then Utterance 2 arrives cumulatively after audioStreamEnd repeating the Utterance 1 prefix.
        final class CumulativeMultiUtteranceTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private let preEndPayloads: [String]
            private let postEndPayloads: [String]
            private var setupSent = false
            private var sawAudio = false
            private var preIdx = 0
            private var polledAfterPreEnd = false
            private var streamEndSeen = false
            private var postIdx = 0
            private var closed = false

            init(preEndPayloads: [String], postEndPayloads: [String]) {
                self.preEndPayloads = preEndPayloads
                self.postEndPayloads = postEndPayloads
            }

            /// True only after `receiveTask` has finished handling the final pre-end payload
            /// and looped back into `receiveText()` awaiting `audioStreamEnd`.
            var didFinishHandlingPreEndPayloads: Bool {
                lock.withLock { polledAfterPreEnd }
            }

            func sendText(_ text: String) async throws {
                lock.withLock {
                    if text.contains("audio") && text.contains("realtimeInput") {
                        sawAudio = true
                    }
                    if text.contains("audioStreamEnd") {
                        streamEndSeen = true
                    }
                }
            }

            func receiveText() async throws -> String {
                while true {
                    let payload: String? = lock.withLock {
                        if closed { return "CLOSED" }
                        if !setupSent {
                            setupSent = true
                            return #"{"setupComplete":{}}"#
                        }
                        if sawAudio && preIdx < preEndPayloads.count {
                            let next = preEndPayloads[preIdx]
                            preIdx += 1
                            return next
                        }
                        if sawAudio && preIdx >= preEndPayloads.count && !streamEndSeen {
                            polledAfterPreEnd = true
                        }
                        if streamEndSeen && preIdx >= preEndPayloads.count && postIdx < postEndPayloads.count {
                            let next = postEndPayloads[postIdx]
                            postIdx += 1
                            return next
                        }
                        return nil
                    }
                    if payload == "CLOSED" {
                        throw CancellationError()
                    }
                    if let payload {
                        return payload
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }

            func close() async {
                lock.withLock { closed = true }
            }
        }

        func runDualModeScenario(
            tag: String,
            preEndPayloads: [String],
            postEndPayloads: [String],
            expectedPreEndLiveText: String,
            expectedPasteboardText: String,
            expectedLiveText: String
        ) async throws {
            // 1. Pasteboard fallback mode (Terminals)
            let pasteTransport = CumulativeMultiUtteranceTransport(
                preEndPayloads: preEndPayloads,
                postEndPayloads: postEndPayloads
            )
            let pasteSpy = SpyVoiceTextInjector()
            let pasteCoord = VoiceTypingCoordinator(
                keychainStore: MockKeychainStore(initial: "DUMMY_PASTE_\(tag)"),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
                textInjector: pasteSpy,
                transportFactory: { _, _ in pasteTransport },
                flushTimeout: .milliseconds(500),
                silenceTailDurationMs: 0
            )
            pasteCoord.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)
            let d1 = ContinuousClock.now + .seconds(2)
            while (!pasteTransport.didFinishHandlingPreEndPayloads || pasteCoord.state != .listening) && ContinuousClock.now < d1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(pasteTransport.didFinishHandlingPreEndPayloads, "Pre-end payloads not handled for paste \(tag)")
            await pasteCoord.endPushToTalkAndWait()
            #expect(pasteCoord.state == .idle)
            #expect(pasteSpy.operations == [.pasteText(expectedPasteboardText)], "Paste mismatch for \(tag)")

            // 2. Live streaming mode (Browsers / Electron / AppKit)
            let liveTransport = CumulativeMultiUtteranceTransport(
                preEndPayloads: preEndPayloads,
                postEndPayloads: postEndPayloads
            )
            let liveSpy = SpyVoiceTextInjector()
            let liveCoord = VoiceTypingCoordinator(
                keychainStore: MockKeychainStore(initial: "DUMMY_LIVE_\(tag)"),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
                textInjector: liveSpy,
                transportFactory: { _, _ in liveTransport },
                flushTimeout: .milliseconds(500),
                diffThrottleInterval: .zero,
                silenceTailDurationMs: 0
            )
            liveCoord.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
            let d2 = ContinuousClock.now + .seconds(2)
            while (!liveTransport.didFinishHandlingPreEndPayloads || liveSpy.renderedText() != expectedPreEndLiveText)
                    && ContinuousClock.now < d2 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(liveTransport.didFinishHandlingPreEndPayloads, "Pre-end payloads not handled for live \(tag)")
            #expect(liveSpy.renderedText() == expectedPreEndLiveText, "Pre-end live text mismatch for \(tag)")
            await liveCoord.endPushToTalkAndWait()
            #expect(liveCoord.state == .idle)
            #expect(liveSpy.renderedText() == expectedLiveText, "Live mismatch for \(tag)")
        }

        // Scenario A: Real-world Thai cumulative clause repetition with space between clauses
        try await runDualModeScenario(
            tag: "THAI_CUMULATIVE_SPACE",
            preEndPayloads: [
                #"{"serverContent":{"interimInputTranscription":{"text":"เดี๋ยวขอไปเอาของก่อน"}}}"#,
                #"{"serverContent":{"inputTranscription":{"text":"เดี๋ยวขอไปเอาของก่อน","languageCode":"th"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            postEndPayloads: [
                #"{"serverContent":{"interimInputTranscription":{"text":"เดี๋ยวขอไปเอาของก่อน ค่อยมาแก้"}}}"#,
                #"{"serverContent":{"inputTranscription":{"text":"เดี๋ยวขอไปเอาของก่อน ค่อยมาแก้ เป็นตอนถึงแล้วเดี๋ยวทักบอกอีกที","languageCode":"th"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            expectedPreEndLiveText: "เดี๋ยวขอไปเอาของก่อน",
            expectedPasteboardText: "เดี๋ยวขอไปเอาของก่อน ค่อยมาแก้ เป็นตอนถึงแล้วเดี๋ยวทักบอกอีกที",
            expectedLiveText: "เดี๋ยวขอไปเอาของก่อน ค่อยมาแก้ เป็นตอนถึงแล้วเดี๋ยวทักบอกอีกที"
        )

        // Scenario B: Thai no-space continuation (must NOT insert bogus space in live mode)
        try await runDualModeScenario(
            tag: "THAI_NO_SPACE_CONT",
            preEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"เดี๋ยวขอไปเอาของก่อน","languageCode":"th"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            postEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"เดี๋ยวขอไปเอาของก่อนนะครับ","languageCode":"th"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            expectedPreEndLiveText: "เดี๋ยวขอไปเอาของก่อน",
            expectedPasteboardText: "เดี๋ยวขอไปเอาของก่อนนะครับ",
            expectedLiveText: "เดี๋ยวขอไปเอาของก่อนนะครับ"
        )

        // Scenario C: Continuing word-segmented Thai run across utterances (live == pasteboard parity)
        try await runDualModeScenario(
            tag: "TOKENIZED_THAI_CONT",
            preEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"ว่า แต่ ไอ้ ตัว แอป","languageCode":"th"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            postEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"ว่า แต่ ไอ้ ตัว แอป เรา มัน","languageCode":"th"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            expectedPreEndLiveText: "ว่าแต่ไอ้ตัวแอป",
            expectedPasteboardText: "ว่าแต่ไอ้ตัวแอปเรามัน",
            expectedLiveText: "ว่าแต่ไอ้ตัวแอปเรามัน"
        )

        // Scenario D: English punctuation addition without space + trailing whitespace on Utterance 1 avoiding double space
        try await runDualModeScenario(
            tag: "EN_PUNCT_ADD",
            preEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"Hello world","languageCode":"en"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            postEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"Hello world, how are you?","languageCode":"en"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            expectedPreEndLiveText: "Hello world",
            expectedPasteboardText: "Hello world, how are you?",
            expectedLiveText: "Hello world, how are you?"
        )

        // Scenario E: Trailing whitespace on Utterance 1 never creates double space before Utterance 2
        try await runDualModeScenario(
            tag: "TRAILING_WS_NO_DOUBLE_SPACE",
            preEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"Hello world ","languageCode":"en"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            postEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"Next sentence.","languageCode":"en"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            expectedPreEndLiveText: "Hello world",
            expectedPasteboardText: "Hello world Next sentence.",
            expectedLiveText: "Hello world Next sentence."
        )

        // Scenario F: Short exact repeat ("ok" + "ok") preserved in BOTH modes
        try await runDualModeScenario(
            tag: "SHORT_REPEAT_PARITY",
            preEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"ok","languageCode":"en"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            postEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"ok","languageCode":"en"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            expectedPreEndLiveText: "ok",
            expectedPasteboardText: "ok ok",
            expectedLiveText: "ok ok"
        )

        // Scenario G: Tail-overlap from collapsed Thai run into <4-token continuation stays aligned across both modes
        try await runDualModeScenario(
            tag: "THAI_TAIL_OVERLAP_PARITY",
            preEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"เอา จริง แทบ ไม่","languageCode":"th"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            postEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"แทบ ไม่ ต้อง","languageCode":"th"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            expectedPreEndLiveText: "เอาจริงแทบไม่",
            expectedPasteboardText: "เอาจริงแทบไม่ต้อง",
            expectedLiveText: "เอาจริงแทบไม่ต้อง"
        )

        // Scenario H: Leading space before punctuation after committed period avoids ". ," in live mode
        try await runDualModeScenario(
            tag: "SPACED_PUNCT_REVISION",
            preEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"Hello world.","languageCode":"en"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            postEndPayloads: [
                #"{"serverContent":{"inputTranscription":{"text":"Hello world , how are you?","languageCode":"en"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
            ],
            expectedPreEndLiveText: "Hello world.",
            expectedPasteboardText: "Hello world , how are you?",
            expectedLiveText: "Hello world. how are you?"
        )
    }

    @Test("Long-hold resilience: generous WebSocket timeouts, goAway parsing, seamless mid-hold reconnect, and error flush")
    func longHoldResilienceTimeoutsGoAwayAndMidHoldReconnect() async throws {
        // 1. Verify transport timeout defaults prevent the 20s idle / 60s hard-kill bug.
        #expect(URLSessionGeminiLiveTransport.defaultRequestTimeout >= 300)
        #expect(URLSessionGeminiLiveTransport.defaultResourceTimeout >= 3_600)
        #expect(URLSessionGeminiLiveTransport.defaultPingInterval > 0)
        #expect(URLSessionGeminiLiveTransport.defaultPingTimeout > 0)
        #expect(URLSessionGeminiLiveTransport.defaultPingTimeout <= 15)

        // 2. Verify goAway server event parsing.
        #expect(
            GeminiLiveClient.parseServerEvents(from: #"{"goAway":{"timeLeft":"30s"}}"#)
                == [.goAway(timeLeft: "30s")]
        )
        #expect(
            GeminiLiveClient.parseServerEvents(from: #"{"goAway":{}}"#)
                == [.goAway(timeLeft: nil)]
        )

        // Helper transport for multi-connection mid-hold reconnect scenarios.
        final class PhasedReconnectTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private let payloads: [Result<String, Error>]
            private let waitForStreamEndAfterSetup: Bool
            private var setupSent = false
            private var sawAudio = false
            private var streamEndSeen = false
            private var index = 0
            private var closed = false
            private var emittedAllPayloads = false

            init(payloads: [Result<String, Error>], waitForStreamEndAfterSetup: Bool = false) {
                self.payloads = payloads
                self.waitForStreamEndAfterSetup = waitForStreamEndAfterSetup
            }

            var didReceiveSetupAndWait: Bool {
                lock.withLock { setupSent && emittedAllPayloads }
            }

            var didSendSetup: Bool {
                lock.withLock { setupSent }
            }

            func sendText(_ text: String) async throws {
                let isClosed = lock.withLock { () -> Bool in
                    if closed { return true }
                    if text.contains("audio") && text.contains("realtimeInput") {
                        sawAudio = true
                    }
                    if text.contains("audioStreamEnd") {
                        streamEndSeen = true
                    }
                    return false
                }
                if isClosed {
                    throw GeminiLiveError.connectionFailed("closed")
                }
            }

            func receiveText() async throws -> String {
                while true {
                    let next: Result<String, Error>? = lock.withLock {
                        if closed { return .failure(CancellationError()) }
                        if !setupSent {
                            setupSent = true
                            return .success(#"{"setupComplete":{}}"#)
                        }
                        if waitForStreamEndAfterSetup && !streamEndSeen {
                            emittedAllPayloads = true
                            return nil
                        }
                        if !waitForStreamEndAfterSetup && !sawAudio {
                            return nil
                        }
                        if index < payloads.count {
                            let item = payloads[index]
                            index += 1
                            return item
                        }
                        emittedAllPayloads = true
                        return nil
                    }
                    if let next {
                        return try next.get()
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }

            func close() async {
                lock.withLock { closed = true }
            }
        }

        final class ConnectionTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            private var states: [VoiceSessionState] = []

            func nextConnectionIndex() -> Int {
                lock.withLock {
                    count += 1
                    return count
                }
            }

            var connectionCount: Int { lock.withLock { count } }

            func recordState(_ s: VoiceSessionState) {
                lock.withLock { states.append(s) }
            }

            var recordedStates: [VoiceSessionState] { lock.withLock { states } }
        }

        // 3. Mid-hold goAway triggers proactive seamless reconnect in BOTH pasteboard and live modes.
        for pasteboardMode in [true, false] {
            let tracker = ConnectionTracker()
            let conn2 = PhasedReconnectTransport(
                payloads: [
                    .success(#"{"serverContent":{"inputTranscription":{"text":"ต่อช่วงสองได้เลย","languageCode":"th"}}}"#),
                    .success(#"{"serverContent":{"generationComplete":true}}"#),
                ],
                waitForStreamEndAfterSetup: true
            )
            let capture = MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)])
            let spy = SpyVoiceTextInjector()
            let coord = VoiceTypingCoordinator(
                keychainStore: MockKeychainStore(initial: "DUMMY_GOAWAY_\(pasteboardMode)"),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: capture,
                textInjector: spy,
                transportFactory: { _, _ in
                    let idx = tracker.nextConnectionIndex()
                    if idx == 1 {
                        return PhasedReconnectTransport(
                            payloads: [
                                .success(#"{"serverContent":{"inputTranscription":{"text":"ข้อความช่วงแรก","languageCode":"th"}}}"#),
                                .success(#"{"serverContent":{"generationComplete":true}}"#),
                                .success(#"{"goAway":{"timeLeft":"10s"}}"#),
                            ],
                            waitForStreamEndAfterSetup: false
                        )
                    }
                    return conn2
                },
                flushTimeout: .milliseconds(500),
                diffThrottleInterval: .zero,
                silenceTailDurationMs: 0
            )
            coord.onStateChanged = { tracker.recordState($0) }

            coord.beginPushToTalk(customVocabulary: [], pasteboardFallback: pasteboardMode)
            let deadline = ContinuousClock.now + .seconds(2)
            while (!conn2.didReceiveSetupAndWait) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(tracker.connectionCount == 2)
            #expect(conn2.didSendSetup)
            await coord.endPushToTalkAndWait()

            #expect(coord.state == .idle)
            #expect(capture.startCount == 1)
            #expect(capture.stopCount == 1)
            #expect(!tracker.recordedStates.contains { if case .error = $0 { return true }; return false })
            if pasteboardMode {
                #expect(spy.operations == [.pasteText("ข้อความช่วงแรก ต่อช่วงสองได้เลย")])
            } else {
                #expect(spy.renderedText() == "ข้อความช่วงแรก ต่อช่วงสองได้เลย")
            }
        }

        // 4. Mid-hold abnormal drop (1006) with in-flight unfinalized interim preserves interim without backspacing.
        for pasteboardMode in [true, false] {
            let tracker = ConnectionTracker()
            let conn2 = PhasedReconnectTransport(
                payloads: [
                    .success(#"{"serverContent":{"inputTranscription":{"text":"แล้วต่อจนจบประโยค","languageCode":"th"}}}"#),
                    .success(#"{"serverContent":{"generationComplete":true}}"#),
                ],
                waitForStreamEndAfterSetup: true
            )
            let capture = MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)])
            let spy = SpyVoiceTextInjector()
            let coord = VoiceTypingCoordinator(
                keychainStore: MockKeychainStore(initial: "DUMMY_DROP_\(pasteboardMode)"),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: capture,
                textInjector: spy,
                transportFactory: { _, _ in
                    let idx = tracker.nextConnectionIndex()
                    if idx == 1 {
                        return PhasedReconnectTransport(
                            payloads: [
                                .success(#"{"serverContent":{"interimInputTranscription":{"text":"กำลังพูดอยู่กลางประโยค"}}}"#),
                                .failure(GeminiLiveError.transportClosed(closeCode: 1006, reason: "mid-hold timeout")),
                            ],
                            waitForStreamEndAfterSetup: false
                        )
                    }
                    return conn2
                },
                flushTimeout: .milliseconds(500),
                diffThrottleInterval: .zero,
                silenceTailDurationMs: 0
            )
            coord.onStateChanged = { tracker.recordState($0) }

            coord.beginPushToTalk(customVocabulary: [], pasteboardFallback: pasteboardMode)
            let deadline = ContinuousClock.now + .seconds(2)
            while (!conn2.didReceiveSetupAndWait) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(tracker.connectionCount == 2)
            await coord.endPushToTalkAndWait()

            #expect(coord.state == .idle)
            #expect(capture.startCount == 1)
            #expect(capture.stopCount == 1)
            if pasteboardMode {
                #expect(spy.operations == [.pasteText("กำลังพูดอยู่กลางประโยค แล้วต่อจนจบประโยค")])
            } else {
                #expect(spy.renderedText() == "กำลังพูดอยู่กลางประโยค แล้วต่อจนจบประโยค")
            }
        }

        // 5. Unrecoverable offline failure during mid-hold still flushes already-transcribed pasteboard text.
        let offlineTracker = ConnectionTracker()
        let offlineSpy = SpyVoiceTextInjector()
        let offlineCapture = MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)])
        let offlineCoord = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_OFFLINE_FLUSH"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: offlineCapture,
            textInjector: offlineSpy,
            transportFactory: { _, _ in
                let idx = offlineTracker.nextConnectionIndex()
                if idx == 1 {
                    return PhasedReconnectTransport(
                        payloads: [
                            .success(#"{"serverContent":{"inputTranscription":{"text":"ประโยคที่พูดไปแล้ว","languageCode":"th"}}}"#),
                            .success(#"{"serverContent":{"generationComplete":true}}"#),
                            .failure(GeminiLiveError.transportClosed(closeCode: 1006, reason: "network lost")),
                        ],
                        waitForStreamEndAfterSetup: false
                    )
                }
                return ScriptedTransport(
                    responses: [.failure(GeminiLiveError.connectionFailed("offline"))],
                    waitForStreamEnd: false
                )
            },
            setupTimeout: .milliseconds(150),
            flushTimeout: .milliseconds(300),
            silenceTailDurationMs: 0
        )

        offlineCoord.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)
        let offlineDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < offlineDeadline {
            if case .error = offlineCoord.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        if case .error = offlineCoord.state {
            // Expected after all reconnect attempts fail.
        } else {
            Issue.record("Expected .error when reconnect fails permanently, got \(offlineCoord.state)")
        }
        #expect(offlineCapture.stopCount == 1)
        #expect(offlineSpy.operations == [.pasteText("ประโยคที่พูดไปแล้ว")])

        // 6. Control signals (.goAway) are never evicted even when >200 audio frames flood while send stalls.
        final class FloodCaptureEngine: AudioCaptureProviding, @unchecked Sendable {
            private let lock = NSLock()
            private var handler: (@Sendable (Data) -> Void)?
            func startCapture(onFrame: @escaping @Sendable (Data) -> Void) throws {
                lock.withLock { handler = onFrame }
                onFrame(Data(repeating: 0x05, count: 3_200))
            }
            func flood(count: Int) {
                let h = lock.withLock { handler }
                for _ in 0..<count {
                    h?(Data(repeating: 0x06, count: 3_200))
                }
            }
            func stopCapture() -> Data? {
                lock.withLock { handler = nil }
                return nil
            }
        }

        final class SlowSendGoAwayTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var setupSent = false
            private var sawAudio = false
            private var sentGoAway = false
            private var closed = false
            private var sentAudioCount = 0

            func sendText(_ text: String) async throws {
                let isAudio = text.contains("audio") && text.contains("realtimeInput")
                if isAudio {
                    let count = lock.withLock { () -> Int in
                        sawAudio = true
                        sentAudioCount += 1
                        return sentAudioCount
                    }
                    // Slow down sends slightly so 200+ frames accumulate while goAway is queued.
                    if count >= 2 {
                        try await Task.sleep(for: .milliseconds(25))
                    }
                }
                if lock.withLock({ closed }) {
                    throw GeminiLiveError.connectionFailed("closed")
                }
            }

            func receiveText() async throws -> String {
                while true {
                    let payload: Result<String, Error>? = lock.withLock {
                        if closed { return .failure(CancellationError()) }
                        if !setupSent {
                            setupSent = true
                            return .success(#"{"setupComplete":{}}"#)
                        }
                        if sawAudio && !sentGoAway {
                            sentGoAway = true
                            return .success(#"{"goAway":{"timeLeft":"5s"}}"#)
                        }
                        return nil
                    }
                    if let payload {
                        return try payload.get()
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }

            func close() async {
                lock.withLock { closed = true }
            }
        }

        let floodTracker = ConnectionTracker()
        let floodConn2 = PhasedReconnectTransport(
            payloads: [
                .success(#"{"serverContent":{"inputTranscription":{"text":"รอดจากเฟรมล้น","languageCode":"th"}}}"#),
                .success(#"{"serverContent":{"generationComplete":true}}"#),
            ],
            waitForStreamEndAfterSetup: true
        )
        let floodCapture = FloodCaptureEngine()
        let floodSpy = SpyVoiceTextInjector()
        let floodCoord = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_FLOOD_CONTROL"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: floodCapture,
            textInjector: floodSpy,
            transportFactory: { _, _ in
                if floodTracker.nextConnectionIndex() == 1 {
                    return SlowSendGoAwayTransport()
                }
                return floodConn2
            },
            flushTimeout: .milliseconds(500),
            silenceTailDurationMs: 0
        )
        floodCoord.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)
        let floodStartDeadline = ContinuousClock.now + .seconds(2)
        while floodCoord.state != .listening && ContinuousClock.now < floodStartDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Flood >200 audio frames (> maxBufferedFrames=120) so a shared evictable queue would drop goAway.
        floodCapture.flood(count: 220)
        let floodReconnectDeadline = ContinuousClock.now + .seconds(2)
        while !floodConn2.didReceiveSetupAndWait && ContinuousClock.now < floodReconnectDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(floodTracker.connectionCount == 2)
        await floodCoord.endPushToTalkAndWait()
        #expect(floodCoord.state == .idle)
        #expect(floodSpy.operations == [.pasteText("รอดจากเฟรมล้น")])

        // 7. Trailing whitespace on already-injected live interim before mid-hold reconnect avoids double spaces.
        let trailingSpaceTracker = ConnectionTracker()
        let trailingSpaceConn2 = PhasedReconnectTransport(
            payloads: [
                .success(#"{"serverContent":{"inputTranscription":{"text":"next part","languageCode":"en"}}}"#),
                .success(#"{"serverContent":{"generationComplete":true}}"#),
            ],
            waitForStreamEndAfterSetup: true
        )
        let trailingSpaceSpy = SpyVoiceTextInjector()
        let trailingSpaceCoord = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_RECONNECT_TRAILING_WS"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
            textInjector: trailingSpaceSpy,
            transportFactory: { _, _ in
                if trailingSpaceTracker.nextConnectionIndex() == 1 {
                    return PhasedReconnectTransport(
                        payloads: [
                            .success(#"{"serverContent":{"interimInputTranscription":{"text":"Hello world "}}}"#),
                            .failure(GeminiLiveError.transportClosed(closeCode: 1006, reason: "mid-hold drop")),
                        ],
                        waitForStreamEndAfterSetup: false
                    )
                }
                return trailingSpaceConn2
            },
            flushTimeout: .milliseconds(500),
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )
        trailingSpaceCoord.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let tsDeadline = ContinuousClock.now + .seconds(2)
        while !trailingSpaceConn2.didReceiveSetupAndWait && ContinuousClock.now < tsDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await trailingSpaceCoord.endPushToTalkAndWait()
        #expect(trailingSpaceCoord.state == .idle)
        #expect(trailingSpaceSpy.renderedText() == "Hello world next part")

        // 8. Interim-only Connection 1 -> reconnect -> silent release on Connection 2 completes immediately without flushTimeout stall.
        for pasteboardMode in [true, false] {
            let silentTracker = ConnectionTracker()
            let silentConn2 = PhasedReconnectTransport(
                payloads: [
                    .success(#"{"serverContent":{"generationComplete":true}}"#),
                ],
                waitForStreamEndAfterSetup: true
            )
            let silentSpy = SpyVoiceTextInjector()
            let silentCoord = VoiceTypingCoordinator(
                keychainStore: MockKeychainStore(initial: "DUMMY_SILENT_RELEASE_\(pasteboardMode)"),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
                textInjector: silentSpy,
                transportFactory: { _, _ in
                    if silentTracker.nextConnectionIndex() == 1 {
                        return PhasedReconnectTransport(
                            payloads: [
                                .success(#"{"serverContent":{"interimInputTranscription":{"text":"กำลังพูดค้างไว้"}}}"#),
                                .failure(GeminiLiveError.transportClosed(closeCode: 1006, reason: "mid-hold drop")),
                            ],
                            waitForStreamEndAfterSetup: false
                        )
                    }
                    return silentConn2
                },
                flushTimeout: .seconds(3),
                diffThrottleInterval: .zero,
                silenceTailDurationMs: 0
            )
            silentCoord.beginPushToTalk(customVocabulary: [], pasteboardFallback: pasteboardMode)
            let waitReconnect = ContinuousClock.now + .seconds(2)
            while !silentConn2.didReceiveSetupAndWait && ContinuousClock.now < waitReconnect {
                try await Task.sleep(for: .milliseconds(5))
            }
            let releaseStart = ContinuousClock.now
            await silentCoord.endPushToTalkAndWait()
            let releaseElapsed = ContinuousClock.now - releaseStart
            #expect(silentCoord.state == .idle)
            #expect(releaseElapsed < .seconds(1), "Expected prompt drain without 3s flushTimeout stall, took \(releaseElapsed)")
            if pasteboardMode {
                #expect(silentSpy.operations == [.pasteText("กำลังพูดค้างไว้")])
            } else {
                #expect(silentSpy.renderedText() == "กำลังพูดค้างไว้")
            }
        }

        // 9. Bounded pingTimeout detects silently blackholed WebSocket promptly instead of waiting 300s.
        final class BlackholePingWebSocketServer: @unchecked Sendable {
            private let lock = NSLock()
            private let queue = DispatchQueue(label: "com.tidaltype.voicekit.tests.blackhole")
            private var listener: NWListener?
            private var connections: [NWConnection] = []
            private var port: UInt16 = 0
            private var stopped = false

            var webSocketURL: URL {
                let currentPort = lock.withLock { port }
                return URL(string: "ws://127.0.0.1:\(currentPort)/ws")!
            }

            func start() async throws {
                let listener = try NWListener(using: .tcp, on: .any)
                lock.withLock {
                    self.stopped = false
                    self.listener = listener
                }
                listener.newConnectionHandler = { [weak self] conn in
                    guard let self else {
                        conn.cancel()
                        return
                    }
                    let shouldAccept = self.lock.withLock { () -> Bool in
                        guard !self.stopped else { return false }
                        self.connections.append(conn)
                        return true
                    }
                    guard shouldAccept else {
                        conn.cancel()
                        return
                    }
                    conn.start(queue: self.queue)
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                        guard let data, let req = String(data: data, encoding: .utf8) else { return }
                        var secKey = ""
                        for line in req.components(separatedBy: "\r\n") {
                            if line.lowercased().hasPrefix("sec-websocket-key:") {
                                secKey = line.dropFirst("sec-websocket-key:".count).trimmingCharacters(in: .whitespaces)
                            }
                        }
                        let acceptInput = secKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
                        let digest = Insecure.SHA1.hash(data: Data(acceptInput.utf8))
                        let acceptValue = Data(digest).base64EncodedString()
                        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptValue)\r\n\r\n"
                        // Complete HTTP upgrade, then intentionally ignore all subsequent Ping/data frames (blackhole).
                        conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
                    }
                }
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    final class ReadyOnceBox: @unchecked Sendable {
                        private let lock = NSLock()
                        private var done = false
                        func claim() -> Bool {
                            lock.withLock {
                                guard !done else { return false }
                                done = true
                                return true
                            }
                        }
                    }
                    let once = ReadyOnceBox()
                    listener.stateUpdateHandler = { [weak self] state in
                        switch state {
                        case .ready:
                            if once.claim() {
                                self?.lock.withLock {
                                    self?.port = listener.port?.rawValue ?? 0
                                }
                                cont.resume()
                            }
                        case .failed(let err):
                            if once.claim() {
                                cont.resume(throwing: err)
                            }
                        default:
                            break
                        }
                    }
                    listener.start(queue: self.queue)
                }
            }

            func stop() {
                let (activeConnections, activeListener) = lock.withLock { () -> ([NWConnection], NWListener?) in
                    stopped = true
                    let conns = connections
                    connections.removeAll()
                    let l = listener
                    listener = nil
                    return (conns, l)
                }
                for c in activeConnections { c.cancel() }
                activeListener?.cancel()
            }
        }

        let blackhole = BlackholePingWebSocketServer()
        try await blackhole.start()
        defer { blackhole.stop() }

        let pingTransport = URLSessionGeminiLiveTransport(
            endpointURL: blackhole.webSocketURL,
            apiKey: "DUMMY_PING_BLACKHOLE",
            requestTimeout: 300,
            resourceTimeout: 3_600,
            pingInterval: 0.1,
            pingTimeout: 0.15
        )
        let pingStart = ContinuousClock.now
        do {
            _ = try await pingTransport.receiveText()
            Issue.record("Expected transportClosed on blackholed ping timeout")
        } catch let liveError as GeminiLiveError {
            if case .transportClosed = liveError {
                // Expected prompt close via ping timeout.
            } else {
                Issue.record("Expected transportClosed, got \(liveError)")
            }
        }
        let pingElapsed = ContinuousClock.now - pingStart
        await pingTransport.close()
        #expect(pingElapsed < .seconds(2), "Expected bounded ping timeout (<2s), took \(pingElapsed)")
    }

    @Test("Audit #1: setupTimeout bounds stalled TCP/HTTP-101 handshake and cancelled sendText/connect throw CancellationError")
    func setupTimeoutBoundsStalledHandshakeAndCancellation() async throws {
        final class StalledTCPHandshakeServer: @unchecked Sendable {
            private let lock = NSLock()
            private let queue = DispatchQueue(label: "com.tidaltype.voicekit.tests.stalled-handshake")
            private var listener: NWListener?
            private var connections: [NWConnection] = []
            private var port: UInt16 = 0
            private var stopped = false

            var webSocketURL: URL {
                let p = lock.withLock { port }
                return URL(string: "ws://127.0.0.1:\(p)/ws")!
            }

            func start() async throws {
                let listener = try NWListener(using: .tcp, on: .any)
                lock.withLock {
                    stopped = false
                    self.listener = listener
                }
                listener.newConnectionHandler = { [weak self] conn in
                    guard let self else {
                        conn.cancel()
                        return
                    }
                    let accepted = self.lock.withLock { () -> Bool in
                        guard !self.stopped else { return false }
                        self.connections.append(conn)
                        return true
                    }
                    guard accepted else {
                        conn.cancel()
                        return
                    }
                    // Accept TCP socket and intentionally never answer the HTTP 101 upgrade request.
                    conn.start(queue: self.queue)
                }
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    final class Once: @unchecked Sendable {
                        private let lock = NSLock()
                        private var claimed = false
                        func claim() -> Bool {
                            lock.withLock {
                                guard !claimed else { return false }
                                claimed = true
                                return true
                            }
                        }
                    }
                    let once = Once()
                    listener.stateUpdateHandler = { [weak self] state in
                        switch state {
                        case .ready:
                            if once.claim() {
                                self?.lock.withLock {
                                    self?.port = listener.port?.rawValue ?? 0
                                }
                                cont.resume()
                            }
                        case .failed(let err):
                            if once.claim() {
                                cont.resume(throwing: err)
                            }
                        default:
                            break
                        }
                    }
                    listener.start(queue: self.queue)
                }
            }

            func stop() {
                let (conns, activeListener) = lock.withLock { () -> ([NWConnection], NWListener?) in
                    stopped = true
                    let c = connections
                    connections.removeAll()
                    let l = listener
                    listener = nil
                    return (c, l)
                }
                for conn in conns { conn.cancel() }
                activeListener?.cancel()
            }
        }

        let stalled = StalledTCPHandshakeServer()
        try await stalled.start()
        defer { stalled.stop() }

        // 1. setupTimeout must abort a stalled TCP/HTTP-101 handshake even with 300s requestTimeout and pingInterval=0.
        let client = GeminiLiveClient(
            endpointURL: stalled.webSocketURL,
            transportFactory: { url, apiKey in
                URLSessionGeminiLiveTransport(
                    endpointURL: url,
                    apiKey: apiKey,
                    requestTimeout: 300,
                    resourceTimeout: 3_600,
                    pingInterval: 0
                )
            }
        )
        let start = ContinuousClock.now
        do {
            try await client.connect(apiKey: "DUMMY_STALLED_HANDSHAKE", setupTimeout: .milliseconds(150))
            Issue.record("Expected GeminiLiveError.setupTimeout on stalled handshake")
        } catch let liveError as GeminiLiveError {
            #expect(liveError == .setupTimeout)
        }
        let elapsed = ContinuousClock.now - start
        #expect(elapsed < .seconds(2), "Expected setupTimeout to bound stalled handshake promptly, took \(elapsed)")

        // 2. Cancelling URLSessionGeminiLiveTransport.sendText during a stalled handshake throws CancellationError.
        let cancelTransport = URLSessionGeminiLiveTransport(
            endpointURL: stalled.webSocketURL,
            apiKey: "DUMMY_CANCEL_SEND",
            requestTimeout: 300,
            resourceTimeout: 3_600,
            pingInterval: 0
        )
        let sendTask = Task {
            try await cancelTransport.sendText(#"{"setup":{}}"#)
        }
        try await Task.sleep(for: .milliseconds(40))
        sendTask.cancel()
        do {
            try await sendTask.value
            Issue.record("Expected CancellationError when sendText is cancelled")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        await cancelTransport.close()

        // 3. Pre-cancelled connect() checks cancellation before creating a transport.
        final class FactoryCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            var count: Int { lock.withLock { _count } }
            func increment() { lock.withLock { _count += 1 } }
        }
        let factoryCounter = FactoryCounter()
        let preCancelledClient = GeminiLiveClient(transportFactory: { _, _ in
            factoryCounter.increment()
            return ScriptedTransport(responses: [], waitForStreamEnd: false)
        })
        let preCancelTask = Task {
            try await Task.sleep(for: .milliseconds(30))
            try await preCancelledClient.connect(apiKey: "DUMMY_PRECANCEL", setupTimeout: .seconds(5))
        }
        preCancelTask.cancel()
        do {
            try await preCancelTask.value
            Issue.record("Expected CancellationError on pre-cancelled connect")
        } catch is CancellationError {
            // Expected
        }
        #expect(factoryCounter.count == 0)

        // 4. Cancelling connect() while awaiting setupComplete throws CancellationError (not .setupRejected).
        let hangingServer = LoopbackGeminiServer(hangOnSetup: true)
        try await hangingServer.start()
        defer { hangingServer.stop() }
        let cancelConnectClient = GeminiLiveClient(endpointURL: hangingServer.webSocketURL)
        let connectTask = Task {
            try await cancelConnectClient.connect(apiKey: "DUMMY_CANCEL_CONNECT", setupTimeout: .seconds(5))
        }
        try await Task.sleep(for: .milliseconds(50))
        connectTask.cancel()
        do {
            try await connectTask.value
            Issue.record("Expected CancellationError when connect() is cancelled")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("Expected CancellationError (not setupRejected), got \(error)")
        }
        await cancelConnectClient.close()
    }

    @Test("Audit #2: Cancelled URLSessionGeminiLiveTransport.receiveText throws CancellationError and silent PTT returns .idle")
    func cancelledReceiveTextThrowsCancellationErrorAndSilentPTTReturnsIdle() async throws {
        // 1. Direct URLSessionGeminiLiveTransport.receiveText() cancellation throws CancellationError (not .transportClosed).
        let server = LoopbackGeminiServer(silentAfterSetup: true)
        try await server.start()
        defer { server.stop() }

        let transport = URLSessionGeminiLiveTransport(
            endpointURL: server.webSocketURL,
            apiKey: "DUMMY_CANCEL_RECV",
            requestTimeout: 300,
            resourceTimeout: 3_600,
            pingInterval: 0
        )
        let setupJSON = try GeminiLiveClient.buildSetupPayload()
        try await transport.sendText(setupJSON)
        let setupReply = try await transport.receiveText()
        #expect(GeminiLiveClient.parseServerEvents(from: setupReply).contains(.setupComplete))

        let recvTask = Task {
            try await transport.receiveText()
        }
        try await Task.sleep(for: .milliseconds(40))
        recvTask.cancel()
        do {
            _ = try await recvTask.value
            Issue.record("Expected CancellationError from cancelled receiveText()")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        await transport.close()

        // 2. Real URLSessionGeminiLiveTransport silent PTT hold hitting flushTimeout transitions cleanly to .idle.
        let silentSpy = SpyVoiceTextInjector()
        let realCoordinator = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_SILENT_REAL_KEY"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x01, count: 3_200)]),
            textInjector: silentSpy,
            endpointURL: server.webSocketURL,
            flushTimeout: .milliseconds(120),
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )
        realCoordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let listenDeadline = ContinuousClock.now + .seconds(2)
        while realCoordinator.state != .listening && ContinuousClock.now < listenDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(realCoordinator.state == .listening)
        await realCoordinator.endPushToTalkAndWait()
        #expect(realCoordinator.state == .idle)
        #expect(silentSpy.operations.isEmpty)

        // 3. Even if a transport ignores Task.isCancelled and throws .transportClosed on close(),
        //    the explicit flushTimeout flag keeps silent PTT holds transitioning to .idle.
        final class CloseThrowsTransportClosedTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var sentSetup = false
            private var closed = false
            private var receiveCont: CheckedContinuation<String, Error>?

            func sendText(_ text: String) async throws {}

            func receiveText() async throws -> String {
                let first = lock.withLock { () -> Bool in
                    if !sentSetup {
                        sentSetup = true
                        return true
                    }
                    return false
                }
                if first {
                    return #"{"setupComplete":{}}"#
                }
                return try await withCheckedThrowingContinuation { cont in
                    let alreadyClosed = lock.withLock { () -> Bool in
                        if closed { return true }
                        receiveCont = cont
                        return false
                    }
                    if alreadyClosed {
                        cont.resume(throwing: GeminiLiveError.transportClosed(closeCode: 1000, reason: "normal closure"))
                    }
                }
            }

            func close() async {
                let cont = lock.withLock { () -> CheckedContinuation<String, Error>? in
                    closed = true
                    let pending = receiveCont
                    receiveCont = nil
                    return pending
                }
                cont?.resume(throwing: GeminiLiveError.transportClosed(closeCode: 1000, reason: "normal closure"))
            }
        }

        let mockSilentSpy = SpyVoiceTextInjector()
        let mockCoordinator = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_SILENT_MOCK_KEY"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x02, count: 3_200)]),
            textInjector: mockSilentSpy,
            transportFactory: { _, _ in CloseThrowsTransportClosedTransport() },
            flushTimeout: .milliseconds(80),
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )
        mockCoordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)
        let mockDeadline = ContinuousClock.now + .seconds(2)
        while mockCoordinator.state != .listening && ContinuousClock.now < mockDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await mockCoordinator.endPushToTalkAndWait()
        #expect(mockCoordinator.state == .idle)
        #expect(mockSilentSpy.operations.isEmpty)
    }

    @Test("Audit #3: VAD ACTIVITY_END before inputTranscription does not drop final utterance after prior utterance or reconnect")
    func activityEndBeforeInputTranscriptionDoesNotDropFinalUtterance() async throws {
        final class PostStreamEndQueueTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var preEnd: [Result<String, Error>]
            private var postEnd: [Result<String, Error>]
            private var streamEndSeen = false
            private var waitCont: CheckedContinuation<Void, Error>?
            private var closed = false
            private(set) var preEndDrained = false

            init(preEnd: [Result<String, Error>], postEnd: [Result<String, Error>]) {
                self.preEnd = preEnd
                self.postEnd = postEnd
            }

            var isPreEndDrained: Bool { lock.withLock { preEndDrained } }

            func sendText(_ text: String) async throws {
                if text.contains("audioStreamEnd") {
                    let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                        streamEndSeen = true
                        let c = waitCont
                        waitCont = nil
                        return c
                    }
                    cont?.resume()
                }
            }

            func receiveText() async throws -> String {
                if let next = lock.withLock({ () -> Result<String, Error>? in
                    if !preEnd.isEmpty {
                        return preEnd.removeFirst()
                    }
                    preEndDrained = true
                    return nil
                }) {
                    return try next.get()
                }

                let needWait = lock.withLock { !streamEndSeen && !closed }
                if needWait {
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                            let immediate: Error? = lock.withLock {
                                if closed { return CancellationError() }
                                if streamEndSeen { return nil }
                                waitCont = cont
                                return nil
                            }
                            if let immediate {
                                cont.resume(throwing: immediate)
                            } else if lock.withLock({ streamEndSeen && waitCont == nil }) {
                                cont.resume()
                            }
                        }
                    } onCancel: {
                        let c = self.lock.withLock { () -> CheckedContinuation<Void, Error>? in
                            let pending = self.waitCont
                            self.waitCont = nil
                            return pending
                        }
                        c?.resume(throwing: CancellationError())
                    }
                }

                if let next = lock.withLock({ () -> Result<String, Error>? in
                    guard !postEnd.isEmpty else { return nil }
                    return postEnd.removeFirst()
                }) {
                    return try next.get()
                }
                throw CancellationError()
            }

            func close() async {
                let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    closed = true
                    let pending = waitCont
                    waitCont = nil
                    return pending
                }
                c?.resume(throwing: CancellationError())
            }
        }

        // Case A: Utterance 1 completes (including trailing generationComplete), then Utterance 2 receives
        // ACTIVITY_START -> ACTIVITY_END BEFORE inputTranscription after audioStreamEnd.
        for pasteboardMode in [true, false] {
            let transport = PostStreamEndQueueTransport(
                preEnd: [
                    .success(#"{"setupComplete":{}}"#),
                    .success(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_START","audioOffset":"0.1s"}}"#),
                    .success(#"{"serverContent":{"inputTranscription":{"text":"First sentence.","languageCode":"en"}}}"#),
                    .success(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_END","audioOffset":"0.9s"}}"#),
                    .success(#"{"serverContent":{"generationComplete":true}}"#),
                ],
                postEnd: [
                    .success(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_START","audioOffset":"1.2s"}}"#),
                    .success(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_END","audioOffset":"1.8s"}}"#),
                    .success(#"{"serverContent":{"inputTranscription":{"text":"Second sentence.","languageCode":"en"}}}"#),
                    .success(#"{"serverContent":{"generationComplete":true}}"#),
                ]
            )
            let spy = SpyVoiceTextInjector()
            let coord = VoiceTypingCoordinator(
                keychainStore: MockKeychainStore(initial: "DUMMY_VAD_A_\(pasteboardMode)"),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x03, count: 3_200)]),
                textInjector: spy,
                transportFactory: { _, _ in transport },
                flushTimeout: .milliseconds(500),
                diffThrottleInterval: .zero,
                silenceTailDurationMs: 0
            )
            coord.beginPushToTalk(customVocabulary: [], pasteboardFallback: pasteboardMode)
            let deadline = ContinuousClock.now + .seconds(2)
            while !transport.isPreEndDrained && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            await coord.endPushToTalkAndWait()
            #expect(coord.state == .idle)
            if pasteboardMode {
                #expect(spy.operations == [.pasteText("First sentence. Second sentence.")])
            } else {
                #expect(spy.renderedText() == "First sentence. Second sentence.")
            }
        }

        // Case B: Mid-hold reconnect commits Utterance 1; on Connection 2, ACTIVITY_END arrives WITHOUT ACTIVITY_START
        // and BEFORE inputTranscription("Part two.") -> must NOT drop "Part two.".
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func next() -> Int { lock.withLock { n += 1; return n } }
        }
        for pasteboardMode in [true, false] {
            let connCounter = Counter()
            let conn2 = PostStreamEndQueueTransport(
                preEnd: [
                    .success(#"{"setupComplete":{}}"#),
                ],
                postEnd: [
                    .success(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_END","audioOffset":"0.5s"}}"#),
                    .success(#"{"serverContent":{"inputTranscription":{"text":"Part two.","languageCode":"en"}}}"#),
                    .success(#"{"serverContent":{"generationComplete":true}}"#),
                ]
            )
            let spy = SpyVoiceTextInjector()
            let coord = VoiceTypingCoordinator(
                keychainStore: MockKeychainStore(initial: "DUMMY_VAD_B_\(pasteboardMode)"),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x04, count: 3_200)]),
                textInjector: spy,
                transportFactory: { _, _ in
                    if connCounter.next() == 1 {
                        return PostStreamEndQueueTransport(
                            preEnd: [
                                .success(#"{"setupComplete":{}}"#),
                                .success(#"{"serverContent":{"interimInputTranscription":{"text":"Part one."}}}"#),
                                .failure(GeminiLiveError.transportClosed(closeCode: 1006, reason: "mid-hold drop")),
                            ],
                            postEnd: []
                        )
                    }
                    return conn2
                },
                flushTimeout: .milliseconds(500),
                diffThrottleInterval: .zero,
                silenceTailDurationMs: 0
            )
            coord.beginPushToTalk(customVocabulary: [], pasteboardFallback: pasteboardMode)
            let deadline = ContinuousClock.now + .seconds(2)
            while !conn2.isPreEndDrained && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            await coord.endPushToTalkAndWait()
            #expect(coord.state == .idle)
            if pasteboardMode {
                #expect(spy.operations == [.pasteText("Part one. Part two.")])
            } else {
                #expect(spy.renderedText() == "Part one. Part two.")
            }
        }
    }

    @Test("Audit #4: AVAudioCaptureEngine recovers from AVAudioEngineConfigurationChange and surfaces unrecoverable errors")
    func audioCaptureEngineConfigurationChangeRecoveryAndErrorSurfacing() async throws {
        final class MockAudioEngineDriver: AudioEngineDriver, @unchecked Sendable {
            private let lock = NSLock()
            private let token = NSObject()
            private var currentFormat: AVAudioFormat
            private var startError: Error?
            private var tapBlock: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?
            private var _installTapCount = 0
            private var _removeTapCount = 0
            private var _startCount = 0
            private var _stopCount = 0
            private var _lastInstalledSampleRate: Double = 0

            init(format: AVAudioFormat) {
                self.currentFormat = format
            }

            var notificationObject: AnyObject { token }
            var installTapCount: Int { lock.withLock { _installTapCount } }
            var removeTapCount: Int { lock.withLock { _removeTapCount } }
            var startCount: Int { lock.withLock { _startCount } }
            var stopCount: Int { lock.withLock { _stopCount } }
            var lastInstalledSampleRate: Double { lock.withLock { _lastInstalledSampleRate } }

            func setFormat(_ format: AVAudioFormat) {
                lock.withLock { currentFormat = format }
            }

            func setStartError(_ error: Error?) {
                lock.withLock { startError = error }
            }

            func inputOutputFormat() -> AVAudioFormat {
                lock.withLock { currentFormat }
            }

            func installInputTap(
                bufferSize: AVAudioFrameCount,
                format: AVAudioFormat,
                block: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
            ) {
                lock.withLock {
                    _installTapCount += 1
                    _lastInstalledSampleRate = format.sampleRate
                    tapBlock = block
                }
            }

            func removeInputTap() {
                lock.withLock {
                    _removeTapCount += 1
                    tapBlock = nil
                }
            }

            func prepare() {}

            func start() throws {
                let err = lock.withLock { () -> Error? in
                    _startCount += 1
                    return startError
                }
                if let err {
                    throw err
                }
            }

            func stop() {
                lock.withLock { _stopCount += 1 }
            }

            func emitSineBuffer(durationSeconds: Double = 0.25) throws {
                let (format, cb) = lock.withLock { (currentFormat, tapBlock) }
                guard let cb else { return }
                let frameCount = AVAudioFrameCount(format.sampleRate * durationSeconds)
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
                buffer.frameLength = frameCount
                if let channel = buffer.floatChannelData?[0] {
                    for i in 0..<Int(frameCount) {
                        channel[i] = sinf(2.0 * Float.pi * 440.0 * Float(i) / Float(format.sampleRate)) * 0.25
                    }
                }
                cb(buffer, AVAudioTime(sampleTime: 0, atRate: format.sampleRate))
            }
        }

        final class FrameCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var _frames: [Data] = []
            private var _errors: [AudioCaptureError] = []
            var frames: [Data] { lock.withLock { _frames } }
            var errors: [AudioCaptureError] { lock.withLock { _errors } }
            func append(_ d: Data) { lock.withLock { _frames.append(d) } }
            func appendError(_ e: AudioCaptureError) { lock.withLock { _errors.append(e) } }
        }

        // 1. Seamless route change (48 kHz -> 44.1 kHz): removes old tap, rebuilds converter, restarts, keeps emitting frames.
        let center = NotificationCenter()
        let format48k = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let format44k = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false))
        let driver = MockAudioEngineDriver(format: format48k)
        let engine = AVAudioCaptureEngine(notificationCenter: center, driverFactory: { driver })
        let collector = FrameCollector()

        try engine.startCapture(
            onFrame: { collector.append($0) },
            onError: { collector.appendError($0) }
        )
        #expect(driver.startCount == 1)
        #expect(driver.installTapCount == 1)
        #expect(driver.lastInstalledSampleRate == 48_000)

        try driver.emitSineBuffer()
        try driver.emitSineBuffer()
        let framesBeforeChange = collector.frames.count
        #expect(framesBeforeChange >= 1)

        // Simulate macOS route change to 44.1 kHz device.
        driver.setFormat(format44k)
        center.post(name: .AVAudioEngineConfigurationChange, object: driver.notificationObject)

        let restartDeadline = ContinuousClock.now + .seconds(2)
        while driver.startCount < 2 && ContinuousClock.now < restartDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(driver.startCount == 2)
        #expect(driver.removeTapCount >= 1)
        #expect(driver.installTapCount == 2)
        #expect(driver.lastInstalledSampleRate == 44_100)
        #expect(collector.errors.isEmpty)

        try driver.emitSineBuffer()
        try driver.emitSineBuffer()
        #expect(collector.frames.count > framesBeforeChange)

        // After stopCapture(), observer must be removed so further configuration changes do not restart engine.
        _ = engine.stopCapture()
        let startsAfterStop = driver.startCount
        center.post(name: .AVAudioEngineConfigurationChange, object: driver.notificationObject)
        try await Task.sleep(for: .milliseconds(40))
        #expect(driver.startCount == startsAfterStop)

        // 1b. Configuration change to invalid 0 Hz / 0 channel format surfaces .invalidInputFormat and removes observer.
        let invalidCenter = NotificationCenter()
        let invalidDriver = MockAudioEngineDriver(format: format48k)
        let invalidEngine = AVAudioCaptureEngine(notificationCenter: invalidCenter, driverFactory: { invalidDriver })
        let invalidCollector = FrameCollector()
        try invalidEngine.startCapture(
            onFrame: { invalidCollector.append($0) },
            onError: { invalidCollector.appendError($0) }
        )
        let zeroFormat = AVAudioFormat(standardFormatWithSampleRate: 0, channels: 0) ?? AVAudioFormat()
        invalidDriver.setFormat(zeroFormat)
        invalidCenter.post(name: .AVAudioEngineConfigurationChange, object: invalidDriver.notificationObject)
        let invalidDeadline = ContinuousClock.now + .seconds(2)
        while invalidCollector.errors.isEmpty && ContinuousClock.now < invalidDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(invalidCollector.errors == [.invalidInputFormat])
        _ = invalidEngine.stopCapture()

        // 2. Unrecoverable configuration change during active PTT transitions VoiceTypingCoordinator to .error
        //    and flushes already-received transcript instead of silently staying in .listening.
        let failCenter = NotificationCenter()
        let failDriver = MockAudioEngineDriver(format: format48k)
        let failEngine = AVAudioCaptureEngine(notificationCenter: failCenter, driverFactory: { failDriver })

        final class HoldOpenInterimTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var queue: [String] = [
                #"{"setupComplete":{}}"#,
                #"{"serverContent":{"interimInputTranscription":{"text":"Before device unplug"}}}"#,
            ]
            private var closed = false
            private var waitCont: CheckedContinuation<String, Error>?
            private var _interimDelivered = false

            var interimDelivered: Bool { lock.withLock { _interimDelivered } }

            func sendText(_ text: String) async throws {}

            func receiveText() async throws -> String {
                if let next = lock.withLock({ () -> String? in
                    guard !queue.isEmpty else { return nil }
                    let item = queue.removeFirst()
                    if queue.isEmpty { _interimDelivered = true }
                    return item
                }) {
                    return next
                }
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        let alreadyClosed = lock.withLock { () -> Bool in
                            if closed { return true }
                            waitCont = cont
                            return false
                        }
                        if alreadyClosed {
                            cont.resume(throwing: CancellationError())
                        }
                    }
                } onCancel: {
                    let c = self.lock.withLock { () -> CheckedContinuation<String, Error>? in
                        let p = self.waitCont
                        self.waitCont = nil
                        return p
                    }
                    c?.resume(throwing: CancellationError())
                }
            }

            func close() async {
                let c = lock.withLock { () -> CheckedContinuation<String, Error>? in
                    closed = true
                    let p = waitCont
                    waitCont = nil
                    return p
                }
                c?.resume(throwing: CancellationError())
            }
        }

        let failTransport = HoldOpenInterimTransport()
        let failSpy = SpyVoiceTextInjector()
        let failCoordinator = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_AUDIO_RECONFIG_FAIL"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: failEngine,
            textInjector: failSpy,
            transportFactory: { _, _ in failTransport },
            flushTimeout: .milliseconds(300),
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )

        failCoordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: true)
        let readyDeadline = ContinuousClock.now + .seconds(2)
        while (!failTransport.interimDelivered || failCoordinator.state != .listening) && ContinuousClock.now < readyDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(failCoordinator.state == .listening)

        failDriver.setStartError(NSError(domain: "com.tidaltype.test", code: -10875, userInfo: [NSLocalizedDescriptionKey: "No audio input device"]))
        failCenter.post(name: .AVAudioEngineConfigurationChange, object: failDriver.notificationObject)

        let errorDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < errorDeadline {
            if case .error = failCoordinator.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        if case .error(let msg) = failCoordinator.state {
            #expect(msg.contains("engineStartFailed"))
        } else {
            Issue.record("Expected .error after unrecoverable AVAudioEngineConfigurationChange, got \(failCoordinator.state)")
        }
        #expect(failSpy.operations == [.pasteText("Before device unplug")])
    }

    @Test("Audit #5: Throttled empty/retracted live interim before mid-hold reconnect backspaces stale text cleanly")
    func throttledRetractedLiveInterimBeforeReconnectErasesStaleText() async throws {
        final class ConnIndex: @unchecked Sendable {
            private let lock = NSLock()
            private var idx = 0
            func next() -> Int { lock.withLock { idx += 1; return idx } }
        }

        final class ReconnectPhaseTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var payloads: [Result<String, Error>]
            private let waitForStreamEnd: Bool
            private var setupSent = false
            private var streamEndSeen = false
            private var waitCont: CheckedContinuation<Void, Error>?
            private var closed = false
            private var _setupCompleteAndWaiting = false

            init(payloads: [Result<String, Error>], waitForStreamEnd: Bool) {
                self.payloads = payloads
                self.waitForStreamEnd = waitForStreamEnd
            }

            var isWaitingAfterSetup: Bool { lock.withLock { _setupCompleteAndWaiting } }

            func sendText(_ text: String) async throws {
                if text.contains("audioStreamEnd") {
                    let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                        streamEndSeen = true
                        let pending = waitCont
                        waitCont = nil
                        return pending
                    }
                    c?.resume()
                }
            }

            func receiveText() async throws -> String {
                let shouldSendSetup = lock.withLock { () -> Bool in
                    if !setupSent {
                        setupSent = true
                        return true
                    }
                    return false
                }
                if shouldSendSetup {
                    return #"{"setupComplete":{}}"#
                }
                if waitForStreamEnd {
                    let needWait = lock.withLock { () -> Bool in
                        _setupCompleteAndWaiting = true
                        return !streamEndSeen && !closed
                    }
                    if needWait {
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                            let done = lock.withLock { () -> Bool in
                                if closed || streamEndSeen { return true }
                                waitCont = cont
                                return false
                            }
                            if done {
                                if lock.withLock({ closed }) {
                                    cont.resume(throwing: CancellationError())
                                } else {
                                    cont.resume()
                                }
                            }
                        }
                    }
                }
                let next = lock.withLock { () -> Result<String, Error>? in
                    guard !payloads.isEmpty else { return nil }
                    return payloads.removeFirst()
                }
                guard let next else { throw CancellationError() }
                return try next.get()
            }

            func close() async {
                let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    closed = true
                    let p = waitCont
                    waitCont = nil
                    return p
                }
                c?.resume(throwing: CancellationError())
            }
        }

        // Test both whitespace-only retraction ("   ") and cumulative-echo retraction ("First.") within the throttle window.
        for retractionPayload in [
            #"{"serverContent":{"interimInputTranscription":{"text":"   "}}}"#,
            #"{"serverContent":{"interimInputTranscription":{"text":"First."}}}"#,
        ] {
            let connIndex = ConnIndex()
            let conn2 = ReconnectPhaseTransport(
                payloads: [
                    .success(#"{"serverContent":{"inputTranscription":{"text":"Third.","languageCode":"en"}}}"#),
                    .success(#"{"serverContent":{"generationComplete":true}}"#),
                ],
                waitForStreamEnd: true
            )
            let spy = SpyVoiceTextInjector()
            let coord = VoiceTypingCoordinator(
                keychainStore: MockKeychainStore(initial: "DUMMY_RETRACT_RECONNECT"),
                permissionChecker: MockMicPermissionChecker(),
                audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x05, count: 3_200)]),
                textInjector: spy,
                transportFactory: { _, _ in
                    if connIndex.next() == 1 {
                        return ReconnectPhaseTransport(
                            payloads: [
                                .success(#"{"serverContent":{"inputTranscription":{"text":"First.","languageCode":"en"}}}"#),
                                .success(#"{"serverContent":{"generationComplete":true}}"#),
                                // First interim after throttle window is injected live (" Second"),
                                // then immediately retracted within the 5s throttle window -> pendingUninjectedInterim == "".
                                .success(#"{"serverContent":{"interimInputTranscription":{"text":"Second"}}}"#),
                                .success(retractionPayload),
                                .failure(GeminiLiveError.transportClosed(closeCode: 1006, reason: "mid-hold drop")),
                            ],
                            waitForStreamEnd: false
                        )
                    }
                    return conn2
                },
                flushTimeout: .milliseconds(500),
                diffThrottleInterval: .seconds(5),
                silenceTailDurationMs: 0
            )
            coord.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
            let deadline = ContinuousClock.now + .seconds(2)
            while !conn2.isWaitingAfterSetup && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            await coord.endPushToTalkAndWait()
            #expect(coord.state == .idle)
            #expect(spy.renderedText() == "First. Third.")
        }
    }

    @Test("Audit #6: Error-path drains activeReceiveTask completely before flushFinalOutputIfNeeded runs")
    func errorPathDrainsActiveReceiveTaskBeforeFlush() async throws {
        final class OverlapDetectingInjector: TextInjecting, @unchecked Sendable {
            private let lock = NSLock()
            private var inFlight = 0
            private var _maxConcurrent = 0
            private var _pasted: [String] = []
            private var _typeDiffCount = 0
            private let enteredTypeDiff = DispatchSemaphore(value: 0)
            private let releaseTypeDiff = DispatchSemaphore(value: 0)
            private let blockFirstTypeDiff: Bool

            init(blockFirstTypeDiff: Bool) {
                self.blockFirstTypeDiff = blockFirstTypeDiff
            }

            var maxConcurrent: Int { lock.withLock { _maxConcurrent } }
            var pasted: [String] { lock.withLock { _pasted } }

            func waitForTypeDiffEntry(timeout: DispatchTimeInterval = .seconds(2)) -> Bool {
                enteredTypeDiff.wait(timeout: .now() + timeout) == .success
            }

            func allowTypeDiffToFinish() {
                releaseTypeDiff.signal()
            }

            func replaceWord(backspaceCount: Int, text: String) throws {}

            func typeDiff(backspaceCount: Int, appendText: String) throws {
                let shouldBlock = lock.withLock { () -> Bool in
                    inFlight += 1
                    _maxConcurrent = max(_maxConcurrent, inFlight)
                    _typeDiffCount += 1
                    return blockFirstTypeDiff && _typeDiffCount == 1
                }
                defer {
                    lock.withLock { inFlight -= 1 }
                }
                if shouldBlock {
                    enteredTypeDiff.signal()
                    _ = releaseTypeDiff.wait(timeout: .now() + .seconds(2))
                }
            }

            func pasteText(_ text: String) throws {
                lock.withLock {
                    inFlight += 1
                    _maxConcurrent = max(_maxConcurrent, inFlight)
                    _pasted.append(text)
                }
                lock.withLock { inFlight -= 1 }
            }
        }

        final class FailOnStreamEndTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var responses: [String]
            private var closed = false
            private var waitCont: CheckedContinuation<String, Error>?

            init(responses: [String]) {
                self.responses = responses
            }

            func sendText(_ text: String) async throws {
                if text.contains("audioStreamEnd") {
                    throw GeminiLiveError.connectionFailed("broken pipe on streamEnd")
                }
            }

            func receiveText() async throws -> String {
                if let next = lock.withLock({ () -> String? in
                    guard !responses.isEmpty else { return nil }
                    return responses.removeFirst()
                }) {
                    return next
                }
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        let isClosed = lock.withLock { () -> Bool in
                            if closed { return true }
                            waitCont = cont
                            return false
                        }
                        if isClosed {
                            cont.resume(throwing: CancellationError())
                        }
                    }
                } onCancel: {
                    let c = self.lock.withLock { () -> CheckedContinuation<String, Error>? in
                        let p = self.waitCont
                        self.waitCont = nil
                        return p
                    }
                    c?.resume(throwing: CancellationError())
                }
            }

            func close() async {
                let c = lock.withLock { () -> CheckedContinuation<String, Error>? in
                    closed = true
                    let p = waitCont
                    waitCont = nil
                    return p
                }
                c?.resume(throwing: CancellationError())
            }
        }

        // Live mode: activeReceiveTask is inside textInjector.typeDiff when sendAudioStreamEnd fails;
        // error-path flushFinalOutputIfNeeded() must wait for activeReceiveTask to exit before injecting (zero overlap).
        let injector = OverlapDetectingInjector(blockFirstTypeDiff: true)
        let transport = FailOnStreamEndTransport(responses: [
            #"{"setupComplete":{}}"#,
            #"{"serverContent":{"interimInputTranscription":{"text":"In flight"}}}"#,
            #"{"serverContent":{"interimInputTranscription":{"text":"In flight updated"}}}"#,
        ])
        let coord = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_ERR_DRAIN"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x06, count: 3_200)]),
            textInjector: injector,
            transportFactory: { _, _ in transport },
            flushTimeout: .milliseconds(300),
            diffThrottleInterval: .seconds(5),
            silenceTailDurationMs: 0
        )

        coord.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        #expect(injector.waitForTypeDiffEntry())

        // Trigger endPushToTalk -> sendAudioStreamEnd throws while activeReceiveTask is still blocked inside typeDiff!
        let endTask = Task {
            await coord.endPushToTalkAndWait()
        }
        try await Task.sleep(for: .milliseconds(40))
        // Coordinator must NOT have reached .error while activeReceiveTask is still inside typeDiff.
        if case .error = coord.state {
            Issue.record("Coordinator entered .error before activeReceiveTask finished draining")
        }
        injector.allowTypeDiffToFinish()
        await endTask.value

        #expect(injector.maxConcurrent == 1, "Expected serialized textInjector calls with zero race, got \(injector.maxConcurrent)")
        if case .error(let msg) = coord.state {
            #expect(msg.contains("broken pipe"))
        } else {
            Issue.record("Expected .error after sendAudioStreamEnd failure, got \(coord.state)")
        }
    }

    @Test("Audit #7: KeychainStore.saveAPIKey uses non-interactive update fallback and beginPushToTalk never blocks caller on readAPIKey")
    func keychainSaveNonInteractiveFallbackAndNonBlockingBeginPushToTalk() async throws {
        // 1. KeychainStore.saveAPIKey passes LAContext(interactionNotAllowed = true) to SecItemUpdate
        //    and falls back to delete + add on errSecInteractionNotAllowed / errSecAuthFailed.
        final class MockKeychainBackend: KeychainBackend, @unchecked Sendable {
            private let lock = NSLock()
            private let updateStatuses: [OSStatus]
            private var updateIndex = 0
            private var _calls: [String] = []
            private var _updateSawNonInteractiveLAContext = false

            init(updateStatuses: [OSStatus]) {
                self.updateStatuses = updateStatuses
            }

            var calls: [String] { lock.withLock { _calls } }
            var updateSawNonInteractiveLAContext: Bool { lock.withLock { _updateSawNonInteractiveLAContext } }

            func copyMatching(_ query: [String: Any]) -> (OSStatus, Any?) {
                lock.withLock { _calls.append("copyMatching") }
                return (errSecItemNotFound, nil)
            }

            func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
                lock.withLock {
                    _calls.append("update")
                    if let ctx = query[kSecUseAuthenticationContext as String] as? LAContext,
                       ctx.interactionNotAllowed {
                        _updateSawNonInteractiveLAContext = true
                    }
                    let idx = min(updateIndex, updateStatuses.count - 1)
                    updateIndex += 1
                    return updateStatuses[idx]
                }
            }

            func add(_ query: [String: Any]) -> OSStatus {
                lock.withLock { _calls.append("add") }
                return errSecSuccess
            }

            func delete(_ query: [String: Any]) -> OSStatus {
                lock.withLock { _calls.append("delete") }
                return errSecSuccess
            }
        }

        for blockedStatus in [errSecInteractionNotAllowed, errSecAuthFailed] {
            let backend = MockKeychainBackend(updateStatuses: [blockedStatus])
            let store = KeychainStore(service: "com.tidaltype.test.mock", account: "mac", backend: backend)
            try store.saveAPIKey("NEW_API_KEY")
            #expect(backend.updateSawNonInteractiveLAContext == true)
            #expect(backend.calls == ["update", "delete", "add"])
        }

        let notFoundBackend = MockKeychainBackend(updateStatuses: [errSecItemNotFound])
        let notFoundStore = KeychainStore(service: "com.tidaltype.test.mock", account: "mac", backend: notFoundBackend)
        try notFoundStore.saveAPIKey("NEW_API_KEY")
        #expect(notFoundBackend.updateSawNonInteractiveLAContext == true)
        #expect(notFoundBackend.calls == ["update", "add"])

        let ioErrorBackend = MockKeychainBackend(updateStatuses: [errSecIO])
        let ioErrorStore = KeychainStore(service: "com.tidaltype.test.mock", account: "mac", backend: ioErrorBackend)
        do {
            try ioErrorStore.saveAPIKey("NEW_API_KEY")
            Issue.record("Expected unexpectedStatus(errSecIO)")
        } catch let err as KeychainError {
            #expect(err == .unexpectedStatus(errSecIO))
        }
        #expect(ioErrorBackend.calls == ["update"])

        // 2. beginPushToTalk fast-fails synchronously via non-interactive hasAPIKey() without calling readAPIKey().
        final class NonInteractiveSpyKeychain: KeychainStoring, @unchecked Sendable {
            private let lock = NSLock()
            private let present: Bool
            private let blockSemaphore: DispatchSemaphore?
            private let readStartedSemaphore: DispatchSemaphore?
            private let readReturnValue: String?
            private var _hasCalls = 0
            private var _readCalls = 0

            init(
                present: Bool,
                blockSemaphore: DispatchSemaphore? = nil,
                readStartedSemaphore: DispatchSemaphore? = nil,
                readReturnValue: String? = "DUMMY_ASYNC_KEY"
            ) {
                self.present = present
                self.blockSemaphore = blockSemaphore
                self.readStartedSemaphore = readStartedSemaphore
                self.readReturnValue = readReturnValue
            }

            var hasCalls: Int { lock.withLock { _hasCalls } }
            var readCalls: Int { lock.withLock { _readCalls } }

            func hasAPIKey() -> Bool {
                lock.withLock { _hasCalls += 1 }
                return present
            }

            func readAPIKey() throws -> String? {
                lock.withLock { _readCalls += 1 }
                readStartedSemaphore?.signal()
                _ = blockSemaphore?.wait(timeout: .now() + .seconds(5))
                return readReturnValue
            }

            func saveAPIKey(_ key: String) throws {}
            func deleteAPIKey() throws {}
        }

        let missingKeychain = NonInteractiveSpyKeychain(present: false)
        let missingCoord = VoiceTypingCoordinator(
            keychainStore: missingKeychain,
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(),
            textInjector: SpyVoiceTextInjector()
        )
        missingCoord.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        #expect(missingCoord.state == .error("Gemini API key is not configured."))
        #expect(missingKeychain.hasCalls == 1)
        #expect(missingKeychain.readCalls == 0)

        // 3. Blocking readAPIKey() (simulating SecurityAgent prompt) does NOT block beginPushToTalk caller thread,
        //    and cancelPushToTalk() cancels cleanly without deadlocking.
        let gate = DispatchSemaphore(value: 0)
        let readEntered = DispatchSemaphore(value: 0)
        defer { gate.signal() }

        let blockingKeychain = NonInteractiveSpyKeychain(
            present: true,
            blockSemaphore: gate,
            readStartedSemaphore: readEntered,
            readReturnValue: "DUMMY_BLOCKED_KEY"
        )
        let blockingCapture = MockAudioCaptureEngine()
        let blockingCoord = VoiceTypingCoordinator(
            keychainStore: blockingKeychain,
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: blockingCapture,
            textInjector: SpyVoiceTextInjector(),
            transportFactory: { _, _ in ScriptedTransport(responses: [.success(#"{"setupComplete":{}}"#)], waitForStreamEnd: true) },
            silenceTailDurationMs: 0
        )

        let beginStart = ContinuousClock.now
        blockingCoord.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let beginElapsed = ContinuousClock.now - beginStart
        #expect(beginElapsed < .milliseconds(250), "beginPushToTalk must not block caller on readAPIKey(), took \(beginElapsed)")
        #expect(blockingCoord.state == .connecting)
        let readDeadline = ContinuousClock.now + .seconds(2)
        while blockingKeychain.readCalls == 0 && ContinuousClock.now < readDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(blockingKeychain.readCalls == 1)

        // Cancelling while readAPIKey() is blocked immediately stops capture and transitions to .idle.
        blockingCoord.cancelPushToTalk()
        #expect(blockingCoord.state == .idle)
        #expect(blockingCapture.startCount == 1)
        #expect(blockingCapture.stopCount == 1)
    }

    @Test("Audit #8: endPushToTalkAndWait awaits active session in .listening startup race via pendingStartID")
    func endPushToTalkAndWaitHandlesListeningStartupRace() async throws {
        final class DelayedFinalTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var setupSent = false
            private var streamEndSeen = false
            private var finalSent = false
            private var waitCont: CheckedContinuation<Void, Error>?
            private var closed = false

            func sendText(_ text: String) async throws {
                if text.contains("audioStreamEnd") {
                    let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                        streamEndSeen = true
                        let p = waitCont
                        waitCont = nil
                        return p
                    }
                    c?.resume()
                }
            }

            func receiveText() async throws -> String {
                let isFirst = lock.withLock { () -> Bool in
                    if !setupSent {
                        setupSent = true
                        return true
                    }
                    return false
                }
                if isFirst {
                    return #"{"setupComplete":{}}"#
                }
                let shouldWait = lock.withLock { !streamEndSeen && !closed }
                if shouldWait {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        let done = lock.withLock { () -> Bool in
                            if closed || streamEndSeen { return true }
                            waitCont = cont
                            return false
                        }
                        if done {
                            if lock.withLock({ closed }) {
                                cont.resume(throwing: CancellationError())
                            } else {
                                cont.resume()
                            }
                        }
                    }
                }
                let shouldDeliverFinal = lock.withLock { () -> Bool in
                    if !finalSent {
                        finalSent = true
                        return true
                    }
                    return false
                }
                if shouldDeliverFinal {
                    try await Task.sleep(for: .milliseconds(50))
                    return #"{"serverContent":{"inputTranscription":{"text":"Startup race ok","languageCode":"en"},"generationComplete":true}}"#
                }
                throw CancellationError()
            }

            func close() async {
                let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    closed = true
                    let p = waitCont
                    waitCont = nil
                    return p
                }
                c?.resume(throwing: CancellationError())
            }
        }

        let spy = SpyVoiceTextInjector()
        let coordinator = VoiceTypingCoordinator(
            keychainStore: MockKeychainStore(initial: "DUMMY_LISTENING_RACE"),
            permissionChecker: MockMicPermissionChecker(),
            audioCapture: MockAudioCaptureEngine(initialFrames: [Data(repeating: 0x07, count: 3_200)]),
            textInjector: spy,
            transportFactory: { _, _ in DelayedFinalTransport() },
            flushTimeout: .milliseconds(500),
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )

        final class RaceSync: @unchecked Sendable {
            private let lock = NSLock()
            private var _reachedListening = false
            let endRequestedInListening = DispatchSemaphore(value: 0)
            var reachedListening: Bool { lock.withLock { _reachedListening } }
            func markReachedListening() { lock.withLock { _reachedListening = true } }
        }
        let sync = RaceSync()

        coordinator.onBeforeCompleteBeginningSessionForTesting = { [weak coordinator] in
            guard let coordinator else { return }
            let deadline = Date().addingTimeInterval(2.0)
            while coordinator.state != .listening && Date() < deadline {
                usleep(1_000)
            }
            sync.markReachedListening()
            // Hold before completeBeginningSession until endPushToTalkAndWait() has entered .finishing while sessionTask == nil.
            let waitEndDeadline = Date().addingTimeInterval(2.0)
            while coordinator.state != .finishing && Date() < waitEndDeadline {
                usleep(1_000)
            }
            _ = sync.endRequestedInListening.wait(timeout: .now() + .milliseconds(25))
        }

        let beginTask = Task.detached {
            coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        }

        let listenDeadline = ContinuousClock.now + .seconds(2)
        while !sync.reachedListening && ContinuousClock.now < listenDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sync.reachedListening)
        #expect(coordinator.state == .listening)

        // Call endPushToTalkAndWait() while state == .listening AND sessionTask == nil AND startingSessionID == activeID.
        let endTask = Task {
            await coordinator.endPushToTalkAndWait()
        }
        await beginTask.value
        sync.endRequestedInListening.signal()
        await endTask.value

        #expect(coordinator.state == .idle)
        #expect(spy.renderedText() == "Startup race ok")
    }
}
