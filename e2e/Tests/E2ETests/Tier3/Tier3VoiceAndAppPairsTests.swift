import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import Testing
import VoiceKit

@Suite("Tier 3 — F18..F26 Pairwise VoiceKit & App Combinations")
struct Tier3VoiceAndAppPairsTests {
    @Test("F18+F19/T3: PTT hotkey drives VoiceTypingCoordinator audio capture and flushes audioStreamEnd", .tags(.m4, .tier3))
    func f18_f19_pushToTalkStartsAudioCaptureAndFlushesAudioStreamEnd() async throws {
        let server = MockGeminiLiveServer()
        _ = try await server.start()
        defer { server.stop() }

        let hotkeys = HotkeyRegistry(carbonBackend: nil)
        let capture = E2EMockAudioCaptureEngine()
        let spy = SpyTextInjector()
        let coordinator = VoiceTypingCoordinator(
            keychainStore: InMemoryKeychainStore(initialValue: "DUMMY_F18_F19_KEY"),
            permissionChecker: E2EMockMicrophonePermissionChecker(),
            audioCapture: capture,
            textInjector: spy,
            endpointURL: server.webSocketURL,
            diffThrottleInterval: .zero,
            deletionGranularityProvider: { .graphemeCluster },
            silenceTailDurationMs: 0
        )

        hotkeys.onPushToTalkDown = {
            coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        }
        hotkeys.onPushToTalkUp = {
            coordinator.endPushToTalk()
        }

        #expect(hotkeys.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        let startDeadline = ContinuousClock.now + .seconds(2)
        while coordinator.state != .listening && ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(capture.startCount == 1)

        #expect(hotkeys.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false) == .passThrough)
        let endDeadline = ContinuousClock.now + .seconds(2)
        while coordinator.state != .idle && ContinuousClock.now < endDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(capture.stopCount >= 1)
        #expect(server.receivedAudioStreamEnd == true)

        let voiceObj = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: voiceObj)
        let strings = try ProcessProbe.embeddedStrings(inBinaryAt: voiceObj)
        #expect(symbols.contains { $0.contains("AVAudioEngine") })
        #expect(symbols.contains { $0.contains("AVAudioConverter") })
        #expect(strings.contains("audioStreamEnd"))
    }

    @Test("F18+F20/T3: Push-to-talk lifecycle drives production GeminiLiveClient stream", .tags(.m4, .tier3))
    func f18_f20_pushToTalkLifecycleDrivesGeminiLiveClientStream() async throws {
        let server = MockGeminiLiveServer(
            scriptedResponse: .init(
                interimTranscripts: ["Testing", "Testing voice"],
                finalTranscript: "Testing voice!",
                languageCode: "en"
            )
        )
        _ = try await server.start()
        defer { server.stop() }

        let spy = SpyTextInjector()
        let coordinator = VoiceTypingCoordinator(
            keychainStore: InMemoryKeychainStore(initialValue: "DUMMY_F18_F20_KEY"),
            permissionChecker: E2EMockMicrophonePermissionChecker(),
            audioCapture: E2EMockAudioCaptureEngine(),
            textInjector: spy,
            endpointURL: server.webSocketURL,
            diffThrottleInterval: .zero,
            deletionGranularityProvider: { .graphemeCluster },
            silenceTailDurationMs: 0
        )
        coordinator.beginPushToTalk(customVocabulary: [], pasteboardFallback: false)
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.state != .listening && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await coordinator.endPushToTalkAndWait()
        #expect(coordinator.state == .idle)
        #expect(server.receivedAudioStreamEnd == true)
        #expect(spy.renderedText() == "Testing voice!")
    }

    @Test("F19+F20/T3: RIFF WAVE PCM frames stream through production GeminiLiveClient over MockGeminiLiveServer", .tags(.m0, .tier3))
    func f19_f20_m0_riffWavePCMFramesStreamOverGeminiLiveLoopback() async throws {
        let rawPCM = SyntheticPCMFixture.makeSineFrames(durationMs: 300).reduce(into: Data()) { $0.append($1) }
        let waveData = SyntheticPCMFixture.makeRIFFWaveWithFLLR(pcmData: rawPCM, fllrBytes: 4_044)
        let extracted = try SyntheticPCMFixture.extractPCM(fromWaveData: waveData)
        #expect(extracted.detectedFLLRChunk == true)
        #expect(extracted.pcmData.count == 9_600)

        let server = MockGeminiLiveServer()
        _ = try await server.start()
        defer { server.stop() }

        let client = GeminiLiveClient(endpointURL: server.webSocketURL)
        try await client.connect(apiKey: "DUMMY_F19_F20_KEY", mode: .smart)

        var offset = 0
        while offset < extracted.pcmData.count {
            let end = min(offset + SyntheticPCMFixture.bytesPer100msFrame, extracted.pcmData.count)
            try await client.sendAudioFrame(Data(extracted.pcmData[offset..<end]))
            offset = end
        }
        try await client.sendAudioFrame(SyntheticPCMFixture.makeSilenceBytes(ms: 500))
        try await client.sendAudioStreamEnd()

        var sawActivityEnd = false
        while !sawActivityEnd {
            let events = try await client.receiveEvents()
            if events.contains(where: { if case .activityEnd = $0 { return true }; return false }) {
                sawActivityEnd = true
            }
        }
        await client.close()

        #expect(server.receivedAudioFrameCount == 4)
        #expect(server.receivedAudioStreamEnd == true)
    }

    @Test("F20+F6/T3: UserDictionary 1000-term cap feeds production GeminiLiveClient customVocabulary", .tags(.m4, .tier3))
    func f20_f06_userDictionaryFeeds1000TermCustomVocabularyToGeminiLive() async throws {
        let dict = try UserDictionary(fileURL: nil)
        for i in 0..<1_050 {
            _ = try dict.learnWord("vocabterm\(i)")
        }
        let capped = dict.allWords(limit: 1_000)
        #expect(capped.count == 1_000)

        let server = MockGeminiLiveServer()
        _ = try await server.start()
        defer { server.stop() }

        let client = GeminiLiveClient(endpointURL: server.webSocketURL)
        try await client.connect(
            apiKey: "DUMMY_F20_F06_KEY",
            mode: .smart,
            customVocabulary: dict.allWords()
        )
        await client.close()

        #expect(server.receivedCustomVocabularyCount == 1_000)
    }

    @Test("F20+F21/T3: Production GeminiLiveClient loopback revisions drive TranscriptDiffer through SpyTextInjector", .tags(.m0, .tier3))
    func f20_f21_m0_loopbackGeminiRevisionsDriveTranscriptDifferToSpy() async throws {
        let server = MockGeminiLiveServer(
            scriptedResponse: .init(
                interimTranscripts: ["สวัสดี ครับ", "สวัสดีครับ", "สวัสดีครับ"],
                finalTranscript: "สวัสดีครับ.",
                languageCode: "th"
            )
        )
        _ = try await server.start()
        defer { server.stop() }

        let client = GeminiLiveClient(endpointURL: server.webSocketURL)
        try await client.connect(apiKey: "DUMMY_F20_F21_KEY", mode: .verbatim)
        try await client.sendAudioStreamEnd()

        var differ = TranscriptDiffer()
        let spy = SpyTextInjector()
        var sawFinal = false
        var sawActivityEnd = false
        while !sawActivityEnd {
            let events = try await client.receiveEvents()
            for event in events {
                switch event {
                case .interimTranscript(let text):
                    let edit = differ.update(target: text, isFinal: false)
                    if !edit.isNoOp {
                        try spy.typeDiff(backspaceCount: edit.backspaceCount, appendText: edit.insertText)
                    }
                case .finalTranscript(let text, _):
                    let edit = differ.update(target: text, isFinal: true)
                    if !edit.isNoOp {
                        try spy.typeDiff(backspaceCount: edit.backspaceCount, appendText: edit.insertText)
                    }
                    sawFinal = true
                case .activityEnd:
                    sawActivityEnd = true
                default:
                    break
                }
            }
        }
        await client.close()

        #expect(sawFinal)
        #expect(spy.renderedText() == "สวัสดีครับ.")
        #expect(!spy.operations.contains(.typeDiff(backspaceCount: 0, appendText: "")))
    }

    @Test("F21+F17/T3: PerAppRuleStore pasteboardOnRelease overrides live diff injection on release", .tags(.m4, .tier3))
    func f21_f17_perAppPasteboardFallbackOverridesLiveDiffOnRelease() async throws {
        let server = MockGeminiLiveServer(
            scriptedResponse: .init(
                interimTranscripts: ["สวัสดี ครับ", "สวัสดีครับ"],
                finalTranscript: "สวัสดีครับ",
                languageCode: "th"
            )
        )
        _ = try await server.start()
        defer { server.stop() }

        let workspace = E2EMockWorkspaceObserver(frontmostBundleIdentifier: "com.apple.Terminal")
        let perAppStore = PerAppRuleStore(workspaceObserver: workspace)
        perAppStore.startObserving()
        defer { perAppStore.stopObserving() }

        let pasteSpy = SpyTextInjector()
        let pasteCoordinator = VoiceTypingCoordinator(
            keychainStore: InMemoryKeychainStore(initialValue: "DUMMY_F21_F17_KEY"),
            permissionChecker: E2EMockMicrophonePermissionChecker(),
            audioCapture: E2EMockAudioCaptureEngine(),
            textInjector: pasteSpy,
            endpointURL: server.webSocketURL,
            diffThrottleInterval: .zero,
            deletionGranularityProvider: {
                perAppStore.resolvedDeletionGranularity(for: perAppStore.activeBundleIdentifier)
            },
            silenceTailDurationMs: 0
        )
        pasteCoordinator.beginPushToTalk(
            customVocabulary: [],
            pasteboardFallback: perAppStore.isPasteboardOnReleaseEnabledForActiveApp()
        )
        let d1 = ContinuousClock.now + .seconds(2)
        while pasteCoordinator.state != .listening && ContinuousClock.now < d1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        await pasteCoordinator.endPushToTalkAndWait()
        #expect(pasteSpy.operations == [.pasteText("สวัสดีครับ")])

        perAppStore.simulateApplicationActivation(bundleIdentifier: "com.apple.TextEdit")
        #expect(perAppStore.isPasteboardOnReleaseEnabledForActiveApp() == false)
    }

    @Test("F22+F23/T3: TidalTypeApp linkage smoke verifies SwiftUI, SMAppService, and wake recovery symbols", .tags(.m3, .tier3))
    func f22_f23_settingsOnboardingWiresLaunchAtLoginAndWakeRecovery() throws {
        let out = try ProcessProbe.run(executable: "/usr/bin/nm", arguments: [TestRepoPaths.appBinaryURL.path])
        #expect(out.status == 0)
        let undefined = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        let hasSwiftUI = out.stdout.contains("NSHostingController")
            || out.stdout.contains("NSHostingView")
            || out.stdout.contains("7SwiftUI4View")
        #expect(hasSwiftUI)
        #expect(undefined.contains { $0.contains("SMAppService") })
        #expect(undefined.contains { $0.contains("NSWorkspaceDidWakeNotification") })
        #expect(undefined.contains { $0.contains("CGEventTapEnable") })
    }

    @Test("F23+F9/T3: App and KeyPipeline linkage smoke verify sleep/wake and CGEventTap recovery symbols", .tags(.m2, .m3, .tier3))
    func f23_f09_sleepWakeAndTapTimeoutReenableCGEventTap() throws {
        let appUndefined = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)
        #expect(appUndefined.contains { $0.contains("NSWorkspaceWillSleepNotification") })
        #expect(appUndefined.contains { $0.contains("NSWorkspaceDidWakeNotification") })
        #expect(keySymbols.contains { $0.contains("CGEventTapCreate") })
        #expect(keySymbols.contains { $0.contains("CGEventTapEnable") })
    }

    @Test("F24+F22/T3: TidalTypeApp linkage smoke verifies wordlist UI and user dictionary importer strings", .tags(.m3, .tier3))
    func f24_f22_settingsWordlistUIWiresUserDictImporter() throws {
        let out = try ProcessProbe.run(executable: "/usr/bin/nm", arguments: [TestRepoPaths.appBinaryURL.path])
        #expect(out.status == 0)
        let appLines = out.stdout
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { $0.contains("12TidalTypeApp") }
        let hasWordlistUI = appLines.contains { line in
            let lower = line.lowercased()
            return lower.contains("word") || lower.contains("dict") || lower.contains("import")
        }
        let appStrings = try ProcessProbe.embeddedStrings(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(hasWordlistUI)
        #expect(appStrings.contains("user.en.txt") || appStrings.contains("user.th.txt"))
    }

    @Test("F25+F26/T3: Codesigned bundle and Keychain contract remain clean-room and scrubbed", .tags(.m0, .tier3))
    func f25_f26_m0_codesignedBundleAndKeychainStayCleanRoomAndRedacted() throws {
        let verify = try ProcessProbe.run(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", TestRepoPaths.appBundleURL.path]
        )
        #expect(verify.status == 0)

        let bundledEntries = Set(try FileManager.default.contentsOfDirectory(atPath: TestRepoPaths.appWordlistsDir.path))
        #expect(bundledEntries.contains("words_th.txt"))
        #expect(bundledEntries.contains("words_en.txt"))
        #expect(bundledEntries.contains("LICENSES.md"))
        #expect(!bundledEntries.contains("eng.txt"))
        #expect(!bundledEntries.contains("thai.txt"))

        #expect(KeychainStore.defaultService == "tidaltype.gemini-api-key")
        let fakeSecret = "DUMMY_PAIR_SECRET_987654"
        let scrubbed = SecretScrubber.scrub("x-goog-api-key: \(fakeSecret)", apiKey: fakeSecret)
        #expect(!scrubbed.contains(fakeSecret))
        #expect(scrubbed.contains("[REDACTED]"))
    }
}
