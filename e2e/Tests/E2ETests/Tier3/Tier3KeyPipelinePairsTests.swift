import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import Testing
import VoiceKit

@Suite("Tier 3 — F9..F17 Pairwise KeyPipeline Combinations")
struct Tier3KeyPipelinePairsTests {
    @Test("F9+F10/T3: CGEventTapHook filters self-tagged synthetic events without worker enqueueing", .tags(.m2, .tier3))
    func f09_f10_eventTapFiltersSelfTaggedSyntheticEvents() throws {
        let wake = WorkerWakeSignal()
        let recovery = ReplacementRecoveryCoordinator()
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
            userData: SyntheticEventTag.keyReplacement
        ) == .passThrough)
        #expect(hook.processTapCGEvent(
            type: .keyDown,
            keyCode: 0,
            flags: [],
            isRepeat: false,
            userData: SyntheticEventTag.voiceInjection
        ) == .passThrough)
        #expect(wake.drainWithoutWaiting().isEmpty)

        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CGEventTapCreate") })
        #expect(symbols.contains { $0.contains("CGEventSourceSetUserData") })
        #expect(symbols.contains { $0.contains("CGEventGetIntegerValueField") })
    }

    @Test("F9+F11/T3: CGEventTapHook buffers physical keys during replacement and replays upon acks", .tags(.m2, .tier3))
    func f09_f11_eventTapBuffersConcurrentKeysDuringReplacementRecovery() throws {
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
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 51, flags: [], isRepeat: false, userData: SyntheticEventTag.keyReplacement) == .passThrough)
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: SyntheticEventTag.keyReplacement) == .passThrough)
        #expect(!recovery.isReplacing)
        let drained = wake.drainWithoutWaiting()
        #expect(drained.contains(where: {
            if case let .replayEvents(events, _) = $0 { return events.map(\.keyCode) == [4] }
            return false
        }))

        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CGEventTapCreate") || $0.contains("CFRunLoopAddSource") })
        #expect(symbols.contains { $0.contains("CGEventPost") })
        #expect(symbols.contains { $0.contains("CGEventTapEnable") || $0.contains("ReplacementRecovery") })
    }

    @Test("F9+F12/T3: KeyPipelineController coordinates input source switching across simulated typing", .tags(.m2, .tier3))
    func f09_f12_eventTapCoordinatesMainThreadTISSwitchFiltering() throws {
        let spy = SpyTextInjector()
        let mockInput = MockInputSourceController(initialLanguage: .english)
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: mockInput,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: E2EMockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            translator: UCKeyTranslator(
                initialSnapshot: KeyboardLayoutSnapshot(layoutID: .usQwerty, language: .english, unicodeLayoutData: nil)
            ),
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )
        try controller.start()
        defer { controller.stop() }
        try feedSimulatedString("l;ylfu", from: .usQwerty, into: controller)
        #expect(mockInput.currentLanguage() == .thai)
        #expect(spy.renderedText() == "สวัสดี")

        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CGEventTapCreate") })
        #expect(symbols.contains { $0.contains("TISSelectInputSource") })
    }

    @Test("F10+F21/T3: VoiceTypingCoordinator injects tagged Unicode diffs via TextInjecting without self-reprocessing", .tags(.m2, .m4, .tier3))
    func f10_f21_voiceDiffInjectionUsesTaggedUnicodeEvents() async throws {
        let server = MockGeminiLiveServer(
            scriptedResponse: .init(
                interimTranscripts: ["สวัสดี ครับ", "สวัสดีครับ"],
                finalTranscript: "สวัสดีครับ",
                languageCode: "th"
            )
        )
        _ = try await server.start()
        defer { server.stop() }

        let spy = SpyTextInjector()
        let coordinator = VoiceTypingCoordinator(
            keychainStore: InMemoryKeychainStore(initialValue: "DUMMY_F10_F21_KEY"),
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
        #expect(spy.renderedText() == "สวัสดีครับ")
        #expect(SyntheticEventTag.isTidalTypeEvent(SyntheticEventTag.voiceInjection))

        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let voiceObj = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)
        let voiceSymbols = try ProcessProbe.allSymbols(inObjectAt: voiceObj)
        #expect(keySymbols.contains { $0.contains("CGEventKeyboardSetUnicodeString") })
        #expect(keySymbols.contains { $0.contains("CGEventSourceSetUserData") })
        #expect(voiceSymbols.contains { $0.contains("TextInjecting") })
        #expect(keySymbols.contains { $0.contains("typeDiff") })
    }

    @Test("F11+F13/T3: KeyPipelineController WordBuffer scalar count drives exact replacement backspaces", .tags(.m2, .tier3))
    func f11_f13_wordBufferScalarCountDrivesReplacementBackspaces() throws {
        let spy = SpyTextInjector()
        let mockInput = MockInputSourceController(initialLanguage: .thai)
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: mockInput,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: E2EMockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            translator: UCKeyTranslator(
                initialSnapshot: KeyboardLayoutSnapshot(layoutID: .thaiKedmanee, language: .thai, unicodeLayoutData: nil)
            ),
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )
        try controller.start()
        defer { controller.stop() }
        try feedSimulatedString("hello", from: .usQwerty, into: controller)
        #expect(spy.operations == [.replaceWord(backspaceCount: 5, text: "hello")])
        #expect(mockInput.currentLanguage() == .english)

        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("UCKeyTranslate") })
        #expect(symbols.contains { $0.contains("CGEventPost") })
    }

    @Test("F12+F16/T3: CorrectionUndoManager reverts replacement text and restores TIS input source", .tags(.m2, .tier3))
    func f12_f16_undoRevertsBothTextAndInputSourceState() throws {
        let spy = SpyTextInjector()
        let mockInput = MockInputSourceController(initialLanguage: .english)
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: mockInput,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: E2EMockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            translator: UCKeyTranslator(
                initialSnapshot: KeyboardLayoutSnapshot(layoutID: .usQwerty, language: .english, unicodeLayoutData: nil)
            ),
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )
        try controller.start()
        defer { controller.stop() }

        try feedSimulatedString("l;ylfu", from: .usQwerty, into: controller)
        #expect(mockInput.currentLanguage() == .thai)
        let undone = try controller.undoLastCorrection()
        #expect(undone?.originalRawText == "l;ylfu")
        #expect(mockInput.currentLanguage() == .english)
        #expect(spy.renderedText() == "l;ylfu")

        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("TISSelectInputSource") })
        #expect(symbols.contains { $0.contains("unlearnWord") })
    }

    @Test("F13+F14/T3: KeyPipelineController manualConvert acts on uncommitted WordBuffer in manual mode", .tags(.m2, .tier3))
    func f13_f14_manualConvertHotkeyActsOnBufferedKeystrokes() throws {
        let spy = SpyTextInjector()
        let mockInput = MockInputSourceController(initialLanguage: .english)
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: mockInput,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: E2EMockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            translator: UCKeyTranslator(
                initialSnapshot: KeyboardLayoutSnapshot(layoutID: .usQwerty, language: .english, unicodeLayoutData: nil)
            ),
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["ครับ"]),
            englishFilter: TrieFilter(words: ["hello"]),
            globalCorrectionMode: .manual
        )
        try controller.start()
        defer { controller.stop() }

        try feedSimulatedString("8iy[", from: .usQwerty, into: controller)
        #expect(controller.wordBuffer.rawText == "8iy[")
        #expect(spy.operations.isEmpty)

        let res = try controller.manualConvert()
        #expect(res?.converted == "ครับ")
        #expect(spy.renderedText() == "ครับ")
        #expect(mockInput.currentLanguage() == .thai)
    }

    @Test("F14+F17/T3: PerAppRuleStore overrides global mode toggle per active bundle ID", .tags(.m2, .tier3))
    func f14_f17_perAppRuleOverridesModeTogglePerBundleID() throws {
        let workspace = E2EMockWorkspaceObserver(frontmostBundleIdentifier: "com.apple.Terminal")
        let perAppStore = PerAppRuleStore(
            rules: [PerAppRule(bundleIdentifier: "com.apple.Terminal", correctionMode: .disabled)],
            workspaceObserver: workspace
        )
        let controller = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: MockInputSourceController(),
            perAppRuleStore: perAppStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false)
        )
        try controller.start()
        defer { controller.stop() }

        #expect(controller.cycleCorrectionMode() == .manual)
        #expect(controller.effectiveCorrectionMode == .disabled)
        perAppStore.simulateApplicationActivation(bundleIdentifier: "com.apple.TextEdit")
        #expect(controller.effectiveCorrectionMode == .manual)
    }

    @Test("F15+F17/T3: SelectionConverter operates via AX with PerAppRuleStore active", .tags(.m2, .m3, .tier3))
    func f15_f17_selectionConversionWorksWithPerAppRulesActive() throws {
        let workspace = E2EMockWorkspaceObserver(frontmostBundleIdentifier: "com.apple.TextEdit")
        let perAppStore = PerAppRuleStore(
            rules: [PerAppRule(bundleIdentifier: "com.apple.TextEdit", correctionMode: .manual)],
            workspaceObserver: workspace
        )
        let ax = E2EMockAccessibilitySelector(selectedText: "l;ylfu", writeShouldSucceed: true)
        let converter = SelectionConverter(
            axClient: ax,
            pasteboard: E2EMockPasteboardAccessor(),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false),
            pollInterval: .zero,
            pollTimeout: .zero,
            restoreDelay: .zero
        )
        let mockInput = MockInputSourceController(initialLanguage: .english)
        let controller = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: mockInput,
            perAppRuleStore: perAppStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: converter,
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false)
        )
        let res = try controller.manualConvert()
        #expect(res?.converted == "สวัสดี")
        #expect(ax.writtenTexts == ["สวัสดี"])
        #expect(mockInput.currentLanguage() == .thai)

        let appSymbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(appSymbols.contains { $0.contains("AXUIElementCopyAttributeValue") || $0.contains("AXUIElementSetAttributeValue") })
    }

    @Test("F16+F6/T3: KeyPipelineController undo unlearns staged word and blocks repeat auto-switch", .tags(.m2, .tier3))
    func f16_f06_undoTriggersUnlearnAndBlocksRepeatAutoSwitch() throws {
        let spy = SpyTextInjector()
        let mockInput = MockInputSourceController(initialLanguage: .english)
        let thaiUserDict = try UserDictionary(fileURL: nil)
        try thaiUserDict.learnWord("ไทดัล")
        let thaiFilter = TrieFilter(words: ["สวัสดี"], userWords: thaiUserDict.allWords())
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: mockInput,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: E2EMockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            translator: UCKeyTranslator(
                initialSnapshot: KeyboardLayoutSnapshot(layoutID: .usQwerty, language: .english, unicodeLayoutData: nil)
            ),
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false),
            thaiFilter: thaiFilter,
            englishFilter: TrieFilter(words: ["hello"]),
            thaiUserDictionary: thaiUserDict
        )
        try controller.start()
        defer { controller.stop() }

        try feedSimulatedString("l;ylfu", from: .usQwerty, into: controller)
        #expect(spy.renderedText() == "สวัสดี")
        _ = try controller.undoLastCorrection()

        // Base word "สวัสดี" is now suppressed in thaiFilter, so re-typing "l;ylfu" will NOT auto-switch again
        spy.reset()
        try feedSimulatedString("l;ylfu ", from: .usQwerty, into: controller)
        #expect(spy.operations.isEmpty)
    }
}
