import Foundation
import LangEngine
import LayoutKit
import Testing
import VoiceKit

@Suite("Tier 4 — Real-World Typing, Dictionary & Voice Loopback Scenarios")
struct Tier4TypingAndDictionaryScenarios {
    private func feed(
        _ text: String,
        into filter: TrieFilter,
        allowError: Bool = true,
        composible: Bool = false
    ) {
        for scalar in text.unicodeScalars {
            filter.appendScalar(scalar, allowError: allowError, composible: composible)
        }
    }

    @Test("F1+F3+F5+F7/T4: Bilingual developer paragraph typing switches wrong-layout tokens while preserving code and noise", .tags(.m1, .tier4))
    func f01_f03_f05_f07_t4_bilingualParagraphTypingWithRealWordlists() throws {
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        let thLexicon = CompiledLexicon(words: thWords)
        let enLexicon = CompiledLexicon(words: enWords)

        let thaiFilter = TrieFilter(lexicon: thLexicon, distanceProvider: KeyboardDistanceModel(layout: .thaiKedmanee))
        let englishFilter = TrieFilter(lexicon: enLexicon, distanceProvider: KeyboardDistanceModel(layout: .usQwerty))
        let mapper = LayoutMapper()
        let decider = CorrectionDecider()

        func evaluate(raw: String, currentLanguage: Language, atWordBoundary: Bool) -> CorrectionDecision {
            thaiFilter.reset()
            englishFilter.reset()
            let thaiBuf = currentLanguage == .thai
                ? raw
                : mapper.translateString(raw, from: .usQwerty, to: .thaiKedmanee)
            let enBuf = currentLanguage == .english
                ? raw
                : mapper.translateString(raw, from: .thaiKedmanee, to: .usQwerty)
            feed(thaiBuf, into: thaiFilter, allowError: true, composible: true)
            feed(enBuf, into: englishFilter, allowError: true, composible: false)
            return decider.decide(
                thaiFilter: thaiFilter,
                englishFilter: englishFilter,
                currentLanguage: currentLanguage,
                rawBuffer: raw,
                thaiBuffer: thaiBuf,
                englishBuffer: enBuf,
                prefixWhitelist: prefixes,
                atWordBoundary: atWordBoundary
            )
        }

        // English mode: wrong-layout Thai tokens auto-switch; legitimate English, URLs, acronyms, paths, semver stay .none.
        #expect(evaluate(raw: "l;ylfu", currentLanguage: .english, atWordBoundary: true) == .switchAndReplace(target: .thai, original: "l;ylfu", replacement: "สวัสดี"))
        #expect(evaluate(raw: ";yoouh", currentLanguage: .english, atWordBoundary: true) == .switchAndReplace(target: .thai, original: ";yoouh", replacement: "วันนี้"))
        #expect(evaluate(raw: "gvdlki", currentLanguage: .english, atWordBoundary: true) == .switchAndReplace(target: .thai, original: "gvdlki", replacement: "เอกสาร"))

        #expect(evaluate(raw: "report", currentLanguage: .english, atWordBoundary: true) == .none)
        #expect(evaluate(raw: "https://api.tidaltype.dev/v1", currentLanguage: .english, atWordBoundary: true) == .none)
        #expect(evaluate(raw: "API", currentLanguage: .english, atWordBoundary: true) == .none)
        #expect(evaluate(raw: "Sources/LangEngine/LangEngine.swift", currentLanguage: .english, atWordBoundary: true) == .none)
        #expect(evaluate(raw: "v1.2.0", currentLanguage: .english, atWordBoundary: true) == .none)

        // Prefix whitelist suppresses mid-word switch on "pre".
        #expect(evaluate(raw: "pre", currentLanguage: .english, atWordBoundary: false) == .none)

        // Thai mode: wrong-layout exact English and 1-keystroke adjacent typo switch to English; valid Thai stays .none.
        #expect(evaluate(raw: "พำยนพะ", currentLanguage: .thai, atWordBoundary: true) == .switchAndReplace(target: .english, original: "พำยนพะ", replacement: "report"))
        #expect(evaluate(raw: "ฟยยสพ", currentLanguage: .thai, atWordBoundary: true) == .switchAndReplace(target: .english, original: "ฟยยสพ", replacement: "apple"))
        #expect(evaluate(raw: "สวัสดี", currentLanguage: .thai, atWordBoundary: true) == .none)
    }

    @Test("F1+F2+F4+F7+F8/T4: Quoted Thai compound typing with backspace recovery and multi-layout round-trip", .tags(.m1, .tier4))
    func f01_f02_f04_f07_f08_t4_quotedThaiCompoundTypingWithBackspaceAndMultiLayout() throws {
        let rawQuoted = "Zl;ylfu8iy["
        let mapper = LayoutMapper()
        let translated = mapper.translateString(rawQuoted, from: .usQwerty, to: .thaiKedmanee)
        #expect(translated == "(สวัสดีครับ")

        let thaiFilter = TrieFilter(words: ["สวัสดี", "ครับ", "บ้าน", "ดี"])
        let englishFilter = TrieFilter(words: ["hello", "world"])

        feed(translated, into: thaiFilter, allowError: true, composible: true)
        #expect(thaiFilter.isExactMatch)
        #expect(thaiFilter.bestMatch == "สวัสดีครับ")
        #expect(thaiFilter.bestDistance == 0.0)

        thaiFilter.removeLast()
        #expect(!thaiFilter.isExactMatch)

        thaiFilter.appendScalar("บ", allowError: true, composible: true)
        #expect(thaiFilter.isExactMatch)
        #expect(thaiFilter.bestMatch == "สวัสดีครับ")
        #expect(thaiFilter.bestDistance == 0.0)

        feed(rawQuoted, into: englishFilter, allowError: true, composible: false)
        let quotedDecision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: rawQuoted,
            thaiBuffer: translated,
            englishBuffer: rawQuoted,
            prefixWhitelist: [],
            atWordBoundary: true
        )
        #expect(quotedDecision == .switchAndReplace(target: .thai, original: rawQuoted, replacement: "(สวัสดีครับ"))

        thaiFilter.reset()
        englishFilter.reset()
        let houseRaw = "[hkofu"
        let houseThai = mapper.translateString(houseRaw, from: .usQwerty, to: .thaiKedmanee)
        #expect(houseThai == "บ้านดี")
        feed(houseThai, into: thaiFilter, allowError: true, composible: true)
        feed(houseRaw, into: englishFilter, allowError: true, composible: false)
        let houseDecision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: houseRaw,
            thaiBuffer: houseThai,
            englishBuffer: houseRaw,
            prefixWhitelist: [],
            atWordBoundary: true
        )
        #expect(houseDecision == .switchAndReplace(target: .thai, original: houseRaw, replacement: "บ้านดี"))

        // Multi-layout data model and adjacency verification across all four built-in layouts.
        for layout in KeyboardLayoutID.allCases {
            let model = KeyboardDistanceModel(layout: layout)
            let slot = try #require(mapper.keyCode(for: "a", in: .usQwerty))
            let mappedScalar = try #require(mapper.scalar(forKeyCode: slot.keyCode, isShifted: false, in: layout))
            #expect(model.distance(from: mappedScalar, to: mappedScalar) == 0.0)
            let pos = try #require(mapper.keyPosition(for: mappedScalar, in: layout))
            #expect(pos.row >= 0 && pos.column >= 0)
        }
    }

    @Test("F1+F6+F7+F24/T4: User dictionary import, staged commit, hashtag persistence, and undo-driven unlearn workflow", .tags(.m1, .tier4))
    func f01_f06_f07_f24_t4_userDictionaryLearnStageHashtagUnlearnAndImportWorkflow() throws {
        try TempWorkspace.withDirectory(prefix: "tidaltype-t4-dict-workflow") { workspace in
            let sourceEn = try workspace.writeFile(
                relativePath: "source/user.en.txt",
                content: "# user dict\nkubernetes\n"
            )
            let sourceTh = try workspace.writeFile(
                relativePath: "source/user.th.txt",
                content: "ไทดัลไทป์\n"
            )
            let sourceEnBefore = try Data(contentsOf: sourceEn)
            let sourceThBefore = try Data(contentsOf: sourceTh)

            let importedEn = try WordlistLoader.loadLines(from: sourceEn)
            let importedTh = try WordlistLoader.loadLines(from: sourceTh)
            #expect(importedEn == ["kubernetes"])
            #expect(importedTh == ["ไทดัลไทป์"])

            let appEnURL = workspace.directoryURL.appendingPathComponent("app/user.en.txt")
            let appThURL = workspace.directoryURL.appendingPathComponent("app/user.th.txt")
            let appEnDict = try UserDictionary(fileURL: appEnURL)
            let appThDict = try UserDictionary(fileURL: appThURL)
            for w in importedEn { _ = try appEnDict.learnWord(w) }
            for w in importedTh { _ = try appThDict.learnWord(w) }

            #expect(try appEnDict.learnWord("#tidaltype"))
            let stagedToken = appEnDict.stageLearning("kubeflow")
            #expect(try appEnDict.commitLearning(stagedToken))
            let discardedToken = appEnDict.stageLearning("tempjargon")
            appEnDict.discardStagedLearning(discardedToken)
            #expect(!appEnDict.contains("tempjargon"))

            let mapper = LayoutMapper()
            let thaiFilter = TrieFilter(words: ["สวัสดี"], userWords: appThDict.allWords())
            let enFilter = TrieFilter(words: ["hello"], userWords: appEnDict.allWords())
            let decider = CorrectionDecider()

            let rawKube = "าีิำพืำะำห"
            let enKube = mapper.translateString(rawKube, from: .thaiKedmanee, to: .usQwerty)
            #expect(enKube == "kubernetes")
            feed(rawKube, into: thaiFilter, allowError: true, composible: true)
            feed(enKube, into: enFilter, allowError: true, composible: false)
            #expect(decider.decide(
                thaiFilter: thaiFilter,
                englishFilter: enFilter,
                currentLanguage: .thai,
                rawBuffer: rawKube,
                thaiBuffer: rawKube,
                englishBuffer: enKube,
                prefixWhitelist: [],
                atWordBoundary: true
            ) == .switchAndReplace(target: .english, original: rawKube, replacement: "kubernetes"))

            // Simulate user undo triggering unlearnWord and persisting across reload.
            #expect(try appEnDict.unlearnWord("kubernetes"))
            #expect(enFilter.unlearnWord("kubernetes"))

            let reloadedEn = try UserDictionary(fileURL: appEnURL)
            #expect(reloadedEn.allWords() == ["#tidaltype", "kubeflow"])
            #expect(!reloadedEn.contains("kubernetes"))

            thaiFilter.reset()
            enFilter.reset()
            feed(rawKube, into: thaiFilter, allowError: true, composible: true)
            feed(enKube, into: enFilter, allowError: true, composible: false)
            #expect(decider.decide(
                thaiFilter: thaiFilter,
                englishFilter: enFilter,
                currentLanguage: .thai,
                rawBuffer: rawKube,
                thaiBuffer: rawKube,
                englishBuffer: enKube,
                prefixWhitelist: [],
                atWordBoundary: true
            ) == .none)

            #expect(try Data(contentsOf: sourceEn) == sourceEnBefore)
            #expect(try Data(contentsOf: sourceTh) == sourceThBefore)
        }
    }

    @Test("F1+F2+F3+F4+F5+F6/T4: CapsLock translation, quoted prefix suppression, threshold tuning, and sub-0.2ms corpus latency", .tags(.m1, .tier4))
    func f01_to_f06_t4_capsLockAndThresholdTuningAcrossMixedChatSession() throws {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("L;YLFU", from: .usQwerty, to: .thaiKedmanee, invertAlphaShift: true) == "สวัสดี")

        // Quoted prefix whitelist suppression mid-word vs boundary override.
        let thaiPre = mapper.translateString("pre", from: .usQwerty, to: .thaiKedmanee)
        let prefixThai = TrieFilter(words: [thaiPre])
        let prefixEn = TrieFilter(words: ["hello"])
        feed("(\(thaiPre)", into: prefixThai, allowError: true, composible: true)
        feed("(pre", into: prefixEn, allowError: true, composible: false)

        let defaultDecider = CorrectionDecider()
        #expect(defaultDecider.decide(
            thaiFilter: prefixThai,
            englishFilter: prefixEn,
            currentLanguage: .english,
            rawBuffer: "(pre",
            thaiBuffer: "(\(thaiPre)",
            englishBuffer: "(pre",
            prefixWhitelist: ["pre"],
            atWordBoundary: false
        ) == .none)
        #expect(defaultDecider.decide(
            thaiFilter: prefixThai,
            englishFilter: prefixEn,
            currentLanguage: .english,
            rawBuffer: "(pre",
            thaiBuffer: "(\(thaiPre)",
            englishBuffer: "(pre",
            prefixWhitelist: ["pre"],
            atWordBoundary: true
        ) == .switchAndReplace(target: .thai, original: "(pre", replacement: "(\(thaiPre)"))

        // Strict vs relaxed threshold tuning on close typo "้ำสสย" ("hellp" -> "hello", normDist = 0.10).
        let strictConfig = EngineConfig(thresholdMin: 0.08, thresholdMax: 0.08)
        let relaxedConfig = EngineConfig(quota: 0.25, thresholdMin: 0.20, thresholdMax: 0.20)
        let typoRaw = "้ำสสย"
        let typoEn = mapper.translateString(typoRaw, from: .thaiKedmanee, to: .usQwerty)
        #expect(typoEn == "hellp")

        let strictThai = TrieFilter(words: ["สวัสดี"], config: strictConfig)
        let strictEn = TrieFilter(words: ["hello"], config: strictConfig, distanceProvider: KeyboardDistanceModel(layout: .usQwerty))
        feed(typoRaw, into: strictThai, allowError: true)
        feed(typoEn, into: strictEn, allowError: true)
        #expect(CorrectionDecider(config: strictConfig).decide(
            thaiFilter: strictThai,
            englishFilter: strictEn,
            currentLanguage: .thai,
            rawBuffer: typoRaw,
            thaiBuffer: typoRaw,
            englishBuffer: typoEn,
            prefixWhitelist: [],
            atWordBoundary: true
        ) == .none)

        let relaxedThai = TrieFilter(words: ["สวัสดี"], config: relaxedConfig)
        let relaxedEn = TrieFilter(words: ["hello"], config: relaxedConfig, distanceProvider: KeyboardDistanceModel(layout: .usQwerty))
        feed(typoRaw, into: relaxedThai, allowError: true)
        feed(typoEn, into: relaxedEn, allowError: true)
        #expect(CorrectionDecider(config: relaxedConfig).decide(
            thaiFilter: relaxedThai,
            englishFilter: relaxedEn,
            currentLanguage: .thai,
            rawBuffer: typoRaw,
            thaiBuffer: typoRaw,
            englishBuffer: typoEn,
            prefixWhitelist: [],
            atWordBoundary: true
        ) == .switchAndReplace(target: .english, original: typoRaw, replacement: "hello"))

        // Latency benchmark over full compiled Thai + English lexicons (>1,200 keystrokes, <0.2 ms/keystroke).
        let thLexicon = CompiledLexicon(words: try WordlistLoader.loadDefaultThaiWords())
        let enLexicon = CompiledLexicon(words: try WordlistLoader.loadDefaultEnglishWords())
        let benchThai = TrieFilter(lexicon: thLexicon)
        let benchEn = TrieFilter(lexicon: enLexicon)
        let benchDecider = CorrectionDecider()
        let sampleTokens = ["l;ylfu", ";yoouh", "gvdlki", "hello", "report", "system", "apple", "8iy[", "mflv[", "preview"]

        // Precompute translated scalar buffers outside the timed loop so only LangEngine keystroke processing is measured.
        let preparedTokens: [(raw: String, thBuf: String, thScalars: [Unicode.Scalar], enScalars: [Unicode.Scalar])] = sampleTokens.map { token in
            let thBuf = mapper.translateString(token, from: .usQwerty, to: .thaiKedmanee)
            return (token, thBuf, Array(thBuf.unicodeScalars), Array(token.unicodeScalars))
        }

        // Warmup
        for _ in 0..<5 {
            for item in preparedTokens {
                benchThai.reset()
                benchEn.reset()
                let count = min(item.thScalars.count, item.enScalars.count)
                for i in 0..<count {
                    benchThai.appendScalar(item.thScalars[i], allowError: true, composible: true)
                    benchEn.appendScalar(item.enScalars[i], allowError: true, composible: false)
                }
                _ = benchDecider.decide(
                    thaiFilter: benchThai,
                    englishFilter: benchEn,
                    currentLanguage: .english,
                    rawBuffer: item.raw,
                    thaiBuffer: item.thBuf,
                    englishBuffer: item.raw,
                    prefixWhitelist: ["pre"],
                    atWordBoundary: true
                )
            }
        }

        var burstAvgMs: [Double] = []
        var totalKeystrokes = 0
        var sawasdeeDecision: CorrectionDecision = .none
        var helloDecision: CorrectionDecision = .switchAndReplace(target: .thai, original: "dummy", replacement: "dummy")
        let clock = ContinuousClock()
        for _ in 0..<3 {
            var burstKeystrokes = 0
            let elapsed = clock.measure {
                for _ in 0..<35 {
                    for item in preparedTokens {
                        benchThai.reset()
                        benchEn.reset()
                        let count = min(item.thScalars.count, item.enScalars.count)
                        for i in 0..<count {
                            benchThai.appendScalar(item.thScalars[i], allowError: true, composible: true)
                            benchEn.appendScalar(item.enScalars[i], allowError: true, composible: false)
                            burstKeystrokes += 1
                        }
                        let decision = benchDecider.decide(
                            thaiFilter: benchThai,
                            englishFilter: benchEn,
                            currentLanguage: .english,
                            rawBuffer: item.raw,
                            thaiBuffer: item.thBuf,
                            englishBuffer: item.raw,
                            prefixWhitelist: ["pre"],
                            atWordBoundary: true
                        )
                        if item.raw == "l;ylfu" {
                            sawasdeeDecision = decision
                        } else if item.raw == "hello" {
                            helloDecision = decision
                        }
                    }
                }
            }
            totalKeystrokes += burstKeystrokes
            let burstMs = Double(elapsed.components.seconds) * 1_000.0
                + Double(elapsed.components.attoseconds) / 1e15
            burstAvgMs.append(burstMs / Double(burstKeystrokes))
        }
        #expect(sawasdeeDecision == .switchAndReplace(target: .thai, original: "l;ylfu", replacement: "สวัสดี"))
        #expect(helloDecision == .none)
        #expect(totalKeystrokes > 5_000)
        let sortedBursts = burstAvgMs.sorted()
        let medianAvgMsPerKeystroke = sortedBursts[sortedBursts.count / 2]
        #expect(medianAvgMsPerKeystroke.isFinite && medianAvgMsPerKeystroke > 0.0)
        #if !DEBUG
        #expect(
            medianAvgMsPerKeystroke < 0.2,
            "Median latency \(medianAvgMsPerKeystroke) ms/keystroke exceeded 0.2 ms"
        )
        #endif
    }

    @Test("F6+F20+F21+F25/T4: Voice customVocabulary loopback session drives TranscriptDiffer and SpyTextInjector with scrubbed secrets", .tags(.m0, .tier4))
    func f06_f20_f21_f25_m0_voiceCustomVocabLoopbackAndTranscriptDiffSession() async throws {
        #expect(KeychainStore.defaultService == "tidaltype.gemini-api-key")
        #expect(KeychainStore.defaultAccount == "mac")
        let keychain = InMemoryKeychainStore(initialValue: "DUMMY_T4_VOICE_KEY")
        let apiKey = try #require(try keychain.readAPIKey())

        let userDict = try UserDictionary(fileURL: nil)
        _ = try userDict.learnWord("TidalType")
        _ = try userDict.learnWord("ไทดัลไทป์")
        for i in 0..<1_020 {
            _ = try userDict.learnWord("vocab_\(i)")
        }
        let customVocab = userDict.allWords(limit: 1_000)
        #expect(customVocab.count == 1_000)
        #expect(customVocab.contains("tidaltype"))
        #expect(customVocab.contains("ไทดัลไทป์"))

        let rawPCM = SyntheticPCMFixture.makeSineFrames(durationMs: 400).reduce(into: Data()) { $0.append($1) }
        let waveData = SyntheticPCMFixture.makeRIFFWaveWithFLLR(pcmData: rawPCM, fllrBytes: 4_044)
        let extracted = try SyntheticPCMFixture.extractPCM(fromWaveData: waveData)
        #expect(extracted.detectedFLLRChunk)
        #expect(extracted.pcmData.count == 12_800)

        let server = MockGeminiLiveServer(
            scriptedResponse: .init(
                interimTranscripts: ["สวัสดี ครับ", "สวัสดีครับ", "สวัสดีครับ Hello TidalType"],
                finalTranscript: "สวัสดีครับ Hello, TidalType.",
                languageCode: "th"
            )
        )
        _ = try await server.start()
        defer { server.stop() }

        let client = GeminiLiveClient(endpointURL: server.webSocketURL)
        try await client.connect(
            apiKey: apiKey,
            mode: .smart,
            languageCodes: ["th-TH", "en-US"],
            customVocabulary: customVocab
        )

        var offset = 0
        while offset < extracted.pcmData.count {
            let end = min(offset + SyntheticPCMFixture.bytesPer100msFrame, extracted.pcmData.count)
            try await client.sendAudioFrame(Data(extracted.pcmData[offset..<end]))
            offset = end
        }
        try await client.sendAudioFrame(SyntheticPCMFixture.makeSilenceBytes(ms: 500))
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
        #expect(server.receivedCustomVocabularyCount == 1_000)
        #expect(server.receivedAudioFrameCount == 5)
        #expect(server.receivedAudioStreamEnd == true)
        #expect(spy.renderedText() == "สวัสดีครับ Hello, TidalType.")
        #expect(!spy.operations.contains(.typeDiff(backspaceCount: 0, appendText: "")))

        let log = "Auth x-goog-api-key=\(server.requestHeaders["x-goog-api-key"] ?? "")"
        let scrubbed = SecretScrubber.scrub(log, apiKey: apiKey)
        #expect(!scrubbed.contains(apiKey))
        #expect(scrubbed.contains("[REDACTED]"))
    }
}
