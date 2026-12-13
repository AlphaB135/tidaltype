import Foundation
import KeyPipeline
import LayoutKit
import Testing
import VoiceKit

@Suite("Tier 1 — F18..F21 VoiceKit")
struct Tier1VoiceKitTests {
    // MARK: - F18: Push-to-Talk Hotkey (Hold-to-Talk) (5 tests)

    @Test("F18/T1: KeyPipelineController HotkeyRegistry PTT events drive VoiceTypingCoordinator state contract", .tags(.m0, .tier1))
    func f18_m0_keyPipelineControllerWiresPushToTalkDownAndUpToCoordinator() throws {
        let hotkeys = HotkeyRegistry(carbonBackend: nil)
        let controller = KeyPipelineController(
            injector: SpyTextInjector(),
            hotkeyRegistry: hotkeys,
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false)
        )
        let coordinator = VoiceTypingCoordinator()
        let downSem = DispatchSemaphore(value: 0)
        let upSem = DispatchSemaphore(value: 0)

        controller.onPushToTalkDown = {
            coordinator.beginPushToTalk(customVocabulary: ["TidalType"], pasteboardFallback: false)
            downSem.signal()
        }
        controller.onPushToTalkUp = {
            coordinator.endPushToTalk()
            upSem.signal()
        }

        #expect(coordinator.state == .idle)
        #expect(hotkeys.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        #expect(downSem.wait(timeout: .now() + .seconds(1)) == .success)
        #expect(coordinator.state == .listening)
        #expect(hotkeys.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false) == .passThrough)
        #expect(upSem.wait(timeout: .now() + .seconds(1)) == .success)
        #expect(coordinator.state == .idle)
    }

    @Test("F18/T1: VoiceTypingCoordinator cancel returns to idle from listening", .tags(.m0, .tier1))
    func f18_m0_coordinatorCancelReturnsToIdleFromListening() {
        let coordinator = VoiceTypingCoordinator()
        coordinator.beginPushToTalk(customVocabulary: ["Kubernetes"], pasteboardFallback: true)
        #expect(coordinator.state == .listening)
        coordinator.cancelPushToTalk()
        #expect(coordinator.state == .idle)
    }

    @Test("F18/T1: VoiceSessionState distinguishes connecting, listening, finishing, idle, and error", .tags(.m0, .tier1))
    func f18_m0_coordinatorStateSupportsConnectingListeningFinishingAndError() {
        let states: [VoiceSessionState] = [
            .idle,
            .connecting,
            .listening,
            .finishing,
            .error("timeout"),
        ]
        #expect(Set(states.map { String(describing: $0) }).count == 5)
        #expect(VoiceSessionState.error("timeout") == VoiceSessionState.error("timeout"))
        #expect(VoiceSessionState.error("a") != VoiceSessionState.error("b"))
    }

    @Test("F18/T1: VoiceKit object wires PTT audioStreamEnd flush with AVAudioEngine or WebSocket send", .tags(.m4, .tier1))
    func f18_voiceTypingCoordinatorExportsLiveAudioStreamEndIntegration() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let strings = try ProcessProbe.embeddedStrings(inBinaryAt: objURL)
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(strings.contains("audioStreamEnd"))
        #expect(symbols.contains {
            $0.contains("AVAudioEngine") || $0.contains("URLSessionWebSocketTask") || $0.contains("sendText")
        })
    }

    @Test("F18/T1: KeyPipeline links CGEventGetIntegerValueField to ignore PTT autorepeat events", .tags(.m2, .m4, .tier1))
    func f18_keyPipelineLinksEventTapAutorepeatCheckForPushToTalk() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("CGEventGetIntegerValueField") })
    }

    // MARK: - F19: Live Audio Capture (AVAudioEngine) (5 tests)

    @Test("F19/T1: Entitlements and Info.plist declare audio-input and microphone usage description", .tags(.m0, .tier1))
    func f19_m0_appEntitlementsAndPlistDeclareAudioInputAndMicUsage() throws {
        let entitlementsData = try Data(contentsOf: TestRepoPaths.entitlementsURL)
        let entPlist = try PropertyListSerialization.propertyList(from: entitlementsData, options: [], format: nil)
        let entDict = try #require(entPlist as? [String: Any])
        #expect((entDict["com.apple.security.device.audio-input"] as? Bool) == true)

        let infoData = try Data(contentsOf: TestRepoPaths.appInfoPlistURL)
        let infoPlist = try PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)
        let infoDict = try #require(infoPlist as? [String: Any])
        let micDesc = try #require(infoDict["NSMicrophoneUsageDescription"] as? String)
        #expect(!micDesc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test("F19/T1: Synthetic PCM16 frame matches 16 kHz mono 100 ms and 500 ms tail contract", .tags(.m0, .tier1))
    func f19_m0_syntheticPCMFrameMatchesGemini16kHzMono100msContract() {
        let frames = SyntheticPCMFixture.makeSineFrames(durationMs: 100)
        #expect(frames.count == 1)
        #expect(frames[0].count == 3_200)

        let silenceTail = SyntheticPCMFixture.makeSilenceBytes(ms: 500)
        #expect(silenceTail.count == 16_000)
        #expect(silenceTail.allSatisfy { $0 == 0 })
    }

    @Test("F19/T1: RIFF WAVE parser skips 4044-byte FLLR padding chunk cleanly", .tags(.m0, .tier1))
    func f19_m0_riffWaveParserHandlesFLLRPaddingChunkFromAfconvert() throws {
        let rawPCM = SyntheticPCMFixture.makeSineFrames(durationMs: 200).reduce(into: Data()) { $0.append($1) }
        let waveWithFLLR = SyntheticPCMFixture.makeRIFFWaveWithFLLR(pcmData: rawPCM, fllrBytes: 4_044)
        let extracted = try SyntheticPCMFixture.extractPCM(fromWaveData: waveWithFLLR)
        #expect(extracted.detectedFLLRChunk == true)
        #expect(extracted.pcmData == rawPCM)
    }

    @Test("F19/T1: VoiceKit object links AVAudioEngine and AVAudioConverter for mic capture", .tags(.m4, .tier1))
    func f19_voiceKitLinksAVAudioEngineAndAVAudioConverterForCapture() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("AVAudioEngine") })
        #expect(symbols.contains { $0.contains("AVAudioConverter") })
    }

    @Test("F19/T1: VoiceKit or TidalTypeApp checks AVCaptureDevice microphone permission", .tags(.m4, .tier1))
    func f19_voiceKitLinksAVCaptureDevicePermissionCheck() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let objSymbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        let appSymbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(
            objSymbols.contains { $0.contains("AVCaptureDevice") } ||
            appSymbols.contains { $0.contains("AVCaptureDevice") }
        )
    }

    // MARK: - F20: Gemini Live WebSocket Client (VoiceKit) (6 tests)

    @Test("F20/T1: SecretScrubber redacts API keys in URL query, headers, and raw strings", .tags(.m0, .tier1))
    func f20_m0_secretScrubberRedactsAPIKeyQueryParamAndHeader() {
        let fakeKey = "FAKE_TEST_API_KEY_123456"
        let raw = "GET wss://example.com/ws?key=\(fakeKey)&mode=SMART x-goog-api-key: \(fakeKey) Authorization: Bearer \(fakeKey) raw=\(fakeKey)"
        let scrubbed = SecretScrubber.scrub(raw, apiKey: fakeKey)

        #expect(!scrubbed.contains(fakeKey))
        #expect(scrubbed.contains("?key=[REDACTED]&mode=SMART"))
        #expect(scrubbed.contains("x-goog-api-key: [REDACTED]"))
        #expect(scrubbed.contains("Authorization: Bearer [REDACTED]"))

        // Also exercise URL/header regexes directly without passing apiKey so literal replacement cannot mask regex bugs.
        let syntheticQuerySecret = "DUMMY_URL_TOKEN_987654"
        let syntheticHeaderSecret = "DUMMY_HDR_TOKEN_987654"
        let syntheticBearerSecret = "DUMMY_BEARER_TOKEN_987654"
        let regexInput = "GET wss://example.com/ws?key=\(syntheticQuerySecret)&mode=SMART x-goog-api-key: \(syntheticHeaderSecret) Authorization: Bearer \(syntheticBearerSecret)"
        let regexScrubbed = SecretScrubber.scrub(regexInput, apiKey: nil)
        #expect(!regexScrubbed.contains(syntheticQuerySecret))
        #expect(!regexScrubbed.contains(syntheticHeaderSecret))
        #expect(!regexScrubbed.contains(syntheticBearerSecret))
        #expect(regexScrubbed.contains("?key=[REDACTED]&mode=SMART"))
        #expect(regexScrubbed.contains("x-goog-api-key: [REDACTED]"))
        #expect(regexScrubbed.contains("Authorization: Bearer [REDACTED]"))
    }

    @Test("F20/T1: VoiceTypingCoordinator transitions push-to-talk states cleanly", .tags(.m0, .tier1))
    func f20_m0_voiceTypingCoordinatorFollowsPushToTalkLifecycleStates() {
        let coordinator = VoiceTypingCoordinator()
        #expect(coordinator.state == .idle)
        coordinator.beginPushToTalk(customVocabulary: ["TidalType", "ไทดัลไทป์"], pasteboardFallback: false)
        #expect(coordinator.state == .listening)
        coordinator.endPushToTalk()
        #expect(coordinator.state == .idle)
    }

    @Test("F20/T1: Gemini Live spike doc records verified BidiGenerateContent schema", .tags(.m0, .tier1))
    func f20_m0_spikeDocDocumentsVerifiedBidiGenerateContentWireSchema() throws {
        let doc = try String(contentsOf: TestRepoPaths.geminiSpikeDocURL, encoding: .utf8)
        #expect(doc.contains("BidiGenerateContent"))
        #expect(doc.contains("models/gemini-transcribe-live-1"))
        #expect(doc.contains("x-goog-api-key"))
        #expect(doc.contains("\"VERBATIM\""))
        #expect(doc.contains("\"SMART\""))
        #expect(doc.contains("audio/pcm;rate=16000"))
        #expect(doc.contains("audioStreamEnd"))
        #expect(doc.contains("interimInputTranscription"))
        #expect(doc.contains("inputTranscription"))
        #expect(doc.contains("generationComplete"))
        #expect(doc.contains("1007"))
    }

    @Test("F20/T1: LiveSpikeCLI builds cleanly and links Security and AVFoundation", .tags(.m0, .tier1))
    func f20_m0_liveSpikeCLIBinaryBuildsAndLinksExpectedFrameworks() throws {
        let cliURL = try #require(TestRepoPaths.liveSpikeCLIURL())
        let out = try ProcessProbe.run(executable: "/usr/bin/otool", arguments: ["-L", cliURL.path])
        #expect(out.status == 0)
        #expect(out.stdout.contains("AVFoundation"))
        #expect(out.stdout.contains("Security"))
    }

    @Test("F20/T1: Production GeminiLiveClient completes loopback handshake and drives TranscriptDiffer", .tags(.m0, .tier1))
    func f20_m0_mockGeminiLiveServerCompletesLoopbackHandshakeAndStreamsSchema() async throws {
        let server = MockGeminiLiveServer(
            scriptedResponse: .init(
                interimTranscripts: ["Hello wrld", "Hello world"],
                finalTranscript: "Hello world.",
                languageCode: "en"
            )
        )
        _ = try await server.start()
        defer { server.stop() }

        let syntheticHeaderToken = "DUMMY_LOOPBACK_TOKEN"
        let client = GeminiLiveClient(endpointURL: server.webSocketURL)
        try await client.connect(
            apiKey: syntheticHeaderToken,
            mode: .smart,
            languageCodes: ["th-TH", "en-US"],
            customVocabulary: ["TidalType", "ไทดัลไทป์"]
        )

        let frames = SyntheticPCMFixture.makeSineFrames(durationMs: 300)
        #expect(frames.count == 3)
        for frame in frames {
            try await client.sendAudioFrame(frame)
        }
        try await client.sendAudioStreamEnd()

        var differ = TranscriptDiffer()
        var appliedEdits: [TranscriptEdit] = []
        var sawGenerationComplete = false
        var sawActivityEnd = false
        while !sawActivityEnd {
            let events = try await client.receiveEvents()
            for event in events {
                switch event {
                case .interimTranscript(let text):
                    appliedEdits.append(differ.update(target: text, isFinal: false))
                case .generationComplete:
                    sawGenerationComplete = true
                case .activityEnd:
                    sawActivityEnd = true
                default:
                    break
                }
            }
        }
        await client.close()

        #expect(server.requestHeaders["x-goog-api-key"] == syntheticHeaderToken)
        #expect(server.receivedAudioFrameCount == 3)
        #expect(server.receivedAudioStreamEnd == true)
        #expect(sawGenerationComplete == true)
        #expect(appliedEdits == [
            TranscriptEdit(backspaceCount: 0, insertText: "Hello wrld"),
            TranscriptEdit(backspaceCount: 3, insertText: "orld"),
        ])
        #expect(SecretScrubber.scrub(server.requestHeaders["x-goog-api-key"] ?? "", apiKey: syntheticHeaderToken) == "[REDACTED]")
    }

    @Test("F20/T1: VoiceKit object exports concrete GeminiLiveClient symbol", .tags(.m4, .tier1))
    func f20_voiceKitExportsGeminiLiveClientSymbol() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("GeminiLiveClient") })
    }

    // MARK: - F21: Real-Time TranscriptDiffer & Caret-Safe Injection (6 tests)

    @Test("F21/T1: TranscriptDiffer appends full text on first interim transcript", .tags(.m0, .tier1))
    func f21_m0_transcriptDifferAppendsFullTextOnFirstInterim() {
        var differ = TranscriptDiffer()
        let edit = differ.update(target: "hello", isFinal: false)
        #expect(edit == TranscriptEdit(backspaceCount: 0, insertText: "hello"))
    }

    @Test("F21/T1: TranscriptDiffer computes minimal common-prefix backspaces on revision", .tags(.m0, .tier1))
    func f21_m0_transcriptDifferComputesMinimalBackspacesOnInterimRevision() {
        var differ = TranscriptDiffer()
        _ = differ.update(target: "hello wrld", isFinal: false)
        let edit = differ.update(target: "hello world!", isFinal: false)
        #expect(edit == TranscriptEdit(backspaceCount: 3, insertText: "orld!"))
    }

    @Test("F21/T1: TranscriptDiffer revises Thai spacing in-place cleanly", .tags(.m0, .tier1))
    func f21_m0_transcriptDifferHandlesThaiSpacingRevisionCleanly() {
        var differ = TranscriptDiffer()
        _ = differ.update(target: "สวัสดี ครับ", isFinal: false)
        let edit = differ.update(target: "สวัสดีครับ", isFinal: false)
        #expect(edit == TranscriptEdit(backspaceCount: 4, insertText: "ครับ"))
    }

    @Test("F21/T1: TranscriptDiffer emits zero edits for duplicate consecutive interims", .tags(.m0, .tier1))
    func f21_m0_transcriptDifferEmitsZeroEditsForDuplicateConsecutiveInterims() {
        var differ = TranscriptDiffer()
        _ = differ.update(target: "Hello,", isFinal: false)
        let duplicate = differ.update(target: "Hello,", isFinal: false)
        #expect(duplicate == TranscriptEdit(backspaceCount: 0, insertText: ""))
    }

    @Test("F21/T1: TranscriptDiffer resets state cleanly after final utterance", .tags(.m0, .tier1))
    func f21_m0_transcriptDifferResetsStateAfterFinalUtterance() {
        var differ = TranscriptDiffer()
        _ = differ.update(target: "hello", isFinal: false)
        let finalEdit = differ.update(target: "hello", isFinal: true)
        #expect(finalEdit == TranscriptEdit(backspaceCount: 0, insertText: ""))

        let nextUtterance = differ.update(target: "สวัสดี", isFinal: false)
        #expect(nextUtterance == TranscriptEdit(backspaceCount: 0, insertText: "สวัสดี"))
    }

    @Test("F21/T1: VoiceKit object integrates TextInjecting diff and pasteboard fallback wiring", .tags(.m4, .tier1))
    func f21_voiceTypingCoordinatorWiresTextInjectingForLiveAndPasteboardFallback() throws {
        let voiceObj = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let voiceSymbols = try ProcessProbe.allSymbols(inObjectAt: voiceObj)
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)
        let hasLiveDiffInjection = voiceSymbols.contains { $0.contains("TextInjecting") }
            && keySymbols.contains { $0.contains("typeDiff") || $0.contains("CGEventKeyboardSetUnicodeString") }
        let hasPasteboardFallback = voiceSymbols.contains { $0.contains("pasteboardFallback") }
            && keySymbols.contains { $0.contains("pasteText") || $0.contains("NSPasteboard") }
        #expect(hasLiveDiffInjection && hasPasteboardFallback)
    }
}
