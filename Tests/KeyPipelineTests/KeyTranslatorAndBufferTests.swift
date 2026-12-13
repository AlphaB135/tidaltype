import Carbon
import Foundation
import Testing
@testable import KeyPipeline
import LangEngine
import LayoutKit

@Suite("KeyClassification Tests")
struct KeyClassificationTests {
    @Test("Classifies Kedmanee punctuation, digits, whitespace, backspace, editing, control, and shortcuts")
    func classificationRules() {
        let mapper = LayoutMapper()

        // Text keys including Kedmanee ASCII punctuation and digits
        for scalar: Unicode.Scalar in ["l", ";", "[", "-", "/", "'", ".", "9", "8", "0"] {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            let mods: KeyModifiers = kc.isShifted ? [.shift] : []
            let event = RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
            #expect(KeyClassifier.classify(event, translatedScalar: scalar) == .text)
        }

        // Space
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .keyDown, keyCode: 49), translatedScalar: " ") == .space)

        // Other whitespace (Return, Enter, Tab)
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .keyDown, keyCode: 36), translatedScalar: "\r") == .otherWhitespace)
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .keyDown, keyCode: 76), translatedScalar: "\r") == .otherWhitespace)
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .keyDown, keyCode: 48), translatedScalar: "\t") == .otherWhitespace)

        // Backspace
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .keyDown, keyCode: 51)) == .backspace)

        // Editing control keys
        for kc: UInt16 in [115, 116, 117, 119, 121, 123, 124, 125, 126] {
            #expect(KeyClassifier.classify(RawKeyEvent(kind: .keyDown, keyCode: kc)) == .editingControl)
        }

        // Other control (Esc, F1, mouse)
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .keyDown, keyCode: 53)) == .otherControl)
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .keyDown, keyCode: 122)) == .otherControl)
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .leftMouseDown)) == .otherControl)
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .rightMouseDown)) == .otherControl)

        // Shortcut suppressed (Cmd, Ctrl, Opt)
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .keyDown, keyCode: 8, modifiers: [.command]), translatedScalar: "c") == .shortcutSuppressed)
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .keyDown, keyCode: 0, modifiers: [.control]), translatedScalar: "a") == .shortcutSuppressed)
        #expect(KeyClassifier.classify(RawKeyEvent(kind: .keyDown, keyCode: 123, modifiers: [.option])) == .shortcutSuppressed)
    }
}

@Suite("KeyTranslator Tests")
struct KeyTranslatorTests {
    @Test("Translates normal, CapsLock alphaLock, Shift+CapsLock, and Thai-to-English keyCodes")
    func capsLockAndShiftParity() {
        let translator = UCKeyTranslator()
        let mapper = LayoutMapper()

        func translateWord(_ chars: String, modifiers: KeyModifiers = [], lang: Language = .english) -> String {
            var out = String.UnicodeScalarView()
            for scalar in chars.unicodeScalars {
                let lower = Unicode.Scalar(String(scalar).lowercased()) ?? scalar
                let kc = mapper.keyCode(for: lower, in: .usQwerty)!
                var eventMods = modifiers
                if kc.isShifted {
                    eventMods.insert(.shift)
                }
                let translated = translator.translate(keyCode: kc.keyCode, modifiers: eventMods, currentLanguage: lang)!
                out.append(lang == .english ? translated.thaiScalar : translated.englishScalar)
            }
            return String(out)
        }

        // Normal lowercase EN -> TH
        #expect(translateWord("l;ylfu") == "สวัสดี")

        // CapsLock (alphaLock) ON in English: letters produce uppercase raw but invertAlphaShift maps back to unshifted Thai
        #expect(translateWord("l;ylfu", modifiers: [.alphaShift]) == "สวัสดี")

        // Shift + 7 ('&') with CapsLock ON: non-alpha Shift+& must NOT be inverted by alphaLock -> '฿'
        let kc7 = mapper.keyCode(for: "&", in: .usQwerty)!
        let shifted7 = translator.translate(keyCode: kc7.keyCode, modifiers: [.shift, .alphaShift], currentLanguage: .english)!
        #expect(shifted7.rawScalar == "&")
        #expect(shifted7.thaiScalar == "฿")

        // Shift + 'l' with CapsLock ON: raw is 'l', inverted to shifted Thai 'ศ'
        let kcL = mapper.keyCode(for: "l", in: .usQwerty)!
        let shiftCapsL = translator.translate(keyCode: kcL.keyCode, modifiers: [.shift, .alphaShift], currentLanguage: .english)!
        #expect(shiftCapsL.rawScalar == "l")
        #expect(shiftCapsL.thaiScalar == "ศ")

        // Thai -> English physical keyCode mapping (even with alphaLock active)
        let thaiHello = "้ำสสน"
        var enOut = String.UnicodeScalarView()
        for scalar in thaiHello.unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .thaiKedmanee)!
            let mods: KeyModifiers = kc.isShifted ? [.shift, .alphaShift] : [.alphaShift]
            let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: .thai)!
            enOut.append(translated.englishScalar)
        }
        #expect(String(enOut) == "hello")
    }

    @Test("Truncated or invalid UCKeyboardLayout data safely falls back to LayoutMapper")
    func invalidUCDataFallback() {
        let badSnapshot = KeyboardLayoutSnapshot(
            layoutID: .usQwerty,
            language: .english,
            keyboardType: 40,
            unicodeLayoutData: Data([0x01, 0x02, 0x03])
        )
        let translator = UCKeyTranslator(initialSnapshot: badSnapshot)
        let kcL = LayoutMapper().keyCode(for: "l", in: .usQwerty)!
        let result = translator.translate(keyCode: kcL.keyCode, modifiers: [], currentLanguage: .english)
        #expect(result?.rawScalar == "l")
        #expect(result?.thaiScalar == "ส")
    }
}

@Suite("WordBuffer Integration Tests")
struct WordBufferIntegrationTests {
    private static func makeBuffer() throws -> (WordBuffer, UCKeyTranslator) {
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        let thFilter = TrieFilter(words: thWords)
        let enFilter = TrieFilter(words: enWords)
        let buffer = WordBuffer(
            thaiFilter: thFilter,
            englishFilter: enFilter,
            decider: CorrectionDecider(),
            prefixWhitelist: prefixes
        )
        return (buffer, UCKeyTranslator())
    }

    private static func feedASCII(
        _ text: String,
        into buffer: WordBuffer,
        translator: UCKeyTranslator,
        lang: Language = .english,
        mode: CorrectionMode = .automatic
    ) -> WordBufferOutcome {
        let mapper = LayoutMapper()
        var lastOutcome: WordBufferOutcome = .none
        for scalar in text.unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            let mods: KeyModifiers = kc.isShifted ? [.shift] : []
            let event = RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
            let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: lang)
            lastOutcome = buffer.processKeyEvent(event, translated: translated, currentLanguage: lang, correctionMode: mode)
        }
        return lastOutcome
    }

    @Test("Mid-word conversion on l;ylfu and 8iy[ plus Space-boundary conversion on dk")
    func thaiWrongLayoutReplacements() throws {
        let (buffer, translator) = try Self.makeBuffer()

        let midWord = Self.feedASCII("l;ylfu", into: buffer, translator: translator)
        #expect(midWord == .replace(
            targetLanguage: .thai,
            original: "l;ylfu",
            replacement: "สวัสดี",
            trailingText: "",
            backspaceCount: 6,
            atWordBoundary: false
        ))
        #expect(buffer.rawText == "สวัสดี")

        // "dk" (2 scalars < 3) waits for Space -> "กา " (backspaceCount = 3)
        let beforeSpace = Self.feedASCII("dk", into: buffer, translator: translator)
        #expect(beforeSpace == .none)
        let spaceEvent = RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)
        let spaceTranslated = translator.translate(keyCode: KeyClassifier.spaceKeyCode, modifiers: [], currentLanguage: .english)
        let atSpace = buffer.processKeyEvent(spaceEvent, translated: spaceTranslated, currentLanguage: .english, correctionMode: .automatic)
        #expect(atSpace == .replace(
            targetLanguage: .thai,
            original: "dk",
            replacement: "กา",
            trailingText: " ",
            backspaceCount: 3,
            atWordBoundary: true
        ))
        #expect(buffer.rawText == "")

        // "8iy[" -> "ครับ"
        let khrap = Self.feedASCII("8iy[", into: buffer, translator: translator)
        #expect(khrap == .replace(
            targetLanguage: .thai,
            original: "8iy[",
            replacement: "ครับ",
            trailingText: "",
            backspaceCount: 4,
            atWordBoundary: false
        ))

        // Fuzzy adjacent-key typo "l;ylfi" ('i' adjacent to 'u') waits mid-word and corrects at Space boundary -> "สวัสดี "
        let beforeFuzzySpace = Self.feedASCII("l;ylfi", into: buffer, translator: translator)
        #expect(beforeFuzzySpace == .none)
        let fuzzyAtSpace = buffer.processKeyEvent(spaceEvent, translated: spaceTranslated, currentLanguage: .english, correctionMode: .automatic)
        #expect(fuzzyAtSpace == .replace(
            targetLanguage: .thai,
            original: "l;ylfi",
            replacement: "สวัสดี",
            trailingText: " ",
            backspaceCount: 7,
            atWordBoundary: true
        ))
    }

    @Test("Backspace removeLast, prefix whitelist suppression, and control/mouse/Return resets")
    func backspacePrefixAndResets() throws {
        let (buffer, translator) = try Self.makeBuffer()

        // Prefix whitelist: "pre" in English does not switch prematurely mid-word
        let preOutcome = Self.feedASCII("pre", into: buffer, translator: translator)
        #expect(preOutcome == .none)
        #expect(buffer.rawText == "pre")

        // Backspace pops last scalar
        let bs = RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.backspaceKeyCode)
        #expect(buffer.processKeyEvent(bs, translated: nil, currentLanguage: .english, correctionMode: .automatic) == .none)
        #expect(buffer.rawText == "pr")

        // Return resets buffer
        let ret = RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.returnKeyCode)
        #expect(buffer.processKeyEvent(ret, translated: nil, currentLanguage: .english, correctionMode: .automatic) == .none)
        #expect(buffer.rawText == "")

        // Shortcut (Cmd+C) and mouse click reset buffer
        _ = Self.feedASCII("su", into: buffer, translator: translator)
        #expect(buffer.rawText == "su")
        let cmdC = RawKeyEvent(kind: .keyDown, keyCode: 8, modifiers: [.command])
        _ = buffer.processKeyEvent(cmdC, translated: nil, currentLanguage: .english, correctionMode: .automatic)
        #expect(buffer.rawText == "")

        _ = Self.feedASCII("su", into: buffer, translator: translator)
        let click = RawKeyEvent(kind: .leftMouseDown)
        _ = buffer.processKeyEvent(click, translated: nil, currentLanguage: .english, correctionMode: .automatic)
        #expect(buffer.rawText == "")
    }

    @Test("Manual mode suppresses automatic switch until manualConvert is invoked")
    func manualModeBehavior() throws {
        let (buffer, translator) = try Self.makeBuffer()
        let autoOutcome = Self.feedASCII("l;ylfu", into: buffer, translator: translator, mode: .manual)
        #expect(autoOutcome == .none)
        #expect(buffer.rawText == "l;ylfu")

        let manual = buffer.manualConvert(currentLanguage: .english)
        #expect(manual == .replace(
            targetLanguage: .thai,
            original: "l;ylfu",
            replacement: "สวัสดี",
            trailingText: "",
            backspaceCount: 6,
            atWordBoundary: true
        ))
        #expect(buffer.rawText == "")
    }

    @Test("Tier 5 Gap 2: WordBuffer exact matching works when maxInsertDelete == 0 or quota == 0.0")
    func wordBufferExactMatchingWithZeroTypoTolerance() throws {
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        let translator = UCKeyTranslator()
        let mapper = LayoutMapper()

        for config in [EngineConfig(maxInsertDelete: 0), EngineConfig(quota: 0.0)] {
            let buffer = WordBuffer(
                thaiFilter: TrieFilter(words: thWords, config: config),
                englishFilter: TrieFilter(words: enWords, config: config),
                decider: CorrectionDecider(config: config),
                prefixWhitelist: prefixes
            )

            // Thai -> English ("้ำสสน" -> "hello")
            var thToEnLang: Language = .thai
            var thToEnScalars = String.UnicodeScalarView()
            for scalar in "้ำสสน".unicodeScalars {
                let kc = mapper.keyCode(for: scalar, in: .thaiKedmanee)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: thToEnLang)!
                thToEnScalars.append(translated.rawScalar)
                let outcome = buffer.processKeyEvent(
                    RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods),
                    translated: translated,
                    currentLanguage: thToEnLang,
                    correctionMode: .automatic
                )
                if case let .replace(target, _, replacement, trailing, bsCount, _) = outcome {
                    thToEnScalars.removeLast(bsCount)
                    thToEnScalars.append(contentsOf: (replacement + trailing).unicodeScalars)
                    thToEnLang = target
                }
            }
            #expect(String(thToEnScalars) == "hello")
            #expect(thToEnLang == .english)

            // English -> Thai ("l;ylfu" -> "สวัสดี")
            buffer.reset()
            let enToThaiOutcome = Self.feedASCII("l;ylfu", into: buffer, translator: translator, lang: .english, mode: .automatic)
            #expect(enToThaiOutcome == .replace(
                targetLanguage: .thai,
                original: "l;ylfu",
                replacement: "สวัสดี",
                trailingText: "",
                backspaceCount: 6,
                atWordBoundary: false
            ))

            // Fuzzy typo ("l;ylfi") must NOT convert when typo tolerance is zero
            buffer.reset()
            _ = Self.feedASCII("l;ylfi", into: buffer, translator: translator, lang: .english, mode: .automatic)
            let spaceTrans = translator.translate(keyCode: KeyClassifier.spaceKeyCode, modifiers: [], currentLanguage: .english)
            let fuzzySpace = buffer.processKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode),
                translated: spaceTrans,
                currentLanguage: .english,
                correctionMode: .automatic
            )
            #expect(fuzzySpace == .none)
        }
    }

    @Test("Tier 5 Gap 3: Leading '[' maps cleanly to Thai 'บ' for words like บ้าน, บาท, บาง, บอก")
    func leadingLeftBracketMapsToThaiBoBaimai() throws {
        let translator = UCKeyTranslator()
        let mapper = LayoutMapper()
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()

        let cases: [(raw: String, expectedThai: String)] = [
            ("[hko", "บ้าน"),
            ("[km", "บาท"),
            ("[k'", "บาง"),
            ("[vd", "บอก"),
        ]

        // 1. Direct manualConvert on full raw sequence
        for (raw, expectedThai) in cases {
            let buffer = WordBuffer(
                thaiFilter: TrieFilter(words: thWords),
                englishFilter: TrieFilter(words: enWords),
                decider: CorrectionDecider(),
                prefixWhitelist: prefixes
            )
            _ = Self.feedASCII(raw, into: buffer, translator: translator, lang: .english, mode: .manual)
            let outcome = buffer.manualConvert(currentLanguage: .english)
            #expect(outcome == .replace(
                targetLanguage: .thai,
                original: raw,
                replacement: expectedThai,
                trailingText: "",
                backspaceCount: raw.count,
                atWordBoundary: true
            ))
        }

        // 2. Full automatic KeyPipelineController typing renders each target Thai word cleanly
        // (using focused EN words to test "[km"/"[vd" without "km"/"vd" exact-English retention)
        for (raw, expectedThai) in cases {
            let spy = SpyTextInjector()
            let tis = MockInputSourceController(initialLanguage: .english)
            let controller = KeyPipelineController(
                injector: spy,
                inputSourceController: tis,
                perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                selectionConverter: SelectionConverter(
                    axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                    pasteboard: MockPasteboardAccessor(),
                    pollInterval: .zero,
                    pollTimeout: .zero,
                    restoreDelay: .zero
                ),
                trustChecker: StubAccessibilityTrustChecker(trusted: false),
                secureInputChecker: MockSecureInputChecker(isSecure: false),
                thaiFilter: TrieFilter(words: ["บ้าน", "บาท", "บาง", "บอก"]),
                englishFilter: TrieFilter(words: ["hello"]),
                prefixWhitelist: prefixes
            )

            var editor = ""
            for scalar in (raw + " ").unicodeScalars {
                if scalar == " " {
                    editor.append(" ")
                    let outcome = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)
                    )
                    if case let .replace(_, _, replacement, trailing, bsCount, _) = outcome {
                        editor.removeLast(bsCount)
                        editor += replacement + trailing
                    }
                } else {
                    let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                    let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                    let lang = tis.currentLanguage() ?? .english
                    let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: lang)!
                    editor.append(Character(translated.rawScalar))
                    let outcome = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
                    )
                    if case let .replace(_, _, replacement, trailing, bsCount, _) = outcome {
                        editor.removeLast(bsCount)
                        editor += replacement + trailing
                    }
                }
            }
            #expect(editor == expectedThai + " ")
            #expect(tis.currentLanguage() == .thai)
        }

        // 3. With full default wordlists, non-English-colliding leading-'[' Thai words auto-convert cleanly
        for (raw, expectedThai) in [("[hko", "บ้าน"), ("[k'", "บาง"), ("[jvp", "บ่อย"), ("[v'", "บอง")] {
            let spy = SpyTextInjector()
            let tis = MockInputSourceController(initialLanguage: .english)
            let controller = KeyPipelineController(
                injector: spy,
                inputSourceController: tis,
                perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                selectionConverter: SelectionConverter(
                    axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                    pasteboard: MockPasteboardAccessor(),
                    pollInterval: .zero,
                    pollTimeout: .zero,
                    restoreDelay: .zero
                ),
                trustChecker: StubAccessibilityTrustChecker(trusted: false),
                secureInputChecker: MockSecureInputChecker(isSecure: false),
                thaiFilter: TrieFilter(words: thWords),
                englishFilter: TrieFilter(words: enWords),
                prefixWhitelist: prefixes
            )

            var editor = ""
            for scalar in (raw + " ").unicodeScalars {
                if scalar == " " {
                    editor.append(" ")
                    let outcome = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)
                    )
                    if case let .replace(_, _, replacement, trailing, bsCount, _) = outcome {
                        editor.removeLast(bsCount)
                        editor += replacement + trailing
                    }
                } else {
                    let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                    let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                    let lang = tis.currentLanguage() ?? .english
                    let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: lang)!
                    editor.append(Character(translated.rawScalar))
                    let outcome = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
                    )
                    if case let .replace(_, _, replacement, trailing, bsCount, _) = outcome {
                        editor.removeLast(bsCount)
                        editor += replacement + trailing
                    }
                }
            }
            #expect(editor == expectedThai + " ")
            #expect(tis.currentLanguage() == .thai)
        }
    }

    @Test("Tier 5 Gap 4: WordBuffer backspace respects DeletionGranularity.graphemeCluster vs .unicodeScalar on Thai combining marks")
    func wordBufferBackspaceRespectsDeletionGranularity() throws {
        let translator = UCKeyTranslator()
        let mapper = LayoutMapper()

        func feedThai(_ text: String, into buffer: WordBuffer, granularity: DeletionGranularity) {
            for scalar in text.unicodeScalars {
                let kc = mapper.keyCode(for: scalar, in: .thaiKedmanee)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: .thai)
                _ = buffer.processKeyEvent(
                    RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods),
                    translated: translated,
                    currentLanguage: .thai,
                    correctionMode: .manual,
                    deletionGranularity: granularity
                )
            }
        }

        let bs = RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.backspaceKeyCode)

        for cluster in ["้ำ", "สั", "นี้"] {
            let graphemeBuf = try Self.makeBuffer().0
            feedThai(cluster, into: graphemeBuf, granularity: .graphemeCluster)
            _ = graphemeBuf.processKeyEvent(bs, translated: nil, currentLanguage: .thai, correctionMode: .manual, deletionGranularity: .graphemeCluster)
            #expect(graphemeBuf.rawText == "")
            #expect(graphemeBuf.scalarCount == 0)
            #expect(graphemeBuf.thaiText == "")
            #expect(graphemeBuf.englishText == "")

            let scalarBuf = try Self.makeBuffer().0
            feedThai(cluster, into: scalarBuf, granularity: .unicodeScalar)
            _ = scalarBuf.processKeyEvent(bs, translated: nil, currentLanguage: .thai, correctionMode: .manual, deletionGranularity: .unicodeScalar)
            #expect(scalarBuf.scalarCount == cluster.unicodeScalars.count - 1)
        }

        // Thai decomposed Sara Am ("ค\u{0E4D}\u{0E32}" -> 2 grapheme clusters: "ค\u{0E4D}" + "\u{0E32}")
        let saraAmBuf = try Self.makeBuffer().0
        for scalar in "ค\u{0E4D}\u{0E32}".unicodeScalars {
            let enMap = mapper.map(scalar, from: .thaiKedmanee, to: .usQwerty) ?? scalar
            saraAmBuf.append(raw: scalar, thai: scalar, english: enMap)
        }
        #expect(saraAmBuf.thaiFilter.isExactMatch)
        _ = saraAmBuf.processKeyEvent(bs, translated: nil, currentLanguage: .thai, correctionMode: .manual, deletionGranularity: .graphemeCluster)
        #expect(saraAmBuf.rawText == "ค\u{0E4D}")
        _ = saraAmBuf.processKeyEvent(bs, translated: nil, currentLanguage: .thai, correctionMode: .manual, deletionGranularity: .graphemeCluster)
        #expect(saraAmBuf.rawText == "")
        #expect(!saraAmBuf.thaiFilter.isExactMatch)
    }

    @Test("Tier 5 Iter 2 Gap 2: Bracketed Thai phrase restores closing ']' without tryCompose swallowing it as 'ล'")
    func bracketedThaiPhraseRestoresClosingBracketDespiteTryCompose() throws {
        let translator = UCKeyTranslator()
        let mapper = LayoutMapper()
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()

        func simulateTyping(_ input: String) throws -> (editor: String, language: Language) {
            let spy = SpyTextInjector()
            let tis = MockInputSourceController(initialLanguage: .english)
            let controller = KeyPipelineController(
                injector: spy,
                inputSourceController: tis,
                perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                selectionConverter: SelectionConverter(
                    axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                    pasteboard: MockPasteboardAccessor(),
                    pollInterval: .zero,
                    pollTimeout: .zero,
                    restoreDelay: .zero
                ),
                trustChecker: StubAccessibilityTrustChecker(trusted: false),
                secureInputChecker: MockSecureInputChecker(isSecure: false),
                thaiFilter: TrieFilter(words: thWords),
                englishFilter: TrieFilter(words: enWords),
                prefixWhitelist: prefixes
            )

            var editor = ""
            for scalar in input.unicodeScalars {
                if scalar == " " {
                    editor.append(" ")
                    let outcome = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)
                    )
                    if case let .replace(_, _, replacement, trailing, bsCount, _) = outcome {
                        editor.removeLast(bsCount)
                        editor += replacement + trailing
                    }
                } else {
                    let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                    let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                    let lang = tis.currentLanguage() ?? .english
                    let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: lang)!
                    editor.append(Character(translated.rawScalar))
                    let outcome = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
                    )
                    if case let .replace(_, _, replacement, trailing, bsCount, _) = outcome {
                        editor.removeLast(bsCount)
                        editor += replacement + trailing
                    }
                }
            }
            return (editor, tis.currentLanguage() ?? .english)
        }

        let bracketed = try simulateTyping("[4kKkwmp]")
        #expect(bracketed.editor == "[ภาษาไทย]")
        #expect(bracketed.language == .thai)

        let bracketedWithSpace = try simulateTyping("[4kKkwmp] ")
        #expect(bracketedWithSpace.editor == "[ภาษาไทย] ")
        #expect(bracketedWithSpace.language == .thai)

        // Existing Thai words ending in 'ล' ('dk]' -> 'กาล ', 'lkd]' -> 'สากล') still convert cleanly
        let kaan = try simulateTyping("dk] ")
        #expect(kaan.editor == "กาล ")
        #expect(kaan.language == .thai)

        let sakon = try simulateTyping("lkd]")
        #expect(sakon.editor == "สากล")
        #expect(sakon.language == .thai)
    }

    @Test("Tier 5 Iter 3 Gap 3: Thai CapsLock-Latin typing via real UCKeyboardLayout is not lowercased or switched")
    func thaiCapsLockLatinTypingPreservedWithUCKeyboardLayout() throws {
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        let mapper = LayoutMapper()

        func thaiUCKeyboardSnapshot() -> KeyboardLayoutSnapshot? {
            let filter: [CFString: Any] = [
                kTISPropertyInputSourceID: "com.apple.keylayout.Thai" as CFString,
            ]
            if let list = TISCreateInputSourceList(filter as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource],
               let src = list.first,
               let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) {
                let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
                return KeyboardLayoutSnapshot(
                    layoutID: .thaiKedmanee,
                    language: .thai,
                    keyboardType: UInt32(LMGetKbdType()),
                    unicodeLayoutData: data
                )
            }
            return SystemTISBackend().currentKeyboardLayoutSnapshot(language: .thai)
        }

        let snapshot = try #require(thaiUCKeyboardSnapshot())
        #expect(snapshot.unicodeLayoutData != nil)

        for mods: KeyModifiers in [[.alphaShift], [.shift, .alphaShift]] {
            let translator = UCKeyTranslator(initialSnapshot: snapshot)
            let spy = SpyTextInjector()
            let tis = MockInputSourceController(initialLanguage: .thai)
            let controller = KeyPipelineController(
                injector: spy,
                inputSourceController: tis,
                perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                selectionConverter: SelectionConverter(
                    axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                    pasteboard: MockPasteboardAccessor(),
                    pollInterval: .zero,
                    pollTimeout: .zero,
                    restoreDelay: .zero
                ),
                translator: translator,
                trustChecker: StubAccessibilityTrustChecker(trusted: false),
                secureInputChecker: MockSecureInputChecker(isSecure: false),
                thaiFilter: TrieFilter(words: thWords),
                englishFilter: TrieFilter(words: enWords),
                prefixWhitelist: prefixes
            )

            var editor = ""
            var expectedRaw = ""
            for scalar in "hello".unicodeScalars {
                let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                let lang = tis.currentLanguage() ?? .thai
                let translated = try #require(translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: lang))
                expectedRaw.append(Character(translated.rawScalar))
                editor.append(Character(translated.rawScalar))
                let outcome = try controller.processSimulatedKeyEvent(
                    RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
                )
                #expect(outcome == .none)
            }
            editor.append(" ")
            let spaceOutcome = try controller.processSimulatedKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)
            )
            #expect(spaceOutcome == .none)
            #expect(spy.recordedCalls().isEmpty)
            #expect(tis.currentLanguage() == .thai)
            #expect(editor == expectedRaw + " ")
            #expect(expectedRaw.lowercased() == "hello")
        }

        // Also test host SystemTISBackend snapshot directly (whether ABC or Thai is currently selected)
        if let hostThaiSnapshot = SystemTISBackend().currentKeyboardLayoutSnapshot(language: .thai) {
            let translator = UCKeyTranslator(initialSnapshot: hostThaiSnapshot)
            let spy = SpyTextInjector()
            let tis = MockInputSourceController(initialLanguage: .thai)
            let controller = KeyPipelineController(
                injector: spy,
                inputSourceController: tis,
                perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                selectionConverter: SelectionConverter(
                    axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                    pasteboard: MockPasteboardAccessor(),
                    pollInterval: .zero,
                    pollTimeout: .zero,
                    restoreDelay: .zero
                ),
                translator: translator,
                trustChecker: StubAccessibilityTrustChecker(trusted: false),
                secureInputChecker: MockSecureInputChecker(isSecure: false),
                thaiFilter: TrieFilter(words: thWords),
                englishFilter: TrieFilter(words: enWords),
                prefixWhitelist: prefixes
            )
            var editor = ""
            for scalar in "hello".unicodeScalars {
                let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                let translated = try #require(translator.translate(keyCode: kc.keyCode, modifiers: [.alphaShift], currentLanguage: .thai))
                editor.append(Character(translated.rawScalar))
                #expect(try controller.processSimulatedKeyEvent(
                    RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: [.alphaShift])
                ) == .none)
            }
            #expect(try controller.processSimulatedKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)
            ) == .none)
            #expect(spy.recordedCalls().isEmpty)
            #expect(tis.currentLanguage() == .thai)
            #expect(editor.lowercased() == "hello")
        }

        // Regression check: English CapsLock wrong-layout Thai ("L;YLFU" -> "สวัสดี") still converts
        let enSnap = KeyboardLayoutSnapshot(layoutID: .usQwerty, language: .english, keyboardType: UInt32(LMGetKbdType()), unicodeLayoutData: nil)
        let enTranslator = UCKeyTranslator(initialSnapshot: enSnap)
        let enSpy = SpyTextInjector()
        let enTis = MockInputSourceController(initialLanguage: .english)
        let enController = KeyPipelineController(
            injector: enSpy,
            inputSourceController: enTis,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                pasteboard: MockPasteboardAccessor(),
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            translator: enTranslator,
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: thWords),
            englishFilter: TrieFilter(words: enWords),
            prefixWhitelist: prefixes
        )
        for scalar in "l;ylfu".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            _ = try enController.processSimulatedKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: [.alphaShift])
            )
        }
        #expect(enSpy.recordedCalls() == [.replaceWord(backspaceCount: 6, text: "สวัสดี")])
        #expect(enTis.currentLanguage() == .thai)
    }

    @Test("Tier 5 Iter 3 Gap 4: WordBuffer.manualConvert preserves paired delimiters for dictionary and raw-fallback cases")
    func manualConvertPreservesMatchedClosingDelimiters() throws {
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        let mapper = LayoutMapper()

        func runManual(_ input: String, thaiWords: [String]) throws -> String {
            let spy = SpyTextInjector()
            let tis = MockInputSourceController(initialLanguage: .english)
            let controller = KeyPipelineController(
                injector: spy,
                inputSourceController: tis,
                perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                selectionConverter: SelectionConverter(
                    axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                    pasteboard: MockPasteboardAccessor(),
                    pollInterval: .zero,
                    pollTimeout: .zero,
                    restoreDelay: .zero
                ),
                trustChecker: StubAccessibilityTrustChecker(trusted: false),
                secureInputChecker: MockSecureInputChecker(isSecure: false),
                thaiFilter: TrieFilter(words: thaiWords),
                englishFilter: TrieFilter(words: enWords),
                prefixWhitelist: prefixes,
                globalCorrectionMode: .manual
            )

            var editor = ""
            for scalar in input.unicodeScalars {
                let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                let translated = controller.translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: .english)!
                editor.append(Character(translated.rawScalar))
                _ = try controller.processSimulatedKeyEvent(
                    RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
                )
            }
            let result = try controller.manualConvert()
            #expect(result != nil)
            if let call = spy.recordedCalls().last,
               case let .replaceWord(bsCount, text) = call {
                editor.removeLast(bsCount)
                editor += text
            }
            #expect(tis.currentLanguage() == .thai)
            return editor
        }

        // Dictionary-matched paired-delimiter conversions
        let r1 = try runManual("(l;ylfu)", thaiWords: thWords)
        #expect(r1 == "(สวัสดี)")
        let r2 = try runManual("\"l;ylfu\"", thaiWords: thWords)
        #expect(r2 == "\"สวัสดี\"")
        let r3 = try runManual("[4kKkwmp]", thaiWords: thWords)
        #expect(r3 == "[ภาษาไทย]")
        let r4 = try runManual("(l;ylfi)", thaiWords: thWords)
        #expect(r4 == "(สวัสดี)")
        let r5 = try runManual("[l;ylfi]", thaiWords: thWords)
        #expect(r5 == "[สวัสดี]")

        // Raw-fallback paired-delimiter preservation (when dictionary has no match)
        let f1 = try runManual("(l;ylfi)", thaiWords: [])
        #expect(f1 == "(สวัสดร)")
        let f2 = try runManual("[l;ylfi]", thaiWords: [])
        #expect(f2 == "[สวัสดร]")
        let f3 = try runManual("\"l;ylfi\"", thaiWords: [])
        #expect(f3 == "\"สวัสดร\"")
    }
}
