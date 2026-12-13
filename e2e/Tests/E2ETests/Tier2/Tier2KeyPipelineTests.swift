import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import Testing

@Suite("Tier 2 — F9..F17 KeyPipeline Boundaries")
struct Tier2KeyPipelineTests {
    private func feed(_ text: String, into filter: TrieFilter, allowError: Bool = true, composible: Bool = false) {
        for scalar in text.unicodeScalars {
            filter.appendScalar(scalar, allowError: allowError, composible: composible)
        }
    }

    // MARK: - F9: CGEventTap Capture & Worker Thread (5 tests)

    @Test("F9/T2: KeyPipelineController stop before start and repeated stop are safe", .tags(.m0, .tier2))
    func f09_t2_m0_controllerStopBeforeStartAndRepeatedStopAreSafe() throws {
        let spy = SpyTextInjector()
        let controller = KeyPipelineController(injector: spy, inputSourceController: MockInputSourceController())
        controller.stop()
        controller.stop()
        try controller.start()
        controller.stop()
        controller.stop()
        #expect(spy.operations.isEmpty)
    }

    @Test("F9/T2: KeyPipelineController initializes cleanly with nil input source and callbacks", .tags(.m0, .tier2))
    func f09_t2_m0_controllerInitializesGracefullyWithNilInputSourceAndCallbacks() {
        let controller = KeyPipelineController(injector: StubTextInjector(), inputSourceController: nil)
        controller.onPushToTalkDown = nil
        controller.onPushToTalkUp = nil
        #expect(controller.inputSourceController == nil)
        #expect(controller.onPushToTalkDown == nil)
        #expect(controller.onPushToTalkUp == nil)
    }

    @Test("F9/T2: KeyPipeline object links CGEventTapCreate, CGEventTapEnable, and CFRunLoopAddSource", .tags(.m2, .tier2))
    func f09_t2_keyPipelineObjectLinksCGEventTapCreateAndEnable() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CGEventTapCreate") })
        #expect(symbols.contains { $0.contains("CGEventTapEnable") })
        #expect(symbols.contains { $0.contains("CFRunLoopAddSource") })
    }

    @Test("F9/T2: KeyPipeline object inspects event source tag via CGEventGetIntegerValueField", .tags(.m2, .tier2))
    func f09_t2_keyPipelineObjectWiresEventSourceTagInspectionInTapCallback() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CGEventGetIntegerValueField") })
    }

    @Test("F9/T2: TidalTypeApp binary links event tap timeout recovery and worker run-loop APIs", .tags(.m2, .tier2))
    func f09_t2_appBinaryLinksEventTapTimeoutRecoveryAndWorkerRunLoop() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("CGEventTapCreate") })
        #expect(symbols.contains { $0.contains("CGEventTapEnable") })
        #expect(symbols.contains { $0.contains("CFRunLoopRun") || $0.contains("CFRunLoopAddSource") })
    }

    // MARK: - F10: Tagged Synthetic Key Injection (5 tests)

    @Test("F10/T2: Injector handles zero backspace count and empty text gracefully", .tags(.m0, .tier2))
    func f10_t2_m0_injectorHandlesZeroBackspaceAndEmptyTextGracefully() throws {
        let spy = SpyTextInjector()
        let controller = KeyPipelineController(injector: spy)
        try controller.injector.replaceWord(backspaceCount: 0, text: "")
        try controller.injector.typeDiff(backspaceCount: 0, appendText: "")
        try controller.injector.pasteText("")
        #expect(spy.renderedText().isEmpty)

        let stub = StubTextInjector()
        try stub.replaceWord(backspaceCount: 0, text: "")
        try stub.typeDiff(backspaceCount: 0, appendText: "")
        try stub.pasteText("")
    }

    @Test("F10/T2: Injector clamps excessive or negative backspace counts without underflow", .tags(.m0, .tier2))
    func f10_t2_m0_injectorExcessiveBackspaceClampsWithoutUnderflow() throws {
        let spy = SpyTextInjector()
        try spy.replaceWord(backspaceCount: 0, text: "hi")
        try spy.replaceWord(backspaceCount: 999, text: "ok")
        #expect(spy.renderedText() == "ok")

        let stub = StubTextInjector()
        try stub.replaceWord(backspaceCount: 999, text: "ok")
        try stub.typeDiff(backspaceCount: -1, appendText: "x")
    }

    @Test("F10/T2: Injector preserves Thai combining marks and zero-width scalars", .tags(.m0, .tier2))
    func f10_t2_m0_injectorPreservesThaiCombiningAndZeroWidthScalars() throws {
        let spy = SpyTextInjector()
        try spy.replaceWord(backspaceCount: 0, text: "น้ำ\u{200B}ดี")
        #expect(spy.renderedText() == "น้ำ\u{200B}ดี")
    }

    @Test("F10/T2: KeyPipeline object links tagged CGEventPost and Unicode string injection APIs", .tags(.m2, .tier2))
    func f10_t2_keyPipelineObjectLinksTaggedCGEventPostAndUnicodeString() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CGEventPost") })
        #expect(symbols.contains { $0.contains("CGEventSourceCreate") })
        #expect(symbols.contains { $0.contains("CGEventSourceSetUserData") })
        #expect(symbols.contains { $0.contains("CGEventKeyboardSetUnicodeString") })
    }

    @Test("F10/T2: KeyPipelineController default injector replaces M0 StubTextInjector", .tags(.m2, .tier2))
    func f10_t2_controllerDefaultInjectorReplacesM0Stub() {
        let controller = KeyPipelineController()
        #expect(!(controller.injector is StubTextInjector))
    }

    // MARK: - F11: Replacement Recovery State Machine (5 tests)

    @Test("F11/T2: Sara Am and tone marks count Unicode scalars rather than grapheme clusters", .tags(.m1, .m2, .tier2))
    func f11_t2_saraAmAndToneMarksCountUnicodeScalarsNotGraphemes() throws {
        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        let raw = "้ำสสน"
        feed(raw, into: thaiFilter)
        feed("hello", into: englishFilter)

        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .thai,
            rawBuffer: raw,
            thaiBuffer: raw,
            englishBuffer: "hello",
            prefixWhitelist: []
        )
        #expect(decision == .switchAndReplace(target: .english, original: raw, replacement: "hello"))
        #expect(raw.count == 4)
        #expect(raw.unicodeScalars.count == 5)

        let spy = SpyTextInjector()
        try spy.typeDiff(backspaceCount: 0, appendText: raw)
        try spy.replaceWord(backspaceCount: raw.unicodeScalars.count, text: "hello")
        #expect(spy.renderedText() == "hello")

        let controller = KeyPipelineController()
        #expect(!(controller.injector is StubTextInjector))
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CorrectionDecider") })
        #expect(symbols.contains { $0.contains("CGEventPost") })
    }

    @Test("F11/T2: Single character and empty buffers produce zero replacements", .tags(.m1, .m2, .tier2))
    func f11_t2_singleCharAndEmptyBufferProduceZeroReplacements() throws {
        let thaiFilter = TrieFilter(words: ["ส", "สวัสดี"])
        let englishFilter = TrieFilter(words: ["a", "hello"])
        let decider = CorrectionDecider()

        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "",
            thaiBuffer: "",
            englishBuffer: "",
            prefixWhitelist: [],
            atWordBoundary: true
        ) == .none)

        feed("ส", into: thaiFilter)
        feed("l", into: englishFilter)
        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "l",
            thaiBuffer: "ส",
            englishBuffer: "l",
            prefixWhitelist: [],
            atWordBoundary: true
        ) == .none)

        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .thai,
            rawBuffer: "ส",
            thaiBuffer: "ส",
            englishBuffer: "l",
            prefixWhitelist: [],
            atWordBoundary: true
        ) == .none)

        let controller = KeyPipelineController()
        #expect(!(controller.injector is StubTextInjector))
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CorrectionDecider") })
        #expect(symbols.contains { $0.contains("CGEventPost") })
    }

    @Test("F11/T2: Mixed Thai and ASCII input suppresses replacement recovery", .tags(.m1, .m2, .tier2))
    func f11_t2_mixedThaiAndAsciiInputSuppressesReplacementRecovery() throws {
        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        let decider = CorrectionDecider()

        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "l;ส",
            thaiBuffer: "สวัสดี",
            englishBuffer: "hello",
            prefixWhitelist: [],
            atWordBoundary: true
        ) == .none)

        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .thai,
            rawBuffer: "สl",
            thaiBuffer: "สวัสดี",
            englishBuffer: "hello",
            prefixWhitelist: [],
            atWordBoundary: true
        ) == .none)

        let controller = KeyPipelineController()
        #expect(!(controller.injector is StubTextInjector))
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CorrectionDecider") })
        #expect(symbols.contains { $0.contains("CGEventPost") })
    }

    @Test("F11/T2: KeyPipeline object wires CorrectionDecider and CGEventPost", .tags(.m2, .tier2))
    func f11_t2_keyPipelineObjectWiresCorrectionDeciderAndCGEventPost() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CorrectionDecider") })
        #expect(symbols.contains { $0.contains("CGEventPost") })
    }

    @Test("F11/T2: KeyPipeline object wires event source creation and tap/field recovery", .tags(.m2, .tier2))
    func f11_t2_keyPipelineObjectWiresTapEnableAndEventSourceForRecovery() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CGEventSourceCreate") })
        #expect(symbols.contains { $0.contains("CGEventTapEnable") || $0.contains("CGEventGetIntegerValueField") })
    }

    // MARK: - F12: Input Source Switching (TIS) (5 tests)

    @Test("F12/T2: Missing required languages are reported without throwing", .tags(.m0, .tier2))
    func f12_t2_m0_missingRequiredLanguagesReportedWithoutThrowing() {
        let mock = MockInputSourceController(initialLanguage: nil, thaiInstalled: false, englishInstalled: false)
        let controller = KeyPipelineController(injector: SpyTextInjector(), inputSourceController: mock)
        let installed = controller.inputSourceController?.installedRequiredLanguages()
        #expect(installed?.thai == false)
        #expect(installed?.english == false)
        #expect(controller.inputSourceController?.currentLanguage() == nil)
    }

    @Test("F12/T2: Partial language installation flags are reported accurately", .tags(.m0, .tier2))
    func f12_t2_m0_partialLanguageInstallationDetectedAccurately() throws {
        let thaiOnly = MockInputSourceController(initialLanguage: .thai, thaiInstalled: true, englishInstalled: false)
        let thaiController = KeyPipelineController(injector: StubTextInjector(), inputSourceController: thaiOnly)
        try thaiController.start()
        let thaiInstalled = try #require(thaiController.inputSourceController?.installedRequiredLanguages())
        #expect(thaiInstalled == (true, false))
        thaiController.stop()

        let englishOnly = MockInputSourceController(initialLanguage: .english, thaiInstalled: false, englishInstalled: true)
        let englishController = KeyPipelineController(injector: StubTextInjector(), inputSourceController: englishOnly)
        try englishController.start()
        let englishInstalled = try #require(englishController.inputSourceController?.installedRequiredLanguages())
        #expect(englishInstalled == (false, true))
        englishController.stop()
    }

    @Test("F12/T2: Redundant and rapid language switch sequence is tracked accurately", .tags(.m0, .tier2))
    func f12_t2_m0_redundantAndRapidLanguageSwitchSequenceTracked() throws {
        let mock = MockInputSourceController(initialLanguage: .english)
        let controller = KeyPipelineController(injector: StubTextInjector(), inputSourceController: mock)
        try controller.start()
        defer { controller.stop() }

        try controller.inputSourceController?.selectLanguage(.english)
        try controller.inputSourceController?.selectLanguage(.thai)
        try controller.inputSourceController?.selectLanguage(.thai)
        try controller.inputSourceController?.selectLanguage(.english)
        #expect(controller.inputSourceController?.currentLanguage() == .english)
        #expect(mock.switchHistory == [.english, .thai, .thai, .english])
    }

    @Test("F12/T2: KeyPipeline object links TIS selection, current source, and list APIs", .tags(.m2, .tier2))
    func f12_t2_keyPipelineObjectLinksTISSelectionAndListAPIs() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("TISSelectInputSource") })
        #expect(symbols.contains { $0.contains("TISCopyCurrentKeyboardInputSource") })
        #expect(symbols.contains { $0.contains("TISCreateInputSourceList") })
    }

    @Test("F12/T2: KeyPipelineController default init attaches concrete InputSourceControlling", .tags(.m2, .tier2))
    func f12_t2_controllerDefaultInitProvidesConcreteInputSourceController() throws {
        let controller = KeyPipelineController()
        let tis = try #require(controller.inputSourceController)
        _ = tis.installedRequiredLanguages()
    }

    // MARK: - F13: Word Buffer & Key Classification (5 tests)

    @Test("F13/T2: Repeated removeLast and reset on empty buffer remain consistent", .tags(.m0, .tier2))
    func f13_t2_m0_repeatedRemoveLastAndResetOnEmptyBufferStayConsistent() {
        let filter = TrieFilter(words: ["hello"])
        for _ in 0..<5 { filter.removeLast() }
        filter.reset()
        #expect(!filter.isExactMatch)

        feed("hello", into: filter)
        #expect(filter.isExactMatch)

        for _ in 0..<10 { filter.removeLast() }
        #expect(!filter.isExactMatch)
        #expect(filter.bestMatch == nil)
    }

    @Test("F13/T2: Whitespace, digits, URLs, flags, and snake_case noise tokens are rejected", .tags(.m1, .m2, .tier2))
    func f13_t2_whitespaceDigitsAndNoiseTokensRejectedByDecider() throws {
        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        let decider = CorrectionDecider()
        let tokens = ["   ", "\t\n", "12345", "192.168.1.1", "v1.2.0", "0xff", "--flag", "foo_bar", "https://a.co"]

        for token in tokens {
            let decision = decider.decide(
                thaiFilter: thaiFilter,
                englishFilter: englishFilter,
                currentLanguage: .english,
                rawBuffer: token,
                thaiBuffer: token,
                englishBuffer: token,
                prefixWhitelist: [],
                atWordBoundary: true
            )
            #expect(decision == .none, "Expected .none for noise token \(token)")
        }

        #expect(!(KeyPipelineController().injector is StubTextInjector))
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CorrectionDecider") })
        #expect(symbols.contains { $0.contains("UCKeyTranslate") })
    }

    @Test("F13/T2: Oversized 200-scalar buffer does not crash or false-switch", .tags(.m1, .m2, .tier2))
    func f13_t2_oversized200ScalarBufferDoesNotCrashOrFalseSwitch() throws {
        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        let longEnglish = String(repeating: "a", count: 200)
        let longThai = String(repeating: "ก", count: 200)
        feed(longEnglish, into: englishFilter)
        feed(longThai, into: thaiFilter)

        let decider = CorrectionDecider()
        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: longEnglish,
            thaiBuffer: longThai,
            englishBuffer: longEnglish,
            prefixWhitelist: []
        ) == .none)

        #expect(!(KeyPipelineController().injector is StubTextInjector))
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CorrectionDecider") })
        #expect(symbols.contains { $0.contains("UCKeyTranslate") })
    }

    @Test("F13/T2: Thai combining marks and zero-width scalars are handled gracefully", .tags(.m1, .m2, .tier2))
    func f13_t2_thaiCombiningMarksAndZeroWidthCharsHandledGracefully() throws {
        let decider = CorrectionDecider()

        let zwThai = TrieFilter(words: ["สวัสดี"])
        let zwEn = TrieFilter(words: ["hello"])
        feed("สวั\u{200B}สดี", into: zwThai)
        feed("l;y\u{200B}lfu", into: zwEn)
        #expect(decider.decide(
            thaiFilter: zwThai,
            englishFilter: zwEn,
            currentLanguage: .thai,
            rawBuffer: "สวั\u{200B}สดี",
            thaiBuffer: "สวั\u{200B}สดี",
            englishBuffer: "l;y\u{200B}lfu",
            prefixWhitelist: []
        ) == .none)

        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        feed("้ำสสน", into: thaiFilter)
        feed("hello", into: englishFilter)
        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .thai,
            rawBuffer: "้ำสสน",
            thaiBuffer: "้ำสสน",
            englishBuffer: "hello",
            prefixWhitelist: []
        ) == .switchAndReplace(target: .english, original: "้ำสสน", replacement: "hello"))

        #expect(!(KeyPipelineController().injector is StubTextInjector))
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CorrectionDecider") })
        #expect(symbols.contains { $0.contains("UCKeyTranslate") })
    }

    @Test("F13/T2: KeyPipeline object links UCKeyTranslate and TISGetInputSourceProperty", .tags(.m2, .tier2))
    func f13_t2_keyPipelineObjectLinksUCKeyTranslateAndTISLayoutProperty() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("UCKeyTranslate") })
        #expect(symbols.contains { $0.contains("TISGetInputSourceProperty") })
    }

    // MARK: - F14: Mode Toggle & Manual Convert Hotkeys (5 tests)

    @Test("F14/T2: CorrectionMode rejects invalid raw values and malformed JSON", .tags(.m0, .tier2))
    func f14_t2_m0_correctionModeRejectsInvalidRawValuesAndMalformedJSON() {
        #expect(CorrectionMode(rawValue: "") == nil)
        #expect(CorrectionMode(rawValue: "auto") == nil)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(CorrectionMode.self, from: Data(#""invalid""#.utf8))
        }
    }

    @Test("F14/T2: Manual translation preserves empty, whitespace, and unmapped scalars", .tags(.m1, .m2, .tier2))
    func f14_t2_manualTranslationHandlesEmptyWhitespaceAndUnmappedScalars() throws {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("", from: .usQwerty, to: .thaiKedmanee).isEmpty)
        #expect(mapper.translateString("   \n\t", from: .usQwerty, to: .thaiKedmanee) == "   \n\t")
        #expect(mapper.translateString("l;ylfu Ω ้ำสสน", from: .usQwerty, to: .thaiKedmanee) == "สวัสดี Ω ้ำสสน")

        #expect(!(KeyPipelineController().injector is StubTextInjector))
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.demangledSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("LayoutMapper") })
        #expect(symbols.contains { $0.contains("CorrectionMode") })
    }

    @Test("F14/T2: Manual translation converts digit and shifted Kedmanee tokens accurately", .tags(.m1, .m2, .tier2))
    func f14_t2_manualTranslationConvertsDigitsAndShiftedKedmaneeTokens() throws {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("F8;bf", from: .usQwerty, to: .thaiKedmanee) == "โควิด")
        #expect(mapper.translateString("8iy[", from: .usQwerty, to: .thaiKedmanee) == "ครับ")
        #expect(mapper.translateString("ZXMW", from: .usQwerty, to: .thaiKedmanee) == "()?\"")

        #expect(!(KeyPipelineController().injector is StubTextInjector))
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.demangledSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("LayoutMapper") })
        #expect(symbols.contains { $0.contains("CorrectionMode") })
    }

    @Test("F14/T2: KeyPipeline object links Carbon hotkey registration and CorrectionMode", .tags(.m2, .tier2))
    func f14_t2_keyPipelineObjectLinksHotkeyRegistrationAndCorrectionMode() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("RegisterEventHotKey") || $0.contains("InstallEventHandler") })
        #expect(symbols.contains { $0.contains("CorrectionMode") })
    }

    @Test("F14/T2: KeyPipeline object wires LayoutMapper with tap or hotkey dispatch", .tags(.m2, .tier2))
    func f14_t2_keyPipelineObjectWiresLayoutMapperForManualConvert() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.demangledSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("LayoutMapper") })
        #expect(symbols.contains { $0.contains("CGEventTapCreate") || $0.contains("RegisterEventHotKey") })
    }

    // MARK: - F15: Selection Conversion (Hotkey + macOS Service) (5 tests)

    @Test("F15/T2: Info.plist declares unique convertSelection service with UTF-8 send/return types", .tags(.m0, .tier2))
    func f15_t2_m0_infoPlistServiceEntryHasUniqueValidPortAndUTF8Types() throws {
        let data = try Data(contentsOf: TestRepoPaths.appInfoPlistURL)
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dict = try #require(raw as? [String: Any])
        let services = try #require(dict["NSServices"] as? [[String: Any]])
        let matches = services.filter { ($0["NSMessage"] as? String) == "convertSelection" }
        #expect(matches.count == 1)

        let entry = try #require(matches.first)
        #expect((entry["NSPortName"] as? String) == "TidalType")
        let sendTypes = try #require(entry["NSSendTypes"] as? [String])
        let returnTypes = try #require(entry["NSReturnTypes"] as? [String])
        #expect(sendTypes.contains("public.utf8-plain-text"))
        #expect(returnTypes.contains("public.utf8-plain-text"))
    }

    @Test("F15/T2: Selection translation handles empty and whitespace-only selections", .tags(.m1, .m2, .tier2))
    func f15_t2_selectionTranslationHandlesEmptyAndWhitespaceOnlySelection() {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("", from: .usQwerty, to: .thaiKedmanee).isEmpty)
        #expect(mapper.translateString("  \t\n  ", from: .thaiKedmanee, to: .usQwerty) == "  \t\n  ")
        #expect(!(KeyPipelineController().injector is StubTextInjector))
    }

    @Test("F15/T2: Selection translation preserves newlines, tabs, and unmapped symbols", .tags(.m1, .m2, .tier2))
    func f15_t2_selectionTranslationPreservesNewlinesTabsAndUnmappedSymbols() {
        let mapper = LayoutMapper()
        let result = mapper.translateString("l;ylfu\n\t;yoouh ©", from: .usQwerty, to: .thaiKedmanee)
        #expect(result == "สวัสดี\n\tวันนี้ ©")
        #expect(!(KeyPipelineController().injector is StubTextInjector))
    }

    @Test("F15/T2: Selection translation leaves existing Thai scalars intact when mapping from QWERTY", .tags(.m1, .m2, .tier2))
    func f15_t2_selectionTranslationLeavesAlreadyThaiScalarsIntactWhenTranslatingFromQwerty() {
        let mapper = LayoutMapper()
        let result = mapper.translateString("สวัสดี l;ylfu", from: .usQwerty, to: .thaiKedmanee)
        #expect(result == "สวัสดี สวัสดี")
        #expect(!(KeyPipelineController().injector is StubTextInjector))
    }

    @Test("F15/T2: App or KeyPipeline links AXUIElement read/write APIs for selection conversion", .tags(.m2, .m3, .tier2))
    func f15_t2_appOrKeyPipelineLinksAXReadWriteAndPasteboardSelectionAPIs() throws {
        let appSymbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)
        let combined = Array(appSymbols) + keySymbols
        #expect(combined.contains { $0.contains("AXUIElementCopyAttributeValue") })
        #expect(combined.contains { $0.contains("AXUIElementSetAttributeValue") })
    }

    // MARK: - F16: Correction Undo & Notification Actions (5 tests)

    @Test("F16/T2: Undo unlearn rejects missing, duplicate, empty, and whitespace words", .tags(.m0, .tier2))
    func f16_t2_m0_undoUnlearnNonExistentDuplicateAndWhitespaceReturnFalse() {
        let filter = TrieFilter(words: [])
        #expect(!filter.unlearnWord("missing"))
        #expect(!filter.unlearnWord(""))
        #expect(!filter.unlearnWord("  "))
        #expect(filter.learnWord("x"))
        #expect(filter.unlearnWord("x"))
        #expect(!filter.unlearnWord("x"))
    }

    @Test("F16/T2: Undo revert recovers raw input with Thai combining marks and shifted keys", .tags(.m1, .m2, .tier2))
    func f16_t2_undoRevertRecoversRawInputWithCombiningAndShiftedKeys() throws {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("้ำสสน", from: .thaiKedmanee, to: .usQwerty) == "hello")
        #expect(mapper.translateString("โควิด", from: .thaiKedmanee, to: .usQwerty) == "F8;bf")
        #expect(mapper.translateString("สวัสดี", from: .thaiKedmanee, to: .usQwerty) == "l;ylfu")

        #expect(!(KeyPipelineController().injector is StubTextInjector))
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("unlearnWord") })
        #expect(symbols.contains { $0.contains("TISSelectInputSource") })
    }

    @Test("F16/T2: Undo unlearn restores original language and prevents re-correction", .tags(.m1, .m2, .tier2))
    func f16_t2_undoUnlearnRestoresOriginalLanguageAndBlocksReCorrection() throws {
        let thaiFilter = TrieFilter(words: [])
        let englishFilter = TrieFilter(words: ["hello"])
        let mockInput = MockInputSourceController(initialLanguage: .english)
        let decider = CorrectionDecider()

        #expect(thaiFilter.learnWord("ทดสอบ"))
        feed("ทดสอบ", into: thaiFilter)
        feed("mflv[", into: englishFilter)

        let beforeUndo = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "mflv[",
            thaiBuffer: "ทดสอบ",
            englishBuffer: "mflv[",
            prefixWhitelist: []
        )
        #expect(beforeUndo == .switchAndReplace(target: .thai, original: "mflv[", replacement: "ทดสอบ"))
        try mockInput.selectLanguage(.thai)

        // Restore original input source and unlearn word.
        try mockInput.selectLanguage(.english)
        #expect(mockInput.currentLanguage() == .english)
        #expect(thaiFilter.unlearnWord("ทดสอบ"))

        let afterUndo = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "mflv[",
            thaiBuffer: "ทดสอบ",
            englishBuffer: "mflv[",
            prefixWhitelist: []
        )
        #expect(afterUndo == .none)

        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("unlearnWord") })
        #expect(symbols.contains { $0.contains("TISSelectInputSource") })
    }

    @Test("F16/T2: KeyPipeline object wires unlearnWord and TISSelectInputSource for undo", .tags(.m2, .tier2))
    func f16_t2_keyPipelineObjectWiresUnlearnWordAndInputSourceRevert() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("unlearnWord") })
        #expect(symbols.contains { $0.contains("TISSelectInputSource") })
    }

    @Test("F16/T2: TidalTypeApp binary links UserNotifications center or action symbols", .tags(.m3, .tier2))
    func f16_t2_appBinaryLinksUserNotificationsCenterForUndoAction() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("UNUserNotificationCenter") || $0.contains("UNNotificationAction") })
    }

    // MARK: - F17: Per-App Rules & Active App Tracking (5 tests)

    @Test("F17/T2: Per-app rule map handles empty JSON, case-sensitive bundle IDs, and default fallback", .tags(.m0, .tier2))
    func f17_t2_m0_perAppRuleMapHandlesEmptyAndCaseSensitiveBundleIDs() throws {
        let empty = try JSONDecoder().decode([String: CorrectionMode].self, from: Data("{}".utf8))
        #expect(empty.isEmpty)
        #expect((empty["com.unknown.app"] ?? .automatic) == .automatic)

        let json = #"{"com.apple.Terminal":"disabled","com.apple.terminal":"manual"}"#
        let decoded = try JSONDecoder().decode([String: CorrectionMode].self, from: Data(json.utf8))
        #expect(decoded.count == 2)
        #expect(decoded["com.apple.Terminal"] == .disabled)
        #expect(decoded["com.apple.terminal"] == .manual)
        #expect((decoded["com.unknown.app"] ?? .automatic) == .automatic)
    }

    @Test("F17/T2: Per-app rule decoding rejects invalid CorrectionMode values gracefully", .tags(.m0, .tier2))
    func f17_t2_m0_perAppRuleDecodingRejectsInvalidCorrectionModeGracefully() {
        let invalidJSON = #"{"com.apple.Notes":"bypass"}"#
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode([String: CorrectionMode].self, from: Data(invalidJSON.utf8))
        }
    }

    @Test("F17/T2: Production PerAppRuleStore and KeyPipelineController suppress auto-injection in disabled/manual apps", .tags(.m1, .m2, .tier2))
    func f17_t2_disabledOrManualPerAppModeSuppressesAutoInjection() throws {
        let workspace = E2EMockWorkspaceObserver(frontmostBundleIdentifier: "com.apple.Terminal")
        let perAppStore = PerAppRuleStore(
            rules: [
                PerAppRule(bundleIdentifier: "com.apple.Terminal", correctionMode: .disabled),
                PerAppRule(bundleIdentifier: "com.apple.Xcode", correctionMode: .manual),
                PerAppRule(bundleIdentifier: "com.apple.Notes", correctionMode: .automatic),
            ],
            workspaceObserver: workspace
        )
        let spy = SpyTextInjector()
        let mockInput = MockInputSourceController(initialLanguage: .english)
        let translator = UCKeyTranslator(
            initialSnapshot: KeyboardLayoutSnapshot(layoutID: .usQwerty, language: .english, unicodeLayoutData: nil)
        )
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: mockInput,
            perAppRuleStore: perAppStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            translator: translator,
            trustChecker: E2EStubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: E2EMockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )
        try controller.start()
        defer { controller.stop() }

        // Terminal (.disabled) suppresses
        try feedSimulatedString("l;ylfu ", from: .usQwerty, into: controller)
        #expect(spy.operations.isEmpty)

        // Xcode (.manual) suppresses automatic switch
        perAppStore.simulateApplicationActivation(bundleIdentifier: "com.apple.Xcode")
        #expect(controller.effectiveCorrectionMode == .manual)
        try feedSimulatedString("l;ylfu ", from: .usQwerty, into: controller)
        #expect(spy.operations.isEmpty)

        // Notes (.automatic) switches and injects
        perAppStore.simulateApplicationActivation(bundleIdentifier: "com.apple.Notes")
        #expect(controller.effectiveCorrectionMode == .automatic)
        try feedSimulatedString("l;ylfu", from: .usQwerty, into: controller)
        #expect(spy.renderedText() == "สวัสดี")
        #expect(mockInput.currentLanguage() == .thai)

        #expect(!(KeyPipelineController().injector is StubTextInjector))
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("CorrectionMode") })
        #expect(symbols.contains {
            $0.contains("PerAppRuleStore")
                || $0.contains("NSWorkspace")
                || $0.contains("NSRunningApplication")
        })
    }

    @Test("F17/T2: KeyPipeline object tracks active app bundle ID and CorrectionMode", .tags(.m2, .tier2))
    func f17_t2_keyPipelineObjectTracksActiveAppBundleIDAndCorrectionMode() throws {
        let objURL = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let symbols = try ProcessProbe.allSymbols(inObjectAt: objURL)
        #expect(symbols.contains { $0.contains("NSWorkspace") || $0.contains("NSRunningApplication") })
        #expect(symbols.contains { $0.contains("bundleIdentifier") })
        #expect(symbols.contains { $0.contains("CorrectionMode") })
    }

    @Test("F17/T2: App or KeyPipeline observes NSWorkspaceDidActivateApplicationNotification", .tags(.m2, .tier2))
    func f17_t2_appOrKeyPipelineObservesWorkspaceActivateNotification() throws {
        let appSymbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)
        let combined = Array(appSymbols) + keySymbols
        #expect(combined.contains { $0.contains("NSWorkspaceDidActivateApplicationNotification") })
    }
}
