import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import Testing
import VoiceKit

@Suite("Tier 4 — Real-World KeyPipeline & VoiceKit Integration Scenarios")
struct Tier4VoiceAndPipelineScenarios {
    @Test("F9+F10+F11+F12+F13/T4: Production KeyPipelineController drives typing correction, TIS sync, and tap linkage", .tags(.m2, .tier4))
    func f09_f10_f11_f12_f13_t4_typingCorrectionLifecycleTapToTISSync() throws {
        let defaultController = KeyPipelineController()
        #expect(!(defaultController.injector is StubTextInjector))
        #expect(defaultController.inputSourceController != nil)

        let spy = SpyTextInjector()
        let mockInput = MockInputSourceController(initialLanguage: .english)
        let workspace = E2EMockWorkspaceObserver(frontmostBundleIdentifier: "com.apple.TextEdit")
        let perAppStore = PerAppRuleStore(workspaceObserver: workspace)
        let translator = UCKeyTranslator(
            initialSnapshot: KeyboardLayoutSnapshot(layoutID: .usQwerty, language: .english, unicodeLayoutData: nil)
        )
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()

        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: mockInput,
            perAppRuleStore: perAppStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            translator: translator,
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: thWords),
            englishFilter: TrieFilter(words: enWords),
            prefixWhitelist: prefixes
        )
        try controller.start()
        defer { controller.stop() }

        try feedSimulatedString("l;ylfu ", from: .usQwerty, into: controller)
        #expect(spy.renderedText() == "สวัสดี")
        #expect(controller.wordBuffer.rawText.isEmpty)
        #expect(mockInput.currentLanguage() == .thai)
        #expect(mockInput.switchHistory == [.thai])

        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CGEventTapCreate") })
        #expect(symbols.contains { $0.contains("CFRunLoopAddSource") })
        #expect(symbols.contains { $0.contains("UCKeyTranslate") })
        #expect(symbols.contains { $0.contains("CGEventSourceSetUserData") })
        #expect(symbols.contains { $0.contains("CGEventGetIntegerValueField") })
        #expect(symbols.contains { $0.contains("CGEventPost") })
        #expect(symbols.contains { $0.contains("TISSelectInputSource") })
        #expect(symbols.contains { $0.contains("CGEventTapEnable") || $0.contains("ReplacementRecovery") })
    }

    @Test("F10+F14+F15+F16+F17/T4: Production KeyPipelineController executes per-app rules, manual convert, AX selection, and undo", .tags(.m2, .tier4))
    func f10_f14_f15_f16_f17_t4_manualConvertSelectionUndoAndPerAppRuleFlow() throws {
        #expect(Set(CorrectionMode.allCases) == [.automatic, .manual, .disabled])

        let spy = SpyTextInjector()
        let mockInput = MockInputSourceController(initialLanguage: .english)
        let workspace = E2EMockWorkspaceObserver(frontmostBundleIdentifier: "com.apple.Terminal")
        let perAppStore = PerAppRuleStore(
            rules: [
                PerAppRule(bundleIdentifier: "com.apple.Terminal", correctionMode: .disabled),
                PerAppRule(bundleIdentifier: "com.apple.TextEdit", correctionMode: .manual),
                PerAppRule(bundleIdentifier: "com.apple.Notes", correctionMode: .automatic),
            ],
            workspaceObserver: workspace
        )
        let axSelector = E2EMockAccessibilitySelector(selectedText: "้ำสสน", writeShouldSucceed: true)
        let selectionConverter = SelectionConverter(
            axClient: axSelector,
            pasteboard: E2EMockPasteboardAccessor(),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false),
            pollInterval: .zero,
            pollTimeout: .zero,
            restoreDelay: .zero
        )
        let thaiUserDict = try UserDictionary(fileURL: nil)
        let thaiFilter = TrieFilter(words: ["สวัสดี", "ครับ"])
        let englishFilter = TrieFilter(words: ["hello"])
        let translator = UCKeyTranslator(
            initialSnapshot: KeyboardLayoutSnapshot(layoutID: .usQwerty, language: .english, unicodeLayoutData: nil)
        )

        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: mockInput,
            perAppRuleStore: perAppStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: selectionConverter,
            translator: translator,
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false),
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            thaiUserDictionary: thaiUserDict
        )
        try controller.start()
        defer { controller.stop() }

        // 1. Terminal (.disabled) suppresses auto-correction
        try feedSimulatedString("l;ylfu ", from: .usQwerty, into: controller)
        #expect(spy.operations.isEmpty)

        // 2. TextEdit (.manual) buffers without auto-switching until manualConvert()
        perAppStore.simulateApplicationActivation(bundleIdentifier: "com.apple.TextEdit")
        #expect(controller.effectiveCorrectionMode == .manual)
        try feedSimulatedString("l;ylfu", from: .usQwerty, into: controller)
        #expect(spy.operations.isEmpty)
        let manual = try controller.manualConvert()
        #expect(manual?.converted == "สวัสดี")
        #expect(spy.renderedText() == "สวัสดี")
        #expect(mockInput.currentLanguage() == .thai)

        // 3. Undo reverts replacement and restores .english
        let undone = try controller.undoLastCorrection()
        #expect(undone?.replacementText == "สวัสดี")
        #expect(spy.renderedText() == "l;ylfu")
        #expect(mockInput.currentLanguage() == .english)

        // 4. Selection conversion converts AX selection when word buffer is empty
        let selectionResult = try controller.manualConvert()
        #expect(selectionResult?.converted == "hello")
        #expect(axSelector.writtenTexts == ["hello"])
        #expect(mockInput.currentLanguage() == .english)

        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)
        let appUndefined = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)

        #expect(keySymbols.contains { $0.contains("RegisterEventHotKey") || $0.contains("InstallEventHandler") })
        #expect(keySymbols.contains { $0.contains("NSWorkspace") || $0.contains("bundleIdentifier") })
        #expect(keySymbols.contains { $0.contains("unlearnWord") })
        #expect(appUndefined.contains { $0.contains("AXUIElementCopyAttributeValue") || $0.contains("AXUIElementSetAttributeValue") })
    }

    @Test("F18+F19+F20+F21+F25/T4: Production KeyPipelineController PTT drives VoiceTypingCoordinator and GeminiLiveClient end-to-end", .tags(.m4, .tier4))
    func f18_f19_f20_f21_f25_t4_pushToTalkVoiceSessionAudioCaptureToLiveInjection() async throws {
        let keychain = InMemoryKeychainStore(initialValue: "DUMMY_T4_PTT_KEY")
        let apiKey = try #require(try keychain.readAPIKey())
        #expect(!SecretScrubber.scrub("key=\(apiKey)", apiKey: apiKey).contains(apiKey))

        let userDict = try UserDictionary(fileURL: nil)
        _ = try userDict.learnWord("TidalType")
        let vocab = userDict.allWords(limit: 1_000)

        let server = MockGeminiLiveServer(
            scriptedResponse: .init(
                interimTranscripts: ["Hello", "Hello TidalType"],
                finalTranscript: "Hello TidalType!",
                languageCode: "en"
            )
        )
        _ = try await server.start()
        defer { server.stop() }

        let spy = SpyTextInjector()
        let audioCapture = E2EMockAudioCaptureEngine(
            initialFrames: SyntheticPCMFixture.makeSineFrames(durationMs: 300)
        )
        let hotkeys = HotkeyRegistry(carbonBackend: nil)
        let perAppStore = PerAppRuleStore(workspaceObserver: E2EMockWorkspaceObserver(frontmostBundleIdentifier: "com.apple.TextEdit"))
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: MockInputSourceController(),
            perAppRuleStore: perAppStore,
            hotkeyRegistry: hotkeys,
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false)
        )
        let coordinator = VoiceTypingCoordinator(
            keychainStore: keychain,
            permissionChecker: E2EMockMicrophonePermissionChecker(),
            audioCapture: audioCapture,
            textInjector: spy,
            endpointURL: server.webSocketURL,
            diffThrottleInterval: .zero,
            deletionGranularityProvider: {
                perAppStore.resolvedDeletionGranularity(for: perAppStore.activeBundleIdentifier)
            },
            silenceTailDurationMs: 500
        )

        controller.onPushToTalkDown = {
            coordinator.beginPushToTalk(
                customVocabulary: vocab,
                pasteboardFallback: perAppStore.isPasteboardOnReleaseEnabledForActiveApp()
            )
        }
        controller.onPushToTalkUp = {
            coordinator.endPushToTalk()
        }

        #expect(hotkeys.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.state != .listening && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coordinator.state == .listening)
        #expect(audioCapture.startCount == 1)

        #expect(hotkeys.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false) == .passThrough)
        let endDeadline = ContinuousClock.now + .seconds(2)
        while coordinator.state != .idle && ContinuousClock.now < endDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(coordinator.state == .idle)
        #expect(server.requestHeaders["x-goog-api-key"] == apiKey)
        #expect(server.receivedCustomVocabularyCount == 1)
        #expect(server.receivedAudioFrameCount >= 3)
        #expect(server.receivedAudioStreamEnd == true)
        #expect(spy.renderedText() == "Hello TidalType!")

        let voiceObj = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let voiceSymbols = try ProcessProbe.allSymbols(inObjectAt: voiceObj)
        let voiceStrings = try ProcessProbe.embeddedStrings(inBinaryAt: voiceObj)
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)

        #expect(voiceSymbols.contains { $0.contains("AVAudioEngine") })
        #expect(voiceSymbols.contains { $0.contains("AVAudioConverter") })
        #expect(voiceSymbols.contains { $0.contains("GeminiLiveClient") })
        #expect(voiceStrings.contains("customVocabulary"))
        #expect(voiceStrings.contains("audioStreamEnd"))
        #expect(keySymbols.contains { $0.contains("CGEventKeyboardSetUnicodeString") })
        #expect(keySymbols.contains { $0.contains("CGEventSourceSetUserData") })
    }

    @Test("F9+F10+F17+F18+F21/T4: Production PerAppRuleStore pasteboard fallback and CGEventTapHook voice-tag non-interference", .tags(.m4, .tier4))
    func f09_f10_f17_f18_f21_t4_voiceInterimRevisionPasteboardFallbackAndTapNonInterference() async throws {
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
        #expect(perAppStore.isPasteboardOnReleaseEnabledForActiveApp() == true)

        let spy = SpyTextInjector()
        let coordinator = VoiceTypingCoordinator(
            keychainStore: InMemoryKeychainStore(initialValue: "DUMMY_T4_PASTE_KEY"),
            permissionChecker: E2EMockMicrophonePermissionChecker(),
            audioCapture: E2EMockAudioCaptureEngine(),
            textInjector: spy,
            endpointURL: server.webSocketURL,
            diffThrottleInterval: .zero,
            deletionGranularityProvider: {
                perAppStore.resolvedDeletionGranularity(for: perAppStore.activeBundleIdentifier)
            },
            silenceTailDurationMs: 0
        )

        coordinator.beginPushToTalk(
            customVocabulary: [],
            pasteboardFallback: perAppStore.isPasteboardOnReleaseEnabledForActiveApp()
        )
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.state != .listening && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await coordinator.endPushToTalkAndWait()

        #expect(coordinator.state == .idle)
        #expect(spy.operations == [.pasteText("สวัสดีครับ")])

        // Verify CGEventTapHook ignores SyntheticEventTag.voiceInjection without altering ReplacementRecoveryCoordinator acks
        let wake = WorkerWakeSignal()
        let recovery = ReplacementRecoveryCoordinator()
        recovery.beginReplacement(expectedAcks: 1, targetLanguage: .thai)
        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: recovery,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false)
        )
        #expect(hook.processTapCGEvent(
            type: .keyDown,
            keyCode: 0,
            flags: [],
            isRepeat: false,
            userData: SyntheticEventTag.voiceInjection
        ) == .passThrough)
        #expect(recovery.isReplacing == true)
        #expect(wake.drainWithoutWaiting().isEmpty)

        let voiceObj = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let voiceSymbols = try ProcessProbe.allSymbols(inObjectAt: voiceObj)
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)

        #expect(voiceSymbols.contains { $0.contains("TextInjecting") })
        #expect(voiceSymbols.contains { $0.contains("pasteboardFallback") })
        #expect(keySymbols.contains { $0.contains("NSPasteboard") || $0.contains("pasteText") })
        #expect((voiceSymbols + keySymbols).contains { $0.contains("pasteboardOnRelease") || $0.contains("PerAppRule") })
        #expect(keySymbols.contains { $0.contains("CGEventKeyboardSetUnicodeString") })
        #expect(keySymbols.contains { $0.contains("CGEventSourceSetUserData") })
        #expect(keySymbols.contains { $0.contains("CGEventGetIntegerValueField") })
    }

    @Test("F11+F12+F13+F16+F20/T4: Production GeminiLiveClient malformed/EOF recovery and CGEventTapHook concurrent buffering", .tags(.m2, .m4, .tier4))
    func f11_f12_f13_f16_f20_t4_concurrentKeystrokeRecoveryAndMalformedWSResilience() async throws {
        // 1. Production GeminiLiveClient handles invalid setup 1007 rejection, malformed JSON, and EOF transport cleanly while scrubbing secret
        let server = MockGeminiLiveServer()
        _ = try await server.start()
        defer { server.stop() }

        let client = GeminiLiveClient(endpointURL: server.webSocketURL)
        try await client.connect(apiKey: "DUMMY_T4_RESILIENCE_KEY", mode: .smart)
        #expect(GeminiLiveClient.parseServerEvents(from: "{malformed-json").isEmpty)

        let rejectedClient = GeminiLiveClient(endpointURL: server.webSocketURL, model: "models/invalid-model")
        do {
            try await rejectedClient.connect(apiKey: "DUMMY_REJECT_KEY", mode: .smart)
            Issue.record("Expected setupRejected(1007) for invalid model")
        } catch let error as GeminiLiveError {
            guard case let .setupRejected(code, _) = error else {
                Issue.record("Expected setupRejected, got \(error)")
                return
            }
            #expect(code == 1007)
            let scrubbed = SecretScrubber.scrub(String(describing: error), apiKey: "DUMMY_REJECT_KEY")
            #expect(!scrubbed.contains("DUMMY_REJECT_KEY"))
        }

        let badTransport = MockGeminiLiveTransport(queuedResponses: [])
        let eofClient = GeminiLiveClient(transportFactory: { _, _ in badTransport })
        do {
            try await eofClient.connect(apiKey: "DUMMY_EOF_KEY")
            Issue.record("Expected setup failure on EOF transport")
        } catch {
            let scrubbed = SecretScrubber.scrub(String(describing: error), apiKey: "DUMMY_EOF_KEY")
            #expect(!scrubbed.contains("DUMMY_EOF_KEY"))
        }
        await client.close()
        await rejectedClient.close()
        await eofClient.close()

        // 2. Production CGEventTapHook + ReplacementRecoveryCoordinator buffers concurrent physical keys during replacement and replays them in order
        let wake = WorkerWakeSignal()
        let recovery = ReplacementRecoveryCoordinator()
        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: recovery,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false)
        )
        recovery.beginReplacement(expectedAcks: 2, targetLanguage: .thai)
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 4, flags: [], isRepeat: false, userData: 0) == .consume)
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 11, flags: [], isRepeat: false, userData: 0) == .consume)
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 51, flags: [], isRepeat: false, userData: SyntheticEventTag.keyReplacement) == .passThrough)
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: SyntheticEventTag.keyReplacement) == .passThrough)
        #expect(!recovery.isReplacing)
        let drained = wake.drainWithoutWaiting()
        let replayedKeyCodes = drained.compactMap { item -> [UInt16]? in
            if case let .replayEvents(events, _) = item {
                return events.map(\.keyCode)
            }
            return nil
        }
        #expect(replayedKeyCodes == [[4, 11]])

        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let voiceObj = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)
        let voiceSymbols = try ProcessProbe.allSymbols(inObjectAt: voiceObj)
        let voiceStrings = try ProcessProbe.embeddedStrings(inBinaryAt: voiceObj)

        #expect(keySymbols.contains { $0.contains("ReplacementRecovery") || $0.contains("CGEventTapEnable") })
        #expect(keySymbols.contains { $0.contains("TISSelectInputSource") })
        #expect(keySymbols.contains { $0.contains("UCKeyTranslate") })
        #expect(keySymbols.contains { $0.contains("unlearnWord") })
        #expect(voiceSymbols.contains { $0.contains("GeminiLiveClient") })
        #expect(voiceStrings.contains("reconnect") || voiceSymbols.contains { $0.lowercased().contains("reconnect") })
    }
}
