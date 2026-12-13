import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import Testing

@Suite("Tier 1 — F9..F17 KeyPipeline")
struct Tier1KeyPipelineTests {
    // MARK: - F9: CGEventTap Capture & Worker Thread (5 tests)

    @Test("F9/T1: KeyPipelineController wires injected TextInjecting and InputSourceControlling", .tags(.m0, .tier1))
    func f09_m0_keyPipelineControllerInitializesWithInjectedDependencies() throws {
        let spy = SpyTextInjector()
        let mockInput = MockInputSourceController(initialLanguage: .english)
        let controller = KeyPipelineController(injector: spy, inputSourceController: mockInput)

        try controller.injector.replaceWord(backspaceCount: 2, text: "hi")
        #expect(spy.operations == [.replaceWord(backspaceCount: 2, text: "hi")])
        #expect(controller.inputSourceController?.currentLanguage() == .english)
    }

    @Test("F9/T1: KeyPipelineController start and stop complete cleanly", .tags(.m0, .tier1))
    func f09_m0_keyPipelineControllerStartAndStopCompleteWithoutError() throws {
        let controller = KeyPipelineController(injector: StubTextInjector())
        try controller.start()
        controller.stop()
        try controller.start()
        controller.stop()
        #expect(controller.inputSourceController == nil)
    }

    @Test("F9/T1: TidalTypeApp binary links CGEventTapCreate for global event capture", .tags(.m2, .tier1))
    func f09_appBinaryLinksCGEventTapCreateForGlobalCapture() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("CGEventTapCreate") })
    }

    @Test("F9/T1: TidalTypeApp binary links CFRunLoopAddSource and CGEventTapEnable", .tags(.m2, .tier1))
    func f09_appBinaryLinksCFRunLoopAndCGEventTapEnable() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("CFRunLoopAddSource") })
        #expect(symbols.contains { $0.contains("CGEventTapEnable") })
    }

    @Test("F9/T1: KeyPipeline object links CGEventTapCreate or CFRunLoopAddSource for worker capture", .tags(.m2, .tier1))
    func f09_keyPipelineModuleExportsConcreteTapOrWorkerSymbolsBeyondStub() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CGEventTapCreate") || $0.contains("CFRunLoopAddSource") })
    }

    // MARK: - F10: Tagged Synthetic Key Injection (6 tests)

    @Test("F10/T1: KeyPipelineController injector records replace, typeDiff, and paste operations", .tags(.m0, .tier1))
    func f10_m0_keyPipelineControllerForwardsReplaceTypeDiffAndPasteToInjector() throws {
        let spy = SpyTextInjector()
        let controller = KeyPipelineController(injector: spy)

        try controller.injector.replaceWord(backspaceCount: 6, text: "hello")
        try controller.injector.typeDiff(backspaceCount: 2, appendText: "p!")
        try controller.injector.pasteText(" ok")

        #expect(
            spy.operations == [
                .replaceWord(backspaceCount: 6, text: "hello"),
                .typeDiff(backspaceCount: 2, appendText: "p!"),
                .pasteText(" ok"),
            ]
        )
        #expect(spy.renderedText() == "help! ok")
    }

    @Test("F10/T1: StubTextInjector handles TextInjecting calls without throwing", .tags(.m0, .tier1))
    func f10_m0_stubTextInjectorExecutesAllTextInjectingMethodsWithoutThrowing() throws {
        let stub = StubTextInjector()
        try stub.replaceWord(backspaceCount: 3, text: "abc")
        try stub.typeDiff(backspaceCount: 1, appendText: "d")
        try stub.pasteText("hello")

        let controller = KeyPipelineController(injector: stub)
        try controller.injector.replaceWord(backspaceCount: 1, text: "z")
        #expect(controller.injector is StubTextInjector)
    }

    @Test("F10/T1: TidalTypeApp binary links CGEventPost and CGEventSourceSetUserData", .tags(.m2, .tier1))
    func f10_appBinaryLinksCGEventPostAndSourceSetUserDataForTagging() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("CGEventPost") })
        #expect(symbols.contains { $0.contains("CGEventSourceSetUserData") })
    }

    @Test("F10/T1: TidalTypeApp binary links CGEventKeyboardSetUnicodeString", .tags(.m2, .tier1))
    func f10_appBinaryLinksCGEventKeyboardSetUnicodeStringForUnicodeInjection() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("CGEventKeyboardSetUnicodeString") })
    }

    @Test("F10/T1: TidalTypeApp binary links CGEventGetIntegerValueField for tag filtering", .tags(.m2, .tier1))
    func f10_appBinaryLinksCGEventGetIntegerValueFieldForSelfTagFiltering() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("CGEventGetIntegerValueField") })
    }

    @Test("F10/T1: KeyPipelineController default injector replaces M0 StubTextInjector", .tags(.m2, .tier1))
    func f10_controllerDefaultInjectorIsConcreteNotStubWhenM2Lands() {
        let controller = KeyPipelineController()
        #expect(!(controller.injector is StubTextInjector))
    }

    // MARK: - F11: Replacement Recovery State Machine (5 tests)

    @Test("F11/T1: Decider supplies exact original length for Thai replacement backspaces", .tags(.m1, .m2, .tier1))
    func f11_layoutAndDeciderComputeExactBackspaceCountForReplacement() {
        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        for scalar in "สวัสดี".unicodeScalars { thaiFilter.appendScalar(scalar) }
        for scalar in "l;ylfu".unicodeScalars { englishFilter.appendScalar(scalar) }

        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "l;ylfu",
            thaiBuffer: "สวัสดี",
            englishBuffer: "l;ylfu",
            prefixWhitelist: []
        )
        #expect(decision == .switchAndReplace(target: .thai, original: "l;ylfu", replacement: "สวัสดี"))
        if case .switchAndReplace(_, let original, _) = decision {
            #expect(original.count == 6)
        }
    }

    @Test("F11/T1: Decider supplies exact original length for English replacement backspaces", .tags(.m1, .m2, .tier1))
    func f11_layoutAndDeciderComputeExactBackspaceCountForEnglishReplacement() {
        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        for scalar in "้ำสสน".unicodeScalars { thaiFilter.appendScalar(scalar) }
        for scalar in "hello".unicodeScalars { englishFilter.appendScalar(scalar) }

        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .thai,
            rawBuffer: "้ำสสน",
            thaiBuffer: "้ำสสน",
            englishBuffer: "hello",
            prefixWhitelist: []
        )
        #expect(decision == .switchAndReplace(target: .english, original: "้ำสสน", replacement: "hello"))
        if case .switchAndReplace(_, let original, _) = decision {
            // Physical backspace count tracks Unicode scalars / keystrokes (5) rather than
            // Swift Character grapheme clusters (4, because U+0E49 combines with U+0E33).
            #expect(original.unicodeScalars.count == 5)
        }
    }

    @Test("F11/T1: KeyPipeline object wires CorrectionDecider or CGEventPost for replacement", .tags(.m2, .tier1))
    func f11_keyPipelineLibraryContainsReplacementRecoverySymbol() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CorrectionDecider") || $0.contains("CGEventPost") })
    }

    @Test("F11/T1: TidalTypeApp links CGEventSourceCreate for private tagged replacement source", .tags(.m2, .tier1))
    func f11_appBinaryLinksCGEventSourceCreateForPrivateReplacementSource() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("CGEventSourceCreate") })
    }

    @Test("F11/T1: KeyPipeline object wires recovery timeout or tap re-enable symbols", .tags(.m2, .tier1))
    func f11_keyPipelineLibraryExportsRecoveryReplaySymbol() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains {
            $0.contains("CGEventTapEnable") || $0.contains("DispatchWorkItem") || $0.contains("ReplacementRecovery")
        })
    }

    // MARK: - F12: Input Source Switching (TIS) (5 tests)

    @Test("F12/T1: KeyPipelineController supports InputSourceControlling language transitions", .tags(.m0, .tier1))
    func f12_m0_keyPipelineControllerIntegratesInputSourceControllingProtocol() throws {
        let mockInput = MockInputSourceController(
            initialLanguage: .english,
            thaiInstalled: true,
            englishInstalled: true
        )
        let controller = KeyPipelineController(injector: SpyTextInjector(), inputSourceController: mockInput)
        let installed = controller.inputSourceController?.installedRequiredLanguages()
        #expect(installed?.thai == true)
        #expect(installed?.english == true)

        try controller.inputSourceController?.selectLanguage(.thai)
        #expect(controller.inputSourceController?.currentLanguage() == .thai)
        #expect(mockInput.switchHistory == [.thai])
    }

    @Test("F12/T1: TidalTypeApp binary links TISSelectInputSource for layout switching", .tags(.m2, .tier1))
    func f12_appBinaryLinksTISSelectInputSourceForLanguageSwitch() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("TISSelectInputSource") })
    }

    @Test("F12/T1: TidalTypeApp binary links TISCopyCurrentKeyboardInputSource", .tags(.m2, .tier1))
    func f12_appBinaryLinksTISCopyCurrentKeyboardInputSource() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("TISCopyCurrentKeyboardInputSource") })
    }

    @Test("F12/T1: TidalTypeApp binary links TISCreateInputSourceList", .tags(.m2, .tier1))
    func f12_appBinaryLinksTISCreateInputSourceListForInstalledCheck() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("TISCreateInputSourceList") })
    }

    @Test("F12/T1: KeyPipelineController default init attaches system InputSourceControlling", .tags(.m2, .tier1))
    func f12_keyPipelineControllerDefaultInitProvidesSystemInputSourceController() {
        let controller = KeyPipelineController()
        #expect(controller.inputSourceController != nil)
    }

    // MARK: - F13: Word Buffer & Key Classification (5 tests)

    @Test("F13/T1: TrieFilter tracks incremental scalar buffer across backspace and reset", .tags(.m0, .tier1))
    func f13_m0_trieFilterTracksIncrementalScalarBufferWithBackspaceAndReset() {
        let filter = TrieFilter(words: ["hello"])
        for scalar in "hellp".unicodeScalars { filter.appendScalar(scalar) }
        #expect(!filter.isExactMatch)

        filter.removeLast()
        filter.appendScalar("o")
        #expect(filter.isExactMatch)

        filter.reset()
        #expect(!filter.isExactMatch)
    }

    @Test("F13/T1: KeyPipeline object references TrieFilter or LayoutMapper for word buffering", .tags(.m2, .tier1))
    func f13_keyPipelineLibraryContainsWordBufferSymbol() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("TrieFilter") || $0.contains("LayoutMapper") })
    }

    @Test("F13/T1: TidalTypeApp binary links UCKeyTranslate for physical keycode decoding", .tags(.m2, .tier1))
    func f13_appBinaryLinksUCKeyTranslateForPhysicalKeyClassification() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("UCKeyTranslate") })
    }

    @Test("F13/T1: TidalTypeApp binary links TISGetInputSourceProperty for layout data", .tags(.m2, .tier1))
    func f13_appBinaryLinksTISGetInputSourcePropertyForLayoutData() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("TISGetInputSourceProperty") })
    }

    @Test("F13/T1: KeyPipeline object links UCKeyTranslate or CGEventKeyboardGetUnicodeString", .tags(.m2, .tier1))
    func f13_keyPipelineLibraryContainsKeyTranslatorSymbol() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("UCKeyTranslate") || $0.contains("CGEventKeyboardGetUnicodeString") })
    }

    // MARK: - F14: Mode Toggle & Manual Convert Hotkeys (5 tests)

    @Test("F14/T1: CorrectionMode enumerates automatic, manual, and disabled modes", .tags(.m0, .tier1))
    func f14_m0_correctionModeEnumeratesAutomaticManualDisabled() throws {
        #expect(CorrectionMode.allCases == [.automatic, .manual, .disabled])
        let encoded = try JSONEncoder().encode(CorrectionMode.allCases)
        let decoded = try JSONDecoder().decode([CorrectionMode].self, from: encoded)
        #expect(decoded == CorrectionMode.allCases)
    }

    @Test("F14/T1: KeyPipeline object links Carbon hotkey registration or event tap dispatch", .tags(.m2, .tier1))
    func f14_keyPipelineLibraryContainsHotkeyRegistrySymbol() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains {
            $0.contains("RegisterEventHotKey") || $0.contains("InstallEventHandler") || $0.contains("Hotkey") || $0.contains("HotKey")
        })
    }

    @Test("F14/T1: Manual conversion translates QWERTY buffer to valid Thai dictionary word", .tags(.m1, .m2, .tier1))
    func f14_manualConversionDeciderPipelineTranslatesWrongLayoutBuffer() throws {
        let thaiWords = try WordlistLoader.loadDefaultThaiWords()
        let translated = LayoutMapper().translateString("l;ylfu", from: .usQwerty, to: .thaiKedmanee)
        #expect(translated == "สวัสดี")
        let filter = TrieFilter(words: thaiWords)
        for scalar in translated.unicodeScalars { filter.appendScalar(scalar) }
        #expect(filter.isExactMatch)
    }

    @Test("F14/T1: Manual conversion translates Kedmanee buffer to valid English dictionary word", .tags(.m1, .m2, .tier1))
    func f14_manualConversionTranslatesThaiBufferToEnglishWord() throws {
        let englishWords = try WordlistLoader.loadDefaultEnglishWords()
        let translated = LayoutMapper().translateString("้ำสสน", from: .thaiKedmanee, to: .usQwerty)
        #expect(translated == "hello")
        let filter = TrieFilter(words: englishWords)
        for scalar in translated.unicodeScalars { filter.appendScalar(scalar) }
        #expect(filter.isExactMatch)
    }

    @Test("F14/T1: KeyPipelineController supports mode switching beyond M0 stub", .tags(.m2, .tier1))
    func f14_keyPipelineExportsModeToggleOrManualConvertHandlers() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        // Must verify KeyPipeline-owned mode/hotkey wiring, not transitive LayoutKit.CorrectionMode.
        let hasPipelineModeSymbol = symbols.contains {
            $0.contains("11KeyPipeline") && ($0.contains("Mode") || $0.contains("mode") || $0.contains("manualConvert") || $0.contains("ManualConvert"))
        }
        let hasHotkeyOrTapSymbol = symbols.contains {
            $0.contains("RegisterEventHotKey") || $0.contains("CGEventTapCreate")
        }
        #expect(hasPipelineModeSymbol && hasHotkeyOrTapSymbol)
    }

    // MARK: - F15: Selection Conversion (Hotkey + macOS Service) (5 tests)

    @Test("F15/T1: Packaged Info.plist declares Convert Language of Selection NSService", .tags(.m0, .tier1))
    func f15_m0_infoPlistDeclaresConvertSelectionMacOSService() throws {
        let plistData = try Data(contentsOf: TestRepoPaths.appInfoPlistURL)
        let raw = try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)
        let dict = try #require(raw as? [String: Any])
        let services = try #require(dict["NSServices"] as? [[String: Any]])
        let entry = try #require(services.first { ($0["NSMessage"] as? String) == "convertSelection" })

        let menuItem = try #require(entry["NSMenuItem"] as? [String: Any])
        #expect((menuItem["default"] as? String) == "Convert Language of Selection")
        #expect((entry["NSPortName"] as? String) == "TidalType")

        let sendTypes = try #require(entry["NSSendTypes"] as? [String])
        let returnTypes = try #require(entry["NSReturnTypes"] as? [String])
        #expect(sendTypes.contains("public.utf8-plain-text"))
        #expect(returnTypes.contains("public.utf8-plain-text"))
    }

    @Test("F15/T1: Selection translation converts wrong-layout Thai phrase preserving spaces", .tags(.m1, .tier1))
    func f15_selectionPhraseTranslationConvertsMixedThaiPhrase() {
        let translated = LayoutMapper().translateString("l;ylfu ,kd", from: .usQwerty, to: .thaiKedmanee)
        #expect(translated == "สวัสดี มาก")
    }

    @Test("F15/T1: Selection translation converts wrong-layout English phrase preserving spaces", .tags(.m1, .tier1))
    func f15_selectionPhraseTranslationConvertsEnglishPhraseTypedOnKedmanee() {
        let translated = LayoutMapper().translateString("้ำสสน ไนพสก", from: .thaiKedmanee, to: .usQwerty)
        #expect(translated == "hello world")
    }

    @Test("F15/T1: TidalTypeApp binary links Accessibility APIs for selection conversion", .tags(.m2, .m3, .tier1))
    func f15_appBinaryLinksAXUIElementForSelectionReadWrite() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("AXUIElementCopyAttributeValue") || $0.contains("AXUIElementCreateSystemWide") })
    }

    @Test("F15/T1: TidalTypeApp ServiceHandler converts selection via AX or LayoutMapper", .tags(.m2, .m3, .tier1))
    func f15_appBinaryLinksPasteboardSelectionConversionSymbols() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let appSymbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(
            appSymbols.contains { $0.contains("AXUIElementSetAttributeValue") } ||
            keySymbols.contains { $0.contains("AXUIElement") || $0.contains("LayoutMapper") }
        )
    }

    // MARK: - F16: Correction Undo & Notification Actions (5 tests)

    @Test("F16/T1: Unlearning rejected word removes it immediately from active TrieFilter", .tags(.m0, .tier1))
    func f16_m0_unlearnRemovesRejectedWordFromTrieForUndoFlow() {
        let filter = TrieFilter(words: [])
        #expect(filter.learnWord("badautolearn"))
        for scalar in "badautolearn".unicodeScalars { filter.appendScalar(scalar) }
        #expect(filter.isExactMatch)

        #expect(filter.unlearnWord("badautolearn"))
        #expect(!filter.isExactMatch)
    }

    @Test("F16/T1: Bidirectional translation recovers original raw typing for undo", .tags(.m1, .tier1))
    func f16_undoRevertTranslationRecoversOriginalRawInput() {
        let original = LayoutMapper().translateString("สวัสดี", from: .thaiKedmanee, to: .usQwerty)
        #expect(original == "l;ylfu")
    }

    @Test("F16/T1: KeyPipeline object invokes TrieFilter unlearnWord for correction undo", .tags(.m2, .tier1))
    func f16_keyPipelineLibraryContainsCorrectionUndoManagerSymbol() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("unlearnWord") })
    }

    @Test("F16/T1: TidalTypeApp links UserNotifications for undo notification actions", .tags(.m3, .tier1))
    func f16_appBinaryLinksUserNotificationsForUndoAction() throws {
        let out = try ProcessProbe.run(executable: "/usr/bin/otool", arguments: ["-L", TestRepoPaths.appBinaryURL.path])
        #expect(out.status == 0)
        #expect(out.stdout.contains("UserNotifications"))
    }

    @Test("F16/T1: KeyPipeline object wires undo revert and input source restoration", .tags(.m2, .tier1))
    func f16_keyPipelineControllerTracksUndoStateAcrossCorrection() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("Undo") || $0.contains("undo") || $0.contains("TISSelectInputSource") })
    }

    // MARK: - F17: Per-App Rules & Active App Tracking (5 tests)

    @Test("F17/T1: CorrectionMode dictionary encodes cleanly for per-app rule storage", .tags(.m0, .tier1))
    func f17_m0_correctionModeSupportsCodablePersistenceForPerAppRules() throws {
        let rules: [String: CorrectionMode] = [
            "com.apple.Terminal": .disabled,
            "com.microsoft.VSCode": .manual,
            "com.apple.Notes": .automatic,
        ]
        let data = try JSONEncoder().encode(rules)
        let decoded = try JSONDecoder().decode([String: CorrectionMode].self, from: data)
        #expect(decoded == rules)
    }

    @Test("F17/T1: KeyPipeline object tracks active app via NSWorkspace or NSRunningApplication", .tags(.m2, .tier1))
    func f17_keyPipelineLibraryContainsPerAppRuleStoreSymbol() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains {
            $0.contains("NSWorkspace") || $0.contains("NSRunningApplication") || $0.contains("bundleIdentifier")
        })
    }

    @Test("F17/T1: TidalTypeApp links NSWorkspaceDidActivateApplicationNotification", .tags(.m2, .tier1))
    func f17_appBinaryLinksNSWorkspaceDidActivateNotification() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("NSWorkspaceDidActivateApplicationNotification") })
    }

    @Test("F17/T1: KeyPipeline object resolves CorrectionMode rules per active bundle ID", .tags(.m2, .tier1))
    func f17_perAppRuleStoreSymbolsSupportRuleResolution() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CorrectionMode") })
    }

    @Test("F17/T1: KeyPipeline or VoiceKit exports per-app pasteboardOnRelease rule support", .tags(.m2, .m4, .tier1))
    func f17_perAppRuleStoreSymbolsSupportPasteboardOnReleaseOverride() throws {
        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let voiceObj = try #require(TestRepoPaths.objectFileURL(named: "VoiceKit"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: keyObj) + ProcessProbe.allSymbols(inObjectAt: voiceObj)
        #expect(symbols.contains {
            $0.contains("pasteboardOnRelease") || $0.contains("PerAppRule") || $0.contains("NSPasteboard")
        })
    }
}
