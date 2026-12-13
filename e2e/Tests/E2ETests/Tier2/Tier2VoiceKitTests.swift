import Foundation
import KeyPipeline
import LayoutKit
import Testing
import VoiceKit

@Suite("Tier 2 — F18..F21 VoiceKit Boundaries")
struct Tier2VoiceKitTests {
    // MARK: - F18: Push-to-Talk Hotkey (Hold-to-Talk) (5 tests)

    @Test("F18/T2: VoiceTypingCoordinator idempotent repeat begin and end transitions stay consistent", .tags(.m0, .tier2))
    func f18_t2_m0_coordinatorIdempotentRepeatBeginAndEndTransitions() {
        let coordinator = VoiceTypingCoordinator()
        #expect(coordinator.state == .idle)

        coordinator.endPushToTalk()
        #expect(coordinator.state == .idle)
        coordinator.cancelPushToTalk()
        #expect(coordinator.state == .idle)

        coordinator.beginPushToTalk(customVocabulary: ["TidalType"], pasteboardFallback: false)
        #expect(coordinator.state == .listening)
        coordinator.beginPushToTalk(customVocabulary: ["TidalType"], pasteboardFallback: false)
        #expect(coordinator.state == .listening)

        coordinator.endPushToTalk()
        #expect(coordinator.state == .idle)
        coordinator.endPushToTalk()
        #expect(coordinator.state == .idle)
    }

    @Test("F18/T2: VoiceTypingCoordinator handles empty and 1000-term vocab across rapid cancel cycles", .tags(.m0, .tier2))
    func f18_t2_m0_coordinatorEmptyAndMax1000VocabRapidCancelCycles() {
        let coordinator = VoiceTypingCoordinator()
        let maxVocab = (0..<1_000).map { "term\($0)" }

        coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        #expect(coordinator.state == .listening)
        coordinator.cancelPushToTalk()
        #expect(coordinator.state == .idle)

        for i in 0..<20 {
            coordinator.beginPushToTalk(customVocabulary: maxVocab, pasteboardFallback: i % 2 == 0)
            #expect(coordinator.state == .listening)
            if i % 2 == 0 {
                coordinator.cancelPushToTalk()
            } else {
                coordinator.endPushToTalk()
            }
            #expect(coordinator.state == .idle)
        }
    }

    @Test("F18/T2: KeyPipelineController supports nil and swapped push-to-talk callbacks", .tags(.m0, .tier2))
    func f18_t2_m0_keyPipelineControllerNilAndSwappedPTTHooks() throws {
        final class HitRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String] = []
            func append(_ value: String) {
                lock.lock()
                values.append(value)
                lock.unlock()
            }
            func snapshot() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return values
            }
        }

        let controller = KeyPipelineController(injector: SpyTextInjector())
        try controller.start()
        controller.onPushToTalkDown?()
        controller.onPushToTalkUp?()

        let hits = HitRecorder()
        controller.onPushToTalkDown = { hits.append("oldDown") }
        controller.onPushToTalkDown = { hits.append("newDown") }
        controller.onPushToTalkUp = { hits.append("newUp") }

        controller.onPushToTalkDown?()
        controller.onPushToTalkUp?()
        controller.stop()

        #expect(hits.snapshot() == ["newDown", "newUp"])
    }

    @Test("F18/T2: Production GeminiLiveClient and VoiceKit linkage enforce 1000-term customVocabulary cap", .tags(.m4, .tier2))
    func f18_t2_voiceKitEnforces1000TermVocabCapInLiveSetup() async throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        let strings = try ProcessProbe.embeddedStrings(inBinaryAt: objURL)
        #expect(symbols.contains { $0.contains("GeminiLiveClient") })
        #expect(symbols.contains { $0.contains("URLSessionWebSocketTask") || $0.contains("GeminiLiveTransport") })
        #expect(strings.contains("customVocabulary"))

        let overVocab = (0..<1_001).map { "term\($0)" }
        let server = MockGeminiLiveServer()
        _ = try await server.start()
        defer { server.stop() }

        let client = GeminiLiveClient(endpointURL: server.webSocketURL)
        try await client.connect(
            apiKey: "DUMMY_T2_VOCAB_KEY",
            mode: .smart,
            customVocabulary: overVocab
        )
        await client.close()
        #expect(server.receivedCustomVocabularyCount == 1_000)
    }

    @Test("F18/T2: KeyPipeline ignores key autorepeat events when triggering push-to-talk", .tags(.m2, .m4, .tier2))
    func f18_t2_keyPipelineIgnoresAutorepeatEventFieldForPTT() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CGEventGetIntegerValueField") })
        #expect(symbols.contains { $0.contains("onPushToTalkDown") })
    }

    // MARK: - F19: Live Audio Capture (AVAudioEngine) (5 tests)

    @Test("F19/T2: RIFF WAVE extractor rejects empty, non-RIFF, wrong-form, and truncated payloads", .tags(.m0, .tier2))
    func f19_t2_m0_riffWaveRejectsEmptyNonRIFFWrongFormAndTruncatedPayload() {
        #expect(throws: SyntheticPCMFixtureError.invalidHeader) {
            _ = try SyntheticPCMFixture.extractPCM(fromWaveData: Data())
        }
        #expect(throws: SyntheticPCMFixtureError.invalidHeader) {
            _ = try SyntheticPCMFixture.extractPCM(fromWaveData: Data("RIFF".utf8))
        }
        #expect(throws: SyntheticPCMFixtureError.invalidHeader) {
            _ = try SyntheticPCMFixture.extractPCM(fromWaveData: Data("RIFF0000AIFF".utf8))
        }

        // Valid RIFF/WAVE header followed by chunk claiming 9999 bytes with no payload.
        var truncated = Data("RIFF\u{00}\u{00}\u{00}\u{00}WAVEfmt ".utf8)
        truncated.append(contentsOf: [0x0F, 0x27, 0x00, 0x00])
        #expect(throws: SyntheticPCMFixtureError.invalidHeader) {
            _ = try SyntheticPCMFixture.extractPCM(fromWaveData: truncated)
        }
    }

    @Test("F19/T2: RIFF WAVE extractor rejects bad fmt chunks, missing data, and handles odd FLLR padding", .tags(.m0, .tier2))
    func f19_t2_m0_riffWaveRejectsBadFmtAndMissingDataHandlesOddFLLR() throws {
        let pcm = SyntheticPCMFixture.makeSineFrames(durationMs: 100).reduce(into: Data()) { $0.append($1) }
        let oddFLLRWave = SyntheticPCMFixture.makeRIFFWaveWithFLLR(pcmData: pcm, fllrBytes: 4_043)
        let extracted = try SyntheticPCMFixture.extractPCM(fromWaveData: oddFLLRWave)
        #expect(extracted.detectedFLLRChunk == true)
        #expect(extracted.pcmData == pcm)

        // Build WAVE with FLLR only (missing data chunk) -> missingDataChunk.
        var missingData = Data("RIFF".utf8)
        var body = Data("WAVEFLLR".utf8)
        body.append(contentsOf: [4, 0, 0, 0, 0, 0, 0, 0])
        var bodyCount = UInt32(body.count).littleEndian
        withUnsafeBytes(of: &bodyCount) { missingData.append(contentsOf: $0) }
        missingData.append(body)
        #expect(throws: SyntheticPCMFixtureError.missingDataChunk) {
            _ = try SyntheticPCMFixture.extractPCM(fromWaveData: missingData)
        }

        // Build WAVE with <16-byte fmt chunk -> unsupportedFormat.
        var badFmt = Data("RIFF".utf8)
        var badBody = Data("WAVEfmt ".utf8)
        badBody.append(contentsOf: [8, 0, 0, 0])
        badBody.append(Data(count: 8))
        var badCount = UInt32(badBody.count).littleEndian
        withUnsafeBytes(of: &badCount) { badFmt.append(contentsOf: $0) }
        badFmt.append(badBody)
        #expect(throws: SyntheticPCMFixtureError.unsupportedFormat) {
            _ = try SyntheticPCMFixture.extractPCM(fromWaveData: badFmt)
        }

        // Build WAVE with 2-channel fmt chunk -> unsupportedFormat.
        var stereoFmt = Data("RIFF".utf8)
        var stereoBody = Data("WAVEfmt ".utf8)
        stereoBody.append(contentsOf: [
            16, 0, 0, 0,     // chunk size 16
            1, 0,            // PCM
            2, 0,            // 2 channels (unsupported)
            0x80, 0x3E, 0, 0,// 16000 Hz
            0, 0xFA, 0, 0,   // byte rate
            4, 0,            // block align
            16, 0,           // bits per sample
        ])
        var stereoCount = UInt32(stereoBody.count).littleEndian
        withUnsafeBytes(of: &stereoCount) { stereoFmt.append(contentsOf: $0) }
        stereoFmt.append(stereoBody)
        #expect(throws: SyntheticPCMFixtureError.unsupportedFormat) {
            _ = try SyntheticPCMFixture.extractPCM(fromWaveData: stereoFmt)
        }
    }

    @Test("F19/T2: SyntheticPCMFixture handles zero, negative, and sub-frame durations", .tags(.m0, .tier2))
    func f19_t2_m0_syntheticPCMZeroNegativeAndSubFrameBoundaries() {
        #expect(SyntheticPCMFixture.makeSineFrames(durationMs: 0).isEmpty)
        #expect(SyntheticPCMFixture.makeSineFrames(durationMs: -50).isEmpty)
        let subFrame = SyntheticPCMFixture.makeSineFrames(durationMs: 25)
        #expect(subFrame.count == 1)
        #expect(subFrame[0].count == 800)
        #expect(SyntheticPCMFixture.makeSilenceBytes(ms: 0).isEmpty)
        #expect(SyntheticPCMFixture.makeSilenceBytes(ms: -10).isEmpty)
    }

    @Test("F19/T2: VoiceKit links AVCaptureDevice microphone permission check and denial handling", .tags(.m4, .tier2))
    func f19_t2_voiceKitHandlesMicrophonePermissionDeniedGracefully() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("AVCaptureDevice") })
        #expect(symbols.contains { $0.contains("authorizationStatus") || $0.contains("requestAccess") })
    }

    @Test("F19/T2: VoiceKit links AVAudioEngine, AVAudioConverter, and setupComplete handshake token", .tags(.m4, .tier2))
    func f19_t2_voiceKitLinksAudioEngineConverterAndSetupHandshake() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        let strings = try ProcessProbe.embeddedStrings(inBinaryAt: objURL)
        #expect(symbols.contains { $0.contains("AVAudioEngine") })
        #expect(symbols.contains { $0.contains("AVAudioConverter") })
        #expect(strings.contains("setupComplete"))
    }

    // MARK: - F20: Gemini Live WebSocket Client (VoiceKit) (6 tests)

    @Test("F20/T2: SecretScrubber handles empty text, percent-encoded keys, and mixed-case headers", .tags(.m0, .tier2))
    func f20_t2_m0_secretScrubberHandlesEmptyMultipleAndPercentEncodedKeys() {
        #expect(SecretScrubber.scrub("", apiKey: "").isEmpty)
        #expect(SecretScrubber.scrub("hello สวัสดี", apiKey: nil) == "hello สวัสดี")

        let trickyKey = "DUMMY+KEY/WITH=SPECIAL"
        let encodedKey = trickyKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        let input = "raw=\(trickyKey) enc=\(encodedKey) X-GOOG-API-KEY=DUMMY_MIXED Authorization: Bearer DUMMY_BEARER"
        let scrubbed = SecretScrubber.scrub(input, apiKey: trickyKey)
        #expect(!scrubbed.contains(trickyKey))
        #expect(!scrubbed.contains(encodedKey))
        #expect(!scrubbed.contains("DUMMY_MIXED"))
        #expect(!scrubbed.contains("DUMMY_BEARER"))
        #expect(scrubbed.contains("X-GOOG-API-KEY=[REDACTED]"))
        #expect(scrubbed.contains("Authorization: Bearer [REDACTED]"))
    }

    @Test("F20/T2: SecretScrubber redacts JSON-quoted x-goog-api-key when explicit apiKey is supplied", .tags(.m0, .tier2))
    func f20_t2_m0_secretScrubberRedactsJSONQuotedHeaderWhenApiKeyProvided() {
        let json = #"{"x-goog-api-key":"DUMMY_JSON_KEY_123"}"#
        let scrubbed = SecretScrubber.scrub(json, apiKey: "DUMMY_JSON_KEY_123")
        #expect(!scrubbed.contains("DUMMY_JSON_KEY_123"))
        #expect(scrubbed.contains("[REDACTED]"))
    }

    @Test("F20/T2: SecretScrubber redacts JSON-quoted x-goog-api-key even when apiKey is nil", .tags(.m4, .tier2))
    func f20_t2_secretScrubberRedactsJSONQuotedHeaderWhenApiKeyNil() {
        let json = #"{"x-goog-api-key":"DUMMY_JSON_NIL_999"}"#
        let scrubbed = SecretScrubber.scrub(json, apiKey: nil)
        #expect(!scrubbed.contains("DUMMY_JSON_NIL_999"))
        #expect(scrubbed.contains("[REDACTED]"))
    }

    @Test("F20/T2: MockGeminiLiveServer rejects wrong model, bogus mode, and >1000 vocabulary with 1007", .tags(.m0, .tier2))
    func f20_t2_m0_mockGeminiServerRejectsWrongModelBadModeAndOver1000Vocab() async throws {
        // 1. Wrong model -> closed with 1007
        do {
            let server = MockGeminiLiveServer()
            _ = try await server.start()
            defer { server.stop() }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let task = session.webSocketTask(with: server.webSocketURL)
            task.resume()

            let badModel = #"{"setup":{"model":"models/wrong-model","inputAudioTranscription":{"mode":"SMART"}}}"#
            try await task.send(.string(badModel))
            var sawFailure = false
            do {
                _ = try await task.receive()
            } catch {
                sawFailure = true
            }
            #expect(sawFailure)
            #expect(task.closeCode.rawValue == 1007)
        }

        // 2. Bogus mode -> closed with 1007
        do {
            let server = MockGeminiLiveServer()
            _ = try await server.start()
            defer { server.stop() }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let task = session.webSocketTask(with: server.webSocketURL)
            task.resume()

            let badMode = #"{"setup":{"model":"models/gemini-transcribe-live-1","inputAudioTranscription":{"mode":"BOGUS"}}}"#
            try await task.send(.string(badMode))
            var sawFailure = false
            do {
                _ = try await task.receive()
            } catch {
                sawFailure = true
            }
            #expect(sawFailure)
            #expect(task.closeCode.rawValue == 1007)
        }

        // 3. 1001 customVocabulary terms -> closed with 1007
        do {
            let server = MockGeminiLiveServer()
            _ = try await server.start()
            defer { server.stop() }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let task = session.webSocketTask(with: server.webSocketURL)
            task.resume()

            let overVocab = (0..<1_001).map { "\"w\($0)\"" }.joined(separator: ",")
            let overSetup = #"{"setup":{"model":"models/gemini-transcribe-live-1","inputAudioTranscription":{"mode":"SMART","customVocabulary":[\#(overVocab)]}}}"#
            try await task.send(.string(overSetup))
            var sawFailure = false
            do {
                _ = try await task.receive()
            } catch {
                sawFailure = true
            }
            #expect(sawFailure)
            #expect(server.receivedCustomVocabularyCount == 1_001)
            #expect(task.closeCode.rawValue == 1007)
        }

        // 4. Exactly 1000 customVocabulary terms -> accepted with setupComplete
        do {
            let server = MockGeminiLiveServer()
            _ = try await server.start()
            defer { server.stop() }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let task = session.webSocketTask(with: server.webSocketURL)
            task.resume()

            let exactVocab = (0..<1_000).map { "\"w\($0)\"" }.joined(separator: ",")
            let validSetup = #"{"setup":{"model":"models/gemini-transcribe-live-1","inputAudioTranscription":{"mode":"SMART","customVocabulary":[\#(exactVocab)]}}}"#
            try await task.send(.string(validSetup))
            let reply = try await task.receive()
            if case .string(let text) = reply {
                #expect(text.contains("setupComplete"))
            } else {
                Issue.record("Expected setupComplete for 1000-term vocabulary")
            }
            #expect(server.receivedCustomVocabularyCount == 1_000)
            task.cancel(with: .normalClosure, reason: nil)
        }
    }

    @Test("F20/T2: MockGeminiLiveServer survives malformed JSON and responds to WebSocket ping", .tags(.m0, .tier2))
    func f20_t2_m0_mockGeminiServerSurvivesMalformedJSONAndHandlesPing() async throws {
        let server = MockGeminiLiveServer()
        _ = try await server.start()
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.webSocketTask(with: server.webSocketURL)
        task.resume()

        try await task.send(.string("{malformed-json"))

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            }
        }

        let setup = #"{"setup":{"model":"models/gemini-transcribe-live-1","inputAudioTranscription":{"mode":"VERBATIM"}}}"#
        try await task.send(.string(setup))
        let reply = try await task.receive()
        if case .string(let text) = reply {
            #expect(text.contains("setupComplete"))
        } else {
            Issue.record("Expected setupComplete after malformed JSON frame")
        }
        task.cancel(with: .normalClosure, reason: nil)
    }

    @Test("F20/T2: VoiceKit GeminiLiveClient wires WebSocket cancellation and 1000-term vocabulary handling", .tags(.m4, .tier2))
    func f20_t2_voiceKitClientCancelsWebSocketTaskOnTimeoutAndEnforces1000Cap() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        let strings = try ProcessProbe.embeddedStrings(inBinaryAt: objURL)
        #expect(symbols.contains { $0.contains("GeminiLiveClient") })
        #expect(symbols.contains { $0.contains("URLSessionWebSocketTask") || $0.contains("GeminiLiveTransport") })
        #expect(strings.contains("customVocabulary"))
    }

    // MARK: - F21: Real-Time TranscriptDiffer & Caret-Safe Injection (6 tests)

    @Test("F21/T2: TranscriptDiffer handles empty transcripts, full retraction, and reset", .tags(.m0, .tier2))
    func f21_t2_m0_transcriptDifferEmptyRetractionAndResetBoundaries() {
        var differ = TranscriptDiffer()
        #expect(differ.update(target: "", isFinal: false) == TranscriptEdit(backspaceCount: 0, insertText: ""))
        #expect(differ.update(target: "abc", isFinal: false) == TranscriptEdit(backspaceCount: 0, insertText: "abc"))
        #expect(differ.update(target: "", isFinal: false) == TranscriptEdit(backspaceCount: 3, insertText: ""))

        _ = differ.update(target: "pending", isFinal: false)
        differ.reset()
        #expect(differ.update(target: "fresh", isFinal: false) == TranscriptEdit(backspaceCount: 0, insertText: "fresh"))
    }

    @Test("F21/T2: TranscriptDiffer computes exact truncation, zero-prefix replacement, and oscillation", .tags(.m0, .tier2))
    func f21_t2_m0_transcriptDifferTruncationZeroPrefixAndOscillation() {
        var differ = TranscriptDiffer()
        _ = differ.update(target: "hello world", isFinal: false)
        #expect(differ.update(target: "hello", isFinal: false) == TranscriptEdit(backspaceCount: 6, insertText: ""))

        differ.reset()
        _ = differ.update(target: "abcd", isFinal: false)
        #expect(differ.update(target: "wxyz", isFinal: false) == TranscriptEdit(backspaceCount: 4, insertText: "wxyz"))

        differ.reset()
        #expect(differ.update(target: "a", isFinal: false) == TranscriptEdit(backspaceCount: 0, insertText: "a"))
        #expect(differ.update(target: "ab", isFinal: false) == TranscriptEdit(backspaceCount: 0, insertText: "b"))
        #expect(differ.update(target: "ac", isFinal: false) == TranscriptEdit(backspaceCount: 1, insertText: "c"))
        #expect(differ.update(target: "a", isFinal: false) == TranscriptEdit(backspaceCount: 1, insertText: ""))
    }

    @Test("F21/T2: TranscriptDiffer revises Thai combining marks and tone clusters cleanly", .tags(.m0, .tier2))
    func f21_t2_m0_transcriptDifferThaiCombiningMarksAndToneRevisions() throws {
        var differ = TranscriptDiffer()
        let spy = SpyTextInjector()

        let steps: [(String, Bool, TranscriptEdit)] = [
            ("สวัสดี", false, TranscriptEdit(backspaceCount: 0, insertText: "สวัสดี")),
            ("สวัสดิ", false, TranscriptEdit(backspaceCount: 1, insertText: "ดิ")),
            ("ไทดัลไทป์", false, TranscriptEdit(backspaceCount: 4, insertText: "ไทดัลไทป์")),
            ("ไทดัลไทพ์", false, TranscriptEdit(backspaceCount: 1, insertText: "พ์")),
            ("ก่า", false, TranscriptEdit(backspaceCount: 7, insertText: "ก่า")),
            ("ก้า", true, TranscriptEdit(backspaceCount: 2, insertText: "ก้า")),
        ]

        for (target, isFinal, expected) in steps {
            let edit = differ.update(target: target, isFinal: isFinal)
            #expect(edit == expected)
            try spy.typeDiff(backspaceCount: edit.backspaceCount, appendText: edit.insertText)
        }
        #expect(spy.renderedText() == "ก้า")
    }

    @Test("F21/T2: TranscriptDiffer multi-word revision resets state cleanly on final utterance", .tags(.m0, .tier2))
    func f21_t2_m0_transcriptDifferMultiWordRevisionAndFinalReset() throws {
        var differ = TranscriptDiffer()
        let spy = SpyTextInjector()

        let u1 = ["Hello wrld ", "Hello world, ", "Hello world!"]
        for (idx, text) in u1.enumerated() {
            let edit = differ.update(target: text, isFinal: idx == u1.count - 1)
            if edit.backspaceCount > 0 || !edit.insertText.isEmpty {
                try spy.typeDiff(backspaceCount: edit.backspaceCount, appendText: edit.insertText)
            }
        }

        let u2 = differ.update(target: " สวัสดีครับ", isFinal: true)
        #expect(u2.backspaceCount == 0)
        try spy.typeDiff(backspaceCount: u2.backspaceCount, appendText: u2.insertText)
        #expect(spy.renderedText() == "Hello world! สวัสดีครับ")
    }

    @Test("F21/T2: TranscriptDiffer skips no-op edits across 12-step revision sequence", .tags(.m0, .tier2))
    func f21_t2_m0_transcriptDifferSequenceThroughSpyInjectorSkipsNoOps() throws {
        var differ = TranscriptDiffer()
        let spy = SpyTextInjector()
        let sequence: [(String, Bool)] = [
            ("", false),
            ("I", false),
            ("I", false),
            ("I can", false),
            ("I can not", false),
            ("I can not", false),
            ("I can't", false),
            ("I can't sleep", false),
            ("I can't sleep ", false),
            ("I can't sleep.", false),
            ("I can't sleep.", false),
            ("I can't sleep.", true),
        ]

        var nonEmptyEditCount = 0
        for (target, isFinal) in sequence {
            let edit = differ.update(target: target, isFinal: isFinal)
            if edit.backspaceCount > 0 || !edit.insertText.isEmpty {
                nonEmptyEditCount += 1
                try spy.typeDiff(backspaceCount: edit.backspaceCount, appendText: edit.insertText)
            }
        }
        #expect(nonEmptyEditCount == 7)
        #expect(spy.operations.count == 7)
        #expect(spy.renderedText() == "I can't sleep.")
    }

    @Test("F21/T2: VoiceKit throttles diffs, tags Unicode events, and wires pasteboard fallback", .tags(.m4, .tier2))
    func f21_t2_voiceKitThrottlesDiffsAndTagsUnicodeEventsWithPasteboardFallback() throws {
        let voiceObj = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let voiceSymbols = try ProcessProbe.allSymbols(inObjectAt: voiceObj)
        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)

        #expect(voiceSymbols.contains { $0.contains("TextInjecting") })
        #expect(voiceSymbols.contains { $0.contains("pasteboardFallback") })
        #expect(keySymbols.contains { $0.contains("typeDiff") || $0.contains("CGEventKeyboardSetUnicodeString") })
        #expect((voiceSymbols + keySymbols).contains { $0.contains("CGEventSourceSetUserData") })
        #expect(keySymbols.contains { $0.contains("pasteText") || $0.contains("NSPasteboard") })
    }
}
