import Foundation
import Testing
@testable import LangEngine
import LayoutKit

private struct GoldenCorpusDocument: Decodable {
    let version: Int
    let seed: Int
    let totalCases: Int
    let cases: [GoldenCase]
}

private struct GoldenSequenceToken: Decodable {
    let rawInput: String
    let expectedAction: String
    let expectedTargetLanguage: String?
    let expectedReplacement: String?
}

private struct GoldenCase: Decodable {
    let id: String
    let category: String
    let currentLanguage: String
    let rawInput: String
    let atWordBoundary: Bool
    let expectedAction: String
    let expectedTargetLanguage: String?
    let expectedReplacement: String?
    let backspaceCount: Int?
    let appendAfterBackspace: String?
    let learnThaiWords: [String]?
    let learnEnglishWords: [String]?
    let sequenceTokens: [GoldenSequenceToken]?
}

@Suite("LangEngine Core, Parity, Corpus & Latency Tests", .serialized)
struct LangEngineTests {
    private static func goldenCorpusURL() -> URL? {
        if let override = ProcessInfo.processInfo.environment["TIDALTYPE_GOLDEN_CORPUS"],
           !override.isEmpty {
            let url = URL(fileURLWithPath: override)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        let repoRelative = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/golden_corpus.json")
        if FileManager.default.fileExists(atPath: repoRelative.path) {
            return repoRelative
        }
        let cwdRelative = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Tests/Fixtures/golden_corpus.json")
        return FileManager.default.fileExists(atPath: cwdRelative.path) ? cwdRelative : nil
    }

    @Test("EngineConfig exposes expected default thresholds and limits")
    func engineConfigDefaults() {
        let config = EngineConfig()
        #expect(config.addDistance == 1.0)
        #expect(config.deleteDistance == 1.0)
        #expect(config.epsilon == 1e-6)
        #expect(config.quota == 0.12)
        #expect(config.maxDepth == 3)
        #expect(config.maxInsertDelete == 3)
        #expect(config.suggestionSize == 1)
        #expect(config.thresholdMin == 0.12)
        #expect(config.thresholdMax == 0.0)
    }

    @Test("TrieFilter learnWord, unlearnWord, and exact match smoke test")
    func trieFilterLearnUnlearnSmoke() {
        let filter = TrieFilter(words: ["hello", "world"])
        filter.appendScalar("h")
        filter.appendScalar("e")
        filter.appendScalar("l")
        filter.appendScalar("l")
        filter.appendScalar("o")
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "hello")
        #expect(filter.bestDistance == 0.0)

        filter.removeLast()
        #expect(!filter.isExactMatch)

        filter.reset()
        #expect(filter.learnWord("TidalType"))
        #expect(!filter.learnWord("tidaltype"))
        for scalar in "tidaltype".unicodeScalars {
            filter.appendScalar(scalar)
        }
        #expect(filter.isExactMatch)
        #expect(filter.unlearnWord("tidaltype"))
        #expect(!filter.isExactMatch)

        // Base word unlearn and re-learn
        filter.reset()
        #expect(filter.unlearnWord("world"))
        for scalar in "world".unicodeScalars {
            filter.appendScalar(scalar)
        }
        #expect(!filter.isExactMatch)
        #expect(filter.learnWord("world"))
        #expect(filter.isExactMatch)
    }

    @Test("WordlistLoader loads clean-room words_th.txt, words_en.txt, and prefix.en.txt")
    func wordlistLoaderSmoke() throws {
        let dir = WordlistLoader.defaultWordlistsDirectory()
        #expect(dir != nil)

        let thaiWords = try WordlistLoader.loadDefaultThaiWords()
        let englishWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()

        #expect(thaiWords.count > 50_000)
        #expect(englishWords.count > 80_000)
        #expect(thaiWords.contains("สวัสดี"))
        #expect(englishWords.contains("hello"))
        #expect(!englishWords.contains("b"))
        #expect(!englishWords.contains("w"))
        #expect(englishWords.contains("a"))
        #expect(englishWords.contains("i"))
        #expect(prefixes.contains("pre"))
        #expect(prefixes.contains("anti"))
        #expect(!prefixes.contains("stu"))
        #expect(!prefixes.contains("su"))
        #expect(prefixes.count >= 50)
    }

    @Test("TrieFilter handles non-leaf terminals, quota bounds, open punctuation, and removeLast")
    func trieFilterParityFeatures() {
        let filter = TrieFilter(words: ["in", "into", "hello", "beautiful", "วัน", "วันนี้", "สวัสดี"])

        // Non-leaf terminal ("in" before "into")
        for s in "in".unicodeScalars { filter.appendScalar(s) }
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "in")
        for s in "to".unicodeScalars { filter.appendScalar(s) }
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "into")

        // Quota boundary: adjacent-col typo on "hello" -> "hellp" (p vs o = 0.5 < 0.12 * 5 = 0.60)
        filter.reset()
        for s in "hellp".unicodeScalars { filter.appendScalar(s) }
        #expect(!filter.isExactMatch)
        #expect(filter.isCloseMatch)
        #expect(filter.bestMatch == "hello")
        #expect(abs(filter.bestDistance - 0.5) < 1e-6)

        // Adjacent substitution > quota on short word: "hzllo" (z is not adj to e -> 1.0 >= 0.60)
        filter.reset()
        for s in "hzllo".unicodeScalars { filter.appendScalar(s) }
        #expect(!filter.isCloseMatch)

        // 1.0 edit on 9-char word ("beautifux" -> "beautiful", 1.0 < 0.12 * 9 = 1.08)
        filter.reset()
        for s in "beautifux".unicodeScalars { filter.appendScalar(s) }
        #expect(filter.isCloseMatch)
        #expect(filter.bestMatch == "beautiful")

        // Empty / unmatched returns nil and false (never 0.0 < threshold false positive)
        filter.reset()
        for s in "zzzzzz".unicodeScalars { filter.appendScalar(s) }
        #expect(filter.bestMatch == nil)
        #expect(!filter.isCloseMatch)
        #expect(!filter.isExactMatch)

        // Leading openPunctuationsOrQuotes index-0 rule
        filter.reset()
        for s in "(hello".unicodeScalars { filter.appendScalar(s) }
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "hello")
        #expect(filter.bestDistance == 0.0)

        // Backspace recovery via removeLast()
        filter.reset()
        for s in "helz".unicodeScalars { filter.appendScalar(s) }
        #expect(!filter.isCloseMatch)
        filter.removeLast()
        for s in "lo".unicodeScalars { filter.appendScalar(s) }
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "hello")
    }

    @Test("TrieFilter tryCompose handles unspaced Thai compounds and partial prefixes")
    func thaiCompoundTryCompose() {
        let thaiFilter = TrieFilter(words: ["สวัสดี", "วัน", "วันนี้", "ขอบคุณ", "มาก"])

        // Exact unspaced compound with composible: true
        for s in "สวัสดีวันนี้".unicodeScalars {
            thaiFilter.appendScalar(s, allowError: true, composible: true)
        }
        #expect(thaiFilter.isExactMatch)
        #expect(thaiFilter.bestMatch == "สวัสดีวันนี้")

        // Partial prefix of unspaced compound
        thaiFilter.reset()
        for s in "สวัสดีวันน".unicodeScalars {
            thaiFilter.appendScalar(s, allowError: true, composible: true)
        }
        #expect(!thaiFilter.isExactMatch)
        #expect(thaiFilter.isExactPrefixMatch)

        // Leading open punctuation + compound
        thaiFilter.reset()
        for s in "(สวัสดีวันนี้".unicodeScalars {
            thaiFilter.appendScalar(s, allowError: true, composible: true)
        }
        #expect(thaiFilter.isExactMatch)
        #expect(thaiFilter.bestMatch == "สวัสดีวันนี้")

        // allowError: false with composible: true
        thaiFilter.reset()
        for s in "ขอบคุณมาก".unicodeScalars {
            thaiFilter.appendScalar(s, allowError: false, composible: true)
        }
        #expect(thaiFilter.isExactMatch)
        #expect(thaiFilter.bestMatch == "ขอบคุณมาก")
    }

    @Test("TrieFilter tryCompose partial prefix updates bestPrefixMatch without stale DP prefix")
    func tryComposeBestPrefixMatchNeverNilOrStale() {
        let thaiFilter = TrieFilter(words: ["สวัสดี", "วันนี้"])
        for s in "สวัสดีวัน".unicodeScalars {
            thaiFilter.appendScalar(s, allowError: true, composible: true)
        }
        #expect(!thaiFilter.isExactMatch)
        #expect(thaiFilter.isExactPrefixMatch)
        #expect(thaiFilter.bestPrefixDistance == 0.0)
        #expect(thaiFilter.bestPrefixMatch == "สวัสดีวัน")

        let quotaFilter = TrieFilter(words: ["กคก", "กค", "คคง"], config: EngineConfig(quota: 0.5))
        for s in "กคค".unicodeScalars {
            quotaFilter.appendScalar(s, allowError: true, composible: true)
        }
        #expect(!quotaFilter.isExactMatch)
        #expect(quotaFilter.isExactPrefixMatch)
        #expect(quotaFilter.bestPrefixDistance == 0.0)
        #expect(quotaFilter.bestPrefixMatch == "กคค")

        // User-lexicon prefix check with allowError: false
        let userPrefixFilter = TrieFilter(words: ["hello"], userWords: ["tidaltype"])
        for s in "tidal".unicodeScalars {
            userPrefixFilter.appendScalar(s, allowError: false, composible: false)
        }
        #expect(!userPrefixFilter.isExactMatch)
        #expect(userPrefixFilter.isExactPrefixMatch)
        #expect(userPrefixFilter.bestPrefixMatch == "tidal")
        #expect(userPrefixFilter.bestPrefixDistance == 0.0)

        // Bug 6: updateExactMatchOnly (allowError: false, composible: false) populates bestPrefixMatch on exact base and user matches
        let exactBaseFilter = TrieFilter(words: ["hello"], userWords: ["tidaltype"])
        for s in "hello".unicodeScalars {
            exactBaseFilter.appendScalar(s, allowError: false, composible: false)
        }
        #expect(exactBaseFilter.isExactMatch)
        #expect(exactBaseFilter.isExactPrefixMatch)
        #expect(exactBaseFilter.bestMatch == "hello")
        #expect(exactBaseFilter.bestPrefixMatch == "hello")
        #expect(exactBaseFilter.bestPrefixDistance == 0.0)

        exactBaseFilter.reset()
        for s in "tidaltype".unicodeScalars {
            exactBaseFilter.appendScalar(s, allowError: false, composible: false)
        }
        #expect(exactBaseFilter.isExactMatch)
        #expect(exactBaseFilter.isExactPrefixMatch)
        #expect(exactBaseFilter.bestMatch == "tidaltype")
        #expect(exactBaseFilter.bestPrefixMatch == "tidaltype")
        #expect(exactBaseFilter.bestPrefixDistance == 0.0)

        // Challenge 7: unlearning a leaf base word with a sibling clears isExactPrefixMatch across all modes
        for (allowErr, comp) in [(false, false), (true, false)] {
            let leafFilter = TrieFilter(words: ["in", "it"])
            #expect(leafFilter.unlearnWord("in"))
            for s in "in".unicodeScalars {
                leafFilter.appendScalar(s, allowError: allowErr, composible: comp)
            }
            #expect(!leafFilter.isExactMatch)
            #expect(!leafFilter.isExactPrefixMatch)
            #expect(leafFilter.bestPrefixMatch == nil)
        }
        let thaiLeafFilter = TrieFilter(words: ["กข", "กค"])
        #expect(thaiLeafFilter.unlearnWord("กข"))
        for s in "กข".unicodeScalars {
            thaiLeafFilter.appendScalar(s, allowError: false, composible: true)
        }
        #expect(!thaiLeafFilter.isExactMatch)
        #expect(!thaiLeafFilter.isExactPrefixMatch)
        #expect(thaiLeafFilter.bestPrefixMatch == nil)
    }

    @Test("TrieFilter and CorrectionDecider scale threshold by effective length and honor thresholdMax")
    func openPunctuationEffectiveLengthAndThresholdMax() {
        let filter = TrieFilter(words: ["hell"])
        for s in "helk".unicodeScalars { filter.appendScalar(s) }
        #expect(!filter.isCloseMatch)

        filter.reset()
        filter.appendScalar("(")
        #expect(!filter.isExactMatch)
        #expect(!filter.isCloseMatch)
        #expect(!filter.isExactPrefixMatch)
        #expect(!filter.isClosePrefixMatch)

        for s in "helk".unicodeScalars { filter.appendScalar(s) }
        #expect(!filter.isCloseMatch)

        let mapper = LayoutMapper()
        let thEmpty = TrieFilter(words: [])

        func decideThaiToEnglish(_ raw: String, words: [String] = ["hello", "hell"], config: EngineConfig) -> CorrectionDecision {
            thEmpty.reset()
            let enFilt = TrieFilter(words: words, config: config)
            let enBuf = mapper.translateString(raw, from: .thaiKedmanee, to: .usQwerty)
            for s in raw.unicodeScalars { thEmpty.appendScalar(s, allowError: true, composible: true) }
            for s in enBuf.unicodeScalars { enFilt.appendScalar(s, allowError: true, composible: false) }
            return CorrectionDecider(config: config).decide(
                thaiFilter: thEmpty,
                englishFilter: enFilt,
                currentLanguage: .thai,
                rawBuffer: raw,
                thaiBuffer: raw,
                englishBuffer: enBuf,
                prefixWhitelist: [],
                atWordBoundary: true
            )
        }

        // "(helk" on Kedmanee ("๖้ำสา") must not inflate denominator from 4 to 5
        #expect(decideThaiToEnglish("\u{0E56}้ำสา", config: EngineConfig()) == .none)
        // "(hellp" on Kedmanee ("๖้ำสสย") has normDist = 0.5 / 5 = 0.10 <= 0.12
        #expect(decideThaiToEnglish("\u{0E56}้ำสสย", config: EngineConfig()) == .switchAndReplace(target: .english, original: "\u{0E56}้ำสสย", replacement: "(hello"))

        // thresholdMax upper clamp (0.08 rejects 0.10 while 0.0 default falls back to thresholdMin 0.12)
        let clampedConfig = EngineConfig(quota: 0.12, thresholdMin: 0.12, thresholdMax: 0.08)
        #expect(decideThaiToEnglish("้ำสสย", config: clampedConfig) == .none)

        // Expanded thresholdMax (0.20 allows 0.20 when quota permits, while 0.15 rejects 0.20)
        // "hellq" -> "hello": q vs o = 1.0, normDist = 1.0 / 5 = 0.20
        let expandedAllow = EngineConfig(quota: 0.25, thresholdMin: 0.12, thresholdMax: 0.20)
        let expandedReject = EngineConfig(quota: 0.25, thresholdMin: 0.12, thresholdMax: 0.15)
        #expect(decideThaiToEnglish("้ำสสๆ", words: ["hello"], config: expandedAllow) == .switchAndReplace(target: .english, original: "้ำสสๆ", replacement: "hello"))
        #expect(decideThaiToEnglish("้ำสสๆ", words: ["hello"], config: expandedReject) == .none)
    }

    @Test("Bug 5: Leading open punctuation does not poison dp[1] across TrieFilter and CorrectionDecider")
    func openPunctuationDPParityAndBacktrack() throws {
        // Isolated TrieFilter parity checks (punct + word vs word)
        let pairs: [([String], String, String)] = [
            (["possible", "macaroni"], "ossible", "[ossible"),
            (["possible", "macaroni"], "acaroni", "<acaroni"),
            (["9aaaaaaa"], "aaaaaaa", "(aaaaaaa"),
            (["l'amour", "amour"], "amour", "'amour"),
        ]
        for (words, bare, prefixed) in pairs {
            let bareFilter = TrieFilter(words: words)
            let prefFilter = TrieFilter(words: words)
            for s in bare.unicodeScalars { bareFilter.appendScalar(s) }
            for s in prefixed.unicodeScalars { prefFilter.appendScalar(s) }

            #expect(prefFilter.isExactMatch == bareFilter.isExactMatch)
            #expect(prefFilter.isCloseMatch == bareFilter.isCloseMatch)
            #expect(prefFilter.isExactPrefixMatch == bareFilter.isExactPrefixMatch)
            #expect(prefFilter.isClosePrefixMatch == bareFilter.isClosePrefixMatch)
            #expect(prefFilter.bestDistance == bareFilter.bestDistance)
            #expect(prefFilter.bestMatch == bareFilter.bestMatch)
            #expect(prefFilter.bestPrefixDistance == bareFilter.bestPrefixDistance)
            #expect(prefFilter.bestPrefixMatch == bareFilter.bestPrefixMatch)
        }

        // Verify "[ossible" and "<acaroni" and "(aaaaaaa" remain unmatched (distance .infinity)
        let typoFilter = TrieFilter(words: ["possible", "macaroni", "9aaaaaaa"])
        for input in ["[ossible", "<acaroni", "(aaaaaaa"] {
            typoFilter.reset()
            for s in input.unicodeScalars { typoFilter.appendScalar(s) }
            #expect(!typoFilter.isExactMatch)
            #expect(!typoFilter.isCloseMatch)
            #expect(typoFilter.bestMatch == nil)
        }

        // User-lexicon leading open punctuation parity
        let userFilter = TrieFilter(words: [], userWords: ["possible"])
        for s in "[ossible".unicodeScalars { userFilter.appendScalar(s) }
        #expect(!userFilter.isCloseMatch)
        #expect(userFilter.bestMatch == nil)

        // Backtracking via removeLast() down to "(" then re-typing
        let backtrackFilter = TrieFilter(words: ["9aaaaaaa", "hello"])
        for s in "(aaaa".unicodeScalars { backtrackFilter.appendScalar(s) }
        for _ in 0..<4 { backtrackFilter.removeLast() }
        #expect(!backtrackFilter.isExactMatch)
        #expect(!backtrackFilter.isCloseMatch)
        #expect(!backtrackFilter.isExactPrefixMatch)
        #expect(backtrackFilter.bestMatch == nil)
        for s in "hello".unicodeScalars { backtrackFilter.appendScalar(s) }
        #expect(backtrackFilter.isExactMatch)
        #expect(backtrackFilter.bestMatch == "hello")
        #expect(backtrackFilter.bestDistance == 0.0)

        // End-to-end CorrectionDecider with full dictionaries: "[ossible" ("บนหหริสำ") & "<acaroni" ("ฒฟแฟพนืร")
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        let mapper = LayoutMapper()
        let decider = CorrectionDecider()
        let thFilter = TrieFilter(words: thWords)
        let enFilter = TrieFilter(words: enWords)

        for rawThai in ["บนหหริสำ", "ฒฟแฟพนืร"] {
            thFilter.reset()
            enFilter.reset()
            let enBuf = mapper.translateString(rawThai, from: .thaiKedmanee, to: .usQwerty)
            for s in rawThai.unicodeScalars { thFilter.appendScalar(s, allowError: true, composible: true) }
            for s in enBuf.unicodeScalars { enFilter.appendScalar(s, allowError: true, composible: false) }
            let decision = decider.decide(
                thaiFilter: thFilter,
                englishFilter: enFilter,
                currentLanguage: .thai,
                rawBuffer: rawThai,
                thaiBuffer: rawThai,
                englishBuffer: enBuf,
                prefixWhitelist: prefixes,
                atWordBoundary: true
            )
            #expect(decision == .none)
        }
    }

    @Test("UserDictionary supports learn, staged learning, unlearn, limit, and UTF-8 persistence")
    func userDictionaryLifecycleAndPersistence() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-userdict-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let dict = try UserDictionary(fileURL: tempURL)
        #expect(try dict.learnWord("  TidalType "))
        #expect(!(try dict.learnWord("tidaltype")))
        #expect(dict.contains("tidaltype"))

        let stage1 = dict.stageLearning("Kedmanee")
        #expect(!dict.contains("kedmanee"))
        #expect(try dict.commitLearning(stage1))
        #expect(dict.contains("kedmanee"))

        let stage2 = dict.stageLearning("DiscardedWord")
        dict.discardStagedLearning(stage2)
        #expect(!(try dict.commitLearning(stage2)))
        #expect(!dict.contains("discardedword"))

        #expect(try dict.learnWord("ExtraWord"))
        #expect(dict.allWords(limit: 2) == ["tidaltype", "kedmanee"])

        #expect(try dict.unlearnLastWord())
        #expect(!dict.contains("extraword"))
        #expect(try dict.unlearnWord("kedmanee"))
        #expect(!dict.contains("kedmanee"))

        // Reload from persisted UTF-8 file
        let reloaded = try UserDictionary(fileURL: tempURL)
        #expect(reloaded.allWords() == ["tidaltype"])
    }

    @Test("UserDictionary preserves #-prefixed words across persistence reload")
    func userDictionaryHashtagPersistenceRoundtrip() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-userdict-hash-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(atPath: tempURL.path) }

        let dict = try UserDictionary(fileURL: tempURL)
        #expect(try dict.learnWord("#hashtag"))
        #expect(try dict.learnWord("TidalType"))
        #expect(dict.contains("#hashtag"))

        let reloaded = try UserDictionary(fileURL: tempURL)
        #expect(reloaded.contains("#hashtag"))
        #expect(reloaded.contains("tidaltype"))
        #expect(reloaded.allWords() == ["#hashtag", "tidaltype"])
    }

    @Test("CorrectionDecider enforces prefix, digit, noise, open-punctuation, and case rules")
    func correctionDeciderEdgeCases() throws {
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        let mapper = LayoutMapper()
        let decider = CorrectionDecider()

        let thFilter = TrieFilter(words: thWords)
        let enFilter = TrieFilter(words: enWords)

        func runDecision(raw: String, lang: Language, atBoundary: Bool) -> CorrectionDecision {
            thFilter.reset()
            enFilter.reset()
            let thaiBuf = lang == .thai ? raw : mapper.translateString(raw, from: .usQwerty, to: .thaiKedmanee)
            let enBuf = lang == .english ? raw : mapper.translateString(raw, from: .thaiKedmanee, to: .usQwerty)
            for s in thaiBuf.unicodeScalars { thFilter.appendScalar(s, allowError: true, composible: true) }
            for s in enBuf.unicodeScalars { enFilter.appendScalar(s, allowError: true, composible: false) }
            return decider.decide(
                thaiFilter: thFilter,
                englishFilter: enFilter,
                currentLanguage: lang,
                rawBuffer: raw,
                thaiBuffer: thaiBuf,
                englishBuffer: enBuf,
                prefixWhitelist: prefixes,
                atWordBoundary: atBoundary
            )
        }

        // Thai wrong-layout word and compound
        #expect(runDecision(raw: "l;ylfu", lang: .english, atBoundary: false) == .switchAndReplace(target: .thai, original: "l;ylfu", replacement: "สวัสดี"))
        #expect(runDecision(raw: "l;ylfu;yoouh", lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: "l;ylfu;yoouh", replacement: "สวัสดีวันนี้"))

        // Digit-bearing Kedmanee allowed on exact match
        #expect(runDecision(raw: "9jv", lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: "9jv", replacement: "ต่อ"))
        #expect(runDecision(raw: "8bf", lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: "8bf", replacement: "คิด"))
        #expect(runDecision(raw: "8iy[", lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: "8iy[", replacement: "ครับ"))

        // Tech tokens with digits rejected
        #expect(runDecision(raw: "m4", lang: .english, atBoundary: true) == .none)
        #expect(runDecision(raw: "v2", lang: .english, atBoundary: true) == .none)
        #expect(runDecision(raw: "utf8", lang: .english, atBoundary: true) == .none)
        #expect(runDecision(raw: "4k", lang: .english, atBoundary: true) == .none)

        // Prefix whitelist mid-word suppression
        #expect(runDecision(raw: "pre", lang: .english, atBoundary: false) == .none)
        #expect(runDecision(raw: "de", lang: .english, atBoundary: false) == .none)

        // Leading open punctuation preservation
        #expect(runDecision(raw: "Zl;ylfu", lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: "Zl;ylfu", replacement: "(สวัสดี"))
        #expect(runDecision(raw: "\u{0E56}้ำสสน", lang: .thai, atBoundary: true) == .switchAndReplace(target: .english, original: "\u{0E56}้ำสสน", replacement: "(hello"))

        // English case restoration
        #expect(runDecision(raw: "็ำสสน", lang: .thai, atBoundary: true) == .switchAndReplace(target: .english, original: "็ำสสน", replacement: "Hello"))

        // Exact-match Thai words mapped onto digits, ALL_CAPS (non-path, non-CLI, non-numeric, non-extension)
        #expect(runDecision(raw: "gs96", lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: "gs96", replacement: "เหตุ"))
        #expect(runDecision(raw: "djvgs96", lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: "djvgs96", replacement: "ก่อเหตุ"))
        #expect(runDecision(raw: "db0", lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: "db0", replacement: "กิจ"))
        #expect(runDecision(raw: "FC", lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: "FC", replacement: "โฉ"))
        #expect(runDecision(raw: "FV", lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: "FV", replacement: "โฮ"))
        #expect(runDecision(raw: "i5", lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: "i5", replacement: "รถ"))

        // H-07: CLI flags, paths, file extensions, semver, and numeric tokens remain unconditionally suppressed
        for noise in [
            "--flag", "-rf", "-v", "-okf", "-vFmK",
            "4k", "v2", "utf8", "123", "3.14", "42", "90", "06.0", "v6jo.0",
            "API", "JSON", "HTTP", "DS",
            "./foo", "./j", "../bar", "~/home", "a/b/c", "/kd/y'",
            "foo.swift", "pdFmK.sh", "foo_bar",
        ] {
            #expect(runDecision(raw: noise, lang: .english, atBoundary: true) == .none)
        }
    }

    @Test("Digit-second Thai words and word-boundary composed-Thai TH->EN overrides preserve CLI flags and Thai compounds")
    func digitSecondThaiAndComposedOverrideRegressions() throws {
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        let mapper = LayoutMapper()
        let decider = CorrectionDecider()

        let thFilter = TrieFilter(words: thWords)
        let enFilter = TrieFilter(words: enWords)

        func runDecision(raw: String, lang: Language, atBoundary: Bool) -> CorrectionDecision {
            thFilter.reset()
            enFilter.reset()
            let thaiBuf = lang == .thai ? raw : mapper.translateString(raw, from: .usQwerty, to: .thaiKedmanee)
            let enBuf = lang == .english ? raw : mapper.translateString(raw, from: .thaiKedmanee, to: .usQwerty)
            for s in thaiBuf.unicodeScalars { thFilter.appendScalar(s, allowError: true, composible: true) }
            for s in enBuf.unicodeScalars { enFilter.appendScalar(s, allowError: true, composible: false) }
            return decider.decide(
                thaiFilter: thFilter,
                englishFilter: enFilter,
                currentLanguage: lang,
                rawBuffer: raw,
                thaiBuffer: thaiBuf,
                englishBuffer: enBuf,
                prefixWhitelist: prefixes,
                atWordBoundary: atBoundary
            )
        }

        // Fix A: `-[0-9]...` exempt ONLY when mapping to a single-word exact Thai match
        let digitSecondThaiCases: [(String, String)] = [
            ("-7ho", "ขึ้น"),
            ("-0yf", "ขจัด"),
            ("-6f", "ขุด"),
            ("-6o", "ขุน"),
            ("-6jo", "ขุ่น"),
        ]
        for (raw, expectedThai) in digitSecondThaiCases {
            #expect(runDecision(raw: raw, lang: .english, atBoundary: true) == .switchAndReplace(target: .thai, original: raw, replacement: expectedThai))
            #expect(runDecision(raw: raw, lang: .english, atBoundary: false) == .switchAndReplace(target: .thai, original: raw, replacement: expectedThai))
        }

        // Negative Fix A: CLI flags (both letter-leading and non-Thai digit-second) remain suppressed
        for cliFlag in ["--flag", "-rf", "-v", "-okf", "-vFmK", "--release", "-la", "-O2", "-j8", "-7z", "-3d", "-2fa", "-64bit"] {
            #expect(runDecision(raw: cliFlag, lang: .english, atBoundary: true) == .none)
            #expect(runDecision(raw: cliFlag, lang: .english, atBoundary: false) == .none)
        }

        // Fix B: Word-boundary override when Thai tryCompose artifact collides with single-word exact English match
        let composedOverrideCases: [(String, String)] = [
            ("ยีสส", "pull"),
            ("ดรสำ", "file"),
            ("ไนพา", "work"),
            ("แสนหำ", "close"),
            ("แสฟีกำ", "claude"),
            ("ดีพนหำทรกำ", "furosemide"),
        ]
        for (rawThai, expectedEnglish) in composedOverrideCases {
            #expect(runDecision(raw: rawThai, lang: .thai, atBoundary: true) == .switchAndReplace(target: .english, original: rawThai, replacement: expectedEnglish))
            // Mid-word must still retain Thai composition until word boundary
            #expect(runDecision(raw: rawThai, lang: .thai, atBoundary: false) == .none)
        }

        // Negative Fix B: Genuine single-word Thai match ("นา" vs "ok") and Thai compounds stay Thai
        #expect(runDecision(raw: "นา", lang: .thai, atBoundary: true) == .none)
        for thaiCompound in ["ภาษาไทย", "สวัสดีวันนี้", "ขอบคุณ"] {
            #expect(runDecision(raw: thaiCompound, lang: .thai, atBoundary: true) == .none)
            #expect(runDecision(raw: thaiCompound, lang: .thai, atBoundary: false) == .none)
        }
    }

    @Test("Golden corpus 2,000 cases achieves >= 95% accuracy across all 8 categories")
    func goldenCorpusAccuracy() throws {
        guard let corpusURL = Self.goldenCorpusURL() else {
            Issue.record("golden_corpus.json not found")
            return
        }
        let data = try Data(contentsOf: corpusURL)
        let doc = try JSONDecoder().decode(GoldenCorpusDocument.self, from: data)
        #expect(doc.totalCases == 2_000)
        #expect(doc.cases.count == 2_000)

        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        let mapper = LayoutMapper()
        let decider = CorrectionDecider()

        let thFilter = TrieFilter(words: thWords)
        let enFilter = TrieFilter(words: enWords)

        func evaluateToken(
            raw: String,
            lang: Language,
            atBoundary: Bool,
            backspaceCount: Int = 0,
            appendAfterBackspace: String? = nil
        ) -> CorrectionDecision {
            thFilter.reset()
            enFilter.reset()
            let thaiBuf1 = lang == .thai ? raw : mapper.translateString(raw, from: .usQwerty, to: .thaiKedmanee)
            let enBuf1 = lang == .english ? raw : mapper.translateString(raw, from: .thaiKedmanee, to: .usQwerty)
            for s in thaiBuf1.unicodeScalars { thFilter.appendScalar(s, allowError: true, composible: true) }
            for s in enBuf1.unicodeScalars { enFilter.appendScalar(s, allowError: true, composible: false) }

            var effectiveRaw = raw
            if backspaceCount > 0 {
                for _ in 0..<backspaceCount {
                    thFilter.removeLast()
                    enFilter.removeLast()
                    if !effectiveRaw.isEmpty {
                        effectiveRaw.removeLast()
                    }
                }
            }
            if let append = appendAfterBackspace, !append.isEmpty {
                effectiveRaw += append
                let thApp = lang == .thai ? append : mapper.translateString(append, from: .usQwerty, to: .thaiKedmanee)
                let enApp = lang == .english ? append : mapper.translateString(append, from: .thaiKedmanee, to: .usQwerty)
                for s in thApp.unicodeScalars { thFilter.appendScalar(s, allowError: true, composible: true) }
                for s in enApp.unicodeScalars { enFilter.appendScalar(s, allowError: true, composible: false) }
            }

            let finalThaiBuf = lang == .thai ? effectiveRaw : mapper.translateString(effectiveRaw, from: .usQwerty, to: .thaiKedmanee)
            let finalEnBuf = lang == .english ? effectiveRaw : mapper.translateString(effectiveRaw, from: .thaiKedmanee, to: .usQwerty)

            return decider.decide(
                thaiFilter: thFilter,
                englishFilter: enFilter,
                currentLanguage: lang,
                rawBuffer: effectiveRaw,
                thaiBuffer: finalThaiBuf,
                englishBuffer: finalEnBuf,
                prefixWhitelist: prefixes,
                atWordBoundary: atBoundary
            )
        }

        func decisionMatches(_ decision: CorrectionDecision, action: String, targetLang: String?, replacement: String?) -> Bool {
            switch (decision, action) {
            case (.none, "none"):
                return true
            case let (.switchAndReplace(target, _, actualReplacement), "switch"):
                let expectedTarget: Language = (targetLang == "thai") ? .thai : .english
                return target == expectedTarget && actualReplacement == replacement
            default:
                return false
            }
        }

        var seenSignatures: Set<String> = []
        for item in doc.cases {
            let sig: String
            if item.expectedAction == "sequence", let tokens = item.sequenceTokens {
                let tokSig = tokens.map { "\($0.rawInput):\($0.expectedAction):\($0.expectedReplacement ?? "")" }.joined(separator: "|")
                sig = "\(item.category)|\(item.currentLanguage)|\(tokSig)"
            } else {
                sig = "\(item.category)|\(item.currentLanguage)|\(item.rawInput)|\(item.atWordBoundary)|\(item.expectedAction)|\(item.expectedReplacement ?? "")|\(item.backspaceCount ?? 0)|\(item.appendAfterBackspace ?? "")|\((item.learnThaiWords ?? []).joined(separator: ","))|\((item.learnEnglishWords ?? []).joined(separator: ","))"
            }
            #expect(seenSignatures.insert(sig).inserted, "Duplicate golden corpus signature in \(item.id)")
        }

        var passed = 0
        var categoryTotals: [String: Int] = [:]
        var categoryPassed: [String: Int] = [:]
        var sampleFailures: [String] = []

        for item in doc.cases {
            categoryTotals[item.category, default: 0] += 1

            var learnedTh: [String] = []
            var learnedEn: [String] = []
            if let lth = item.learnThaiWords {
                for w in lth where thFilter.learnWord(w) {
                    learnedTh.append(w)
                }
            }
            if let len = item.learnEnglishWords {
                for w in len where enFilter.learnWord(w) {
                    learnedEn.append(w)
                }
            }

            let ok: Bool
            if item.expectedAction == "sequence", let tokens = item.sequenceTokens {
                var activeLang: Language = (item.currentLanguage == "thai") ? .thai : .english
                var allTokensOk = true
                for tok in tokens {
                    let dec = evaluateToken(raw: tok.rawInput, lang: activeLang, atBoundary: true)
                    if !decisionMatches(dec, action: tok.expectedAction, targetLang: tok.expectedTargetLanguage, replacement: tok.expectedReplacement) {
                        allTokensOk = false
                        if sampleFailures.count < 20 {
                            sampleFailures.append("\(item.id)[\(item.category)]: token '\(tok.rawInput)' lang=\(activeLang) got \(dec), expected \(tok.expectedAction) \(tok.expectedReplacement ?? "")")
                        }
                        break
                    }
                    if case let .switchAndReplace(target, _, _) = dec {
                        activeLang = target
                    }
                }
                ok = allTokensOk
            } else {
                let lang: Language = (item.currentLanguage == "thai") ? .thai : .english
                let dec = evaluateToken(
                    raw: item.rawInput,
                    lang: lang,
                    atBoundary: item.atWordBoundary,
                    backspaceCount: item.backspaceCount ?? 0,
                    appendAfterBackspace: item.appendAfterBackspace
                )
                ok = decisionMatches(
                    dec,
                    action: item.expectedAction,
                    targetLang: item.expectedTargetLanguage,
                    replacement: item.expectedReplacement
                )
                if !ok && sampleFailures.count < 20 {
                    sampleFailures.append("\(item.id)[\(item.category)]: '\(item.rawInput)' lang=\(lang) got \(dec), expected \(item.expectedAction) \(item.expectedReplacement ?? "")")
                }
            }

            if ok {
                passed += 1
                categoryPassed[item.category, default: 0] += 1
            }

            for w in learnedTh { thFilter.unlearnWord(w) }
            for w in learnedEn { enFilter.unlearnWord(w) }
        }

        let accuracy = Double(passed) / Double(doc.cases.count)
        print(String(format: "Golden corpus accuracy: %d/%d (%.2f%%)", passed, doc.cases.count, accuracy * 100.0))
        for cat in categoryTotals.keys.sorted() {
            let t = categoryTotals[cat] ?? 0
            let p = categoryPassed[cat] ?? 0
            print(String(format: "  %@: %d/%d (%.1f%%)", cat, p, t, Double(p) * 100.0 / Double(max(1, t))))
        }
        if !sampleFailures.isEmpty {
            print("Sample failures:\n" + sampleFailures.joined(separator: "\n"))
        }

        #expect(accuracy >= 0.95)
        for (cat, total) in categoryTotals {
            let catPassed = categoryPassed[cat] ?? 0
            let catAcc = Double(catPassed) / Double(max(1, total))
            #expect(catAcc >= 0.95, "Category \(cat) accuracy \(catAcc) below 0.95")
        }
    }

    @Test("Incremental appendScalar + CorrectionDecider latency < 0.2ms/keystroke")
    func incrementalKeystrokeLatencyBenchmark() throws {
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        let mapper = LayoutMapper()
        let decider = CorrectionDecider()

        let thFilter = TrieFilter(words: thWords)
        let enFilter = TrieFilter(words: enWords)

        let sampleWords: [(raw: String, lang: Language)] = [
            ("l;ylfu", .english),
            (";yoouh", .english),
            ("8iy[", .english),
            ("l;ylfu;yoouh", .english),
            ("hello", .english),
            ("computer", .english),
            ("database", .english),
            ("สวัสดี", .thai),
            ("วันนี้", .thai),
            ("้ำสสน", .thai),
            ("พำหะฟพะ", .thai),
            ("ขอบคุณ", .thai),
        ]

        let clock = ContinuousClock()
        // Warmup
        for (raw, lang) in sampleWords {
            thFilter.reset()
            enFilter.reset()
            let thBuf = lang == .thai ? raw : mapper.translateString(raw, from: .usQwerty, to: .thaiKedmanee)
            let enBuf = lang == .english ? raw : mapper.translateString(raw, from: .thaiKedmanee, to: .usQwerty)
            for (_, t, e) in zip3(raw.unicodeScalars, thBuf.unicodeScalars, enBuf.unicodeScalars) {
                thFilter.appendScalar(t, allowError: true, composible: true)
                enFilter.appendScalar(e, allowError: true, composible: false)
            }
        }

        // Precompute translated tuples outside timed loop so only LangEngine keystroke processing is measured
        let preparedWords: [(lang: Language, steps: [(raw: String, th: String, en: String, t: Unicode.Scalar, e: Unicode.Scalar)])] = sampleWords.map { raw, lang in
            let thBuf = lang == .thai ? raw : mapper.translateString(raw, from: .usQwerty, to: .thaiKedmanee)
            let enBuf = lang == .english ? raw : mapper.translateString(raw, from: .thaiKedmanee, to: .usQwerty)
            var curRaw = ""
            var curTh = ""
            var curEn = ""
            var steps: [(String, String, String, Unicode.Scalar, Unicode.Scalar)] = []
            for (r, t, e) in zip3(raw.unicodeScalars, thBuf.unicodeScalars, enBuf.unicodeScalars) {
                curRaw.unicodeScalars.append(r)
                curTh.unicodeScalars.append(t)
                curEn.unicodeScalars.append(e)
                steps.append((curRaw, curTh, curEn, t, e))
            }
            return (lang, steps)
        }

        var keystrokeCount = 0
        var decisionHits = 0
        let elapsed = clock.measure {
            for _ in 0..<80 {
                for item in preparedWords {
                    thFilter.reset()
                    enFilter.reset()
                    for step in item.steps {
                        thFilter.appendScalar(step.t, allowError: true, composible: true)
                        enFilter.appendScalar(step.e, allowError: true, composible: false)
                        let decision = decider.decide(
                            thaiFilter: thFilter,
                            englishFilter: enFilter,
                            currentLanguage: item.lang,
                            rawBuffer: step.raw,
                            thaiBuffer: step.th,
                            englishBuffer: step.en,
                            prefixWhitelist: prefixes,
                            atWordBoundary: false
                        )
                        if decision != .none {
                            decisionHits += 1
                        }
                        keystrokeCount += 1
                    }
                }
            }
        }

        let totalMs = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1e15
        let avgMs = totalMs / Double(keystrokeCount)
        print(String(format: "Latency benchmark: %d keystrokes in %.2f ms (%.4f ms/keystroke, decisions=%d)", keystrokeCount, totalMs, avgMs, decisionHits))

        #expect(keystrokeCount >= 5_000)
        #expect(decisionHits > 0)
        #expect(avgMs.isFinite && avgMs > 0.0)
        #if !DEBUG
        #expect(avgMs < 0.2, "Average latency \(avgMs) ms/keystroke exceeded 0.2 ms")
        #endif
    }

    @Test("Unicode NFC, Thai sara am composition, and multi-scalar case folding (M-06, M-11)")
    func unicodeNormalizationAndMultiScalarCaseFolding() throws {
        // Thai U+0E4D + U+0E32 -> U+0E33, and tone mark ordering
        let thLex = CompiledLexicon(words: ["คำ", "ค่ำ"])
        #expect(thLex.contains("ค\u{0E4D}\u{0E32}"))
        #expect(thLex.contains("ค\u{0E4D}\u{0E48}\u{0E32}"))
        #expect(thLex.contains("ค\u{0E48}\u{0E4D}\u{0E32}"))

        let thFilter = TrieFilter(words: ["คำ", "ค่ำ"])
        for s in "ค\u{0E4D}\u{0E32}".unicodeScalars {
            thFilter.appendScalar(s, allowError: true, composible: true)
        }
        #expect(thFilter.isExactMatch)
        #expect(thFilter.bestMatch == "คำ")

        thFilter.reset()
        for s in "ค\u{0E4D}\u{0E48}\u{0E32}".unicodeScalars {
            thFilter.appendScalar(s, allowError: true, composible: true)
        }
        #expect(thFilter.isExactMatch)
        #expect(thFilter.bestMatch == "ค่ำ")

        // NFD Latin e + combining acute -> NFC é
        let latinFilter = TrieFilter(words: ["caf\u{00E9}"])
        for s in "cafe\u{0301}".unicodeScalars {
            latinFilter.appendScalar(s)
        }
        #expect(latinFilter.isExactMatch)
        #expect(latinFilter.bestMatch == "caf\u{00E9}")

        // Multi-scalar lowercasing: U+0130 ('İ') -> "i\u{0307}"
        let turkishFilter = TrieFilter(words: ["\u{0130}stanbul"])
        for s in "\u{0130}stanbul".unicodeScalars {
            turkishFilter.appendScalar(s)
        }
        #expect(turkishFilter.isExactMatch)

        let dict = try UserDictionary(fileURL: nil)
        #expect(try dict.learnWord("ค\u{0E4D}\u{0E32}"))
        #expect(dict.contains("คำ"))
    }

    @Test("CompiledLexicon bounds checks on public index APIs (M-07)")
    func compiledLexiconBoundsChecks() {
        let lex = CompiledLexicon(words: ["hello", "world"])
        #expect(lex.childIndex(of: -1, scalar: 104) == nil)
        #expect(lex.childIndex(of: lex.nodes.count, scalar: 104) == nil)
        #expect(lex.childIndex(of: 999_999, scalar: 104) == nil)
        #expect(lex.reconstructWord(nodeIndex: -1, suffixLength: 0) == "")
        #expect(lex.reconstructWord(nodeIndex: 0, suffixLength: 0) == "")
        #expect(lex.reconstructWord(nodeIndex: lex.nodes.count, suffixLength: 0) == "")
        #expect(lex.reconstructWord(nodeIndex: 1, suffixLength: -5) != "" || lex.nodes.count > 1)

        // Non-suffix node (nodeIndex: 1) and compressed suffix node with oversized suffixLength (Int.max, Int.max - 1, 1_000_000_000)
        let mixedLex = CompiledLexicon(words: ["a", "ab", "abcdefghij", "hello"])
        let nonSuffixIdx = mixedLex.childIndex(of: 0, scalar: 97)! // 'a' has children so hasSuffix == false
        #expect(!mixedLex.nodes[nonSuffixIdx].hasSuffix)
        #expect(nonSuffixIdx == 1)
        #expect(mixedLex.reconstructWord(nodeIndex: 1, suffixLength: Int.max) == "a")
        #expect(mixedLex.reconstructWord(nodeIndex: 1, suffixLength: Int.max - 1) == "a")
        #expect(mixedLex.reconstructWord(nodeIndex: 1, suffixLength: 1_000_000_000) == "a")

        let suffixLex = CompiledLexicon(words: ["abcdefghij", "hello"])
        let suffixIdx = suffixLex.childIndex(of: 0, scalar: 97)! // 'a' with compressed suffix "bcdefghij"
        #expect(suffixLex.nodes[suffixIdx].hasSuffix)
        #expect(suffixLex.reconstructWord(nodeIndex: suffixIdx, suffixLength: Int.max) == "abcdefghij")
        #expect(suffixLex.reconstructWord(nodeIndex: suffixIdx, suffixLength: Int.max - 1) == "abcdefghij")
        #expect(suffixLex.reconstructWord(nodeIndex: suffixIdx, suffixLength: 1_000_000_000) == "abcdefghij")
        #expect(suffixLex.reconstructWord(nodeIndex: suffixIdx, suffixLength: 2) == "abc")
        #expect(suffixLex.reconstructWord(nodeIndex: suffixIdx, suffixLength: 0) == "a")
        #expect(suffixLex.reconstructWord(nodeIndex: suffixIdx, suffixLength: -1) == "a")
    }

    @Test("UserDictionary rolls back in-memory mutations when disk persistence fails (M-08)")
    func userDictionaryRollbackOnPersistError() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-readonly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDir.path)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let dictURL = tempDir.appendingPathComponent("user.txt")
        let dict = try UserDictionary(fileURL: dictURL)
        #expect(try dict.learnWord("initial"))

        // Lock directory permissions so atomic temp-file creation fails
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tempDir.path)

        #expect(throws: Error.self) {
            try dict.learnWord("failedword")
        }
        #expect(!dict.contains("failedword"))
        #expect(dict.allWords() == ["initial"])

        let staged = dict.stageLearning("stagedfail")
        #expect(throws: Error.self) {
            try dict.commitLearning(staged)
        }
        #expect(!dict.contains("stagedfail"))

        #expect(throws: Error.self) {
            try dict.unlearnWord("initial")
        }
        #expect(dict.contains("initial"))

        #expect(throws: Error.self) {
            try dict.unlearnLastWord()
        }
        #expect(dict.allWords() == ["initial"])

        // Restore write permissions and confirm retry succeeds
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDir.path)
        #expect(try dict.learnWord("failedword"))
        #expect(try dict.commitLearning(staged))
        #expect(dict.allWords() == ["initial", "failedword", "stagedfail"])
    }

    @Test("TrieFilter catches up DP stamps when switching allowError false -> true (M-09)")
    func allowErrorTransitionCatchesUpDP() {
        let filter = TrieFilter(words: ["hello", "world"])
        for s in "hell".unicodeScalars {
            filter.appendScalar(s, allowError: false, composible: false)
        }
        #expect(filter.isExactPrefixMatch)

        filter.appendScalar("p", allowError: true, composible: false)
        #expect(!filter.isExactMatch)
        #expect(filter.isCloseMatch)
        #expect(filter.bestMatch == "hello")
    }

    @Test("TrieFilter handles >256-scalar tokens via dynamic DP stack growth (M-10)")
    func dynamicDPStackGrowthBeyond256() {
        let longWord = String(repeating: "a", count: 270)
        let filter = TrieFilter(words: [longWord])
        for s in longWord.unicodeScalars {
            filter.appendScalar(s)
        }
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == longWord)

        // Reset after >256 scalars must advance baseGen beyond 270 so next token never collides
        filter.reset()
        for s in "bbb".unicodeScalars {
            filter.appendScalar(s)
        }
        #expect(!filter.isExactMatch)
        #expect(!filter.isCloseMatch)
    }

    @Test("TrieFilter honors maxDepthLimit on compressed suffix traversal and clears prefix when all descendants unlearned")
    func compressedSuffixMaxDepthAndAllDescendantsUnlearned() {
        // 1. Compressed single-word suffix depth limit across steps 1, 2, and >2
        let depthConfig = EngineConfig(quota: 0.9, maxDepth: 1, maxInsertDelete: 2)
        let suffixFilter = TrieFilter(words: ["abcdefghij"], config: depthConfig)
        suffixFilter.appendScalar("a")
        // At m=1: maxDepthLimit = 4 + 1 = 5 -> suffix j=3 (sDepth=5) ok, j=4 (sDepth=6) stopped
        #expect(suffixFilter.isExactPrefixMatch)
        #expect(!suffixFilter.isExactMatch)

        suffixFilter.reset()
        for s in "abcdefghi".unicodeScalars {
            suffixFilter.appendScalar(s)
        }
        // m=9: maxDepthLimit = 9 + 2 + 1 = 12 >= 10, so full 10-char word is reachable
        #expect(suffixFilter.isExactPrefixMatch)

        // With m=1, maxDepth=0, maxInsertDelete=0, suffix longer than maxDepthLimit=4 cannot match
        let tightConfig = EngineConfig(quota: 0.9, maxDepth: 0, maxInsertDelete: 0)
        let tightFilter = TrieFilter(words: ["abcdef"], config: tightConfig)
        tightFilter.appendScalar("a")
        // maxDepthLimit = 4 + 0 = 4, word length 6 > 4
        #expect(!tightFilter.isExactMatch)

        // 2. All-descendants-unlearned non-leaf node loses prefix retention across modes
        for (allowErr, comp) in [(false, false), (true, false), (true, true)] {
            let f = TrieFilter(words: ["into", "inn", "other"])
            #expect(f.unlearnWord("into"))
            #expect(f.unlearnWord("inn"))

            for s in "in".unicodeScalars {
                f.appendScalar(s, allowError: allowErr, composible: comp)
            }
            #expect(!f.isExactMatch)
            #expect(!f.isExactPrefixMatch)
            #expect(!f.isClosePrefixMatch)
            #expect(f.bestPrefixMatch == nil)
        }
    }

    @Test("U+0E7F sentinel safety and iterative tryCompose length bound (L-01, L-02)")
    func sentinelAndIterativeTryCompose() {
        let lex = CompiledLexicon(words: ["a\u{0E7F}b", "\u{0E7F}"])
        #expect(lex.contains("a\u{0E7F}b"))
        #expect(lex.contains("\u{0E7F}"))
        #expect(lex.nodes.contains(where: { $0.scalar == 0x0E7F && $0.lutCol == 255 }))

        let f = TrieFilter(words: ["กข", "คง"])
        let longComposed = String(repeating: "กขคง", count: 70) // 280 scalars > 256 cap
        for s in longComposed.unicodeScalars {
            f.appendScalar(s, allowError: false, composible: true)
        }
        #expect(!f.isExactMatch)
    }

    @Test("Tier 5 Gap 2: TrieFilter and CorrectionDecider support exact matching when maxInsertDelete == 0 or quota == 0.0")
    func zeroTypoTolerancePreservesExactMatching() {
        let configs = [
            EngineConfig(maxInsertDelete: 0),
            EngineConfig(quota: 0.0),
            EngineConfig(quota: 0.0, maxInsertDelete: 0),
        ]

        for cfg in configs {
            let enFilter = TrieFilter(words: ["hello", "world"], config: cfg)
            for s in "hello".unicodeScalars {
                enFilter.appendScalar(s, allowError: true, composible: false)
            }
            #expect(enFilter.isExactMatch)
            #expect(enFilter.isCloseMatch)
            #expect(enFilter.bestMatch == "hello")

            enFilter.reset()
            for s in "hellp".unicodeScalars {
                enFilter.appendScalar(s, allowError: true, composible: false)
            }
            #expect(!enFilter.isExactMatch)
            #expect(!enFilter.isCloseMatch)
            #expect(enFilter.bestMatch == nil)

            let thFilter = TrieFilter(words: ["สวัสดี", "วันนี้"], config: cfg)
            for s in "สวัสดี".unicodeScalars {
                thFilter.appendScalar(s, allowError: true, composible: false)
            }
            #expect(thFilter.isExactMatch)
            #expect(thFilter.bestMatch == "สวัสดี")

            thFilter.reset()
            for s in "สวัสดีวันนี้".unicodeScalars {
                thFilter.appendScalar(s, allowError: true, composible: true)
            }
            #expect(thFilter.isExactMatch)
            #expect(thFilter.bestMatch == "สวัสดีวันนี้")

            // CorrectionDecider end-to-end TH <-> EN
            let decider = CorrectionDecider(config: cfg)
            enFilter.reset()
            thFilter.reset()
            for s in "้ำสสน".unicodeScalars { thFilter.appendScalar(s, allowError: true, composible: true) }
            for s in "hello".unicodeScalars { enFilter.appendScalar(s, allowError: true, composible: false) }
            #expect(decider.decide(
                thaiFilter: thFilter,
                englishFilter: enFilter,
                currentLanguage: .thai,
                rawBuffer: "้ำสสน",
                thaiBuffer: "้ำสสน",
                englishBuffer: "hello",
                prefixWhitelist: [],
                atWordBoundary: false
            ) == .switchAndReplace(target: .english, original: "้ำสสน", replacement: "hello"))
        }
    }

    @Test("Tier 5 Iter 3 Gap 2: unlearnWord suppresses compoundable Thai words even when tryCompose can split them")
    func unlearnWordSuppressesTryComposeOnBundledThaiWords() throws {
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let filter = TrieFilter(words: thWords)
        let compoundableWords = ["ภาษาไทย", "ขอบคุณ", "วันนี้", "สามารถ"]

        for word in compoundableWords {
            for (allowError, composible) in [(true, true), (false, true)] {
                filter.reset()
                for scalar in word.unicodeScalars {
                    filter.appendScalar(scalar, allowError: allowError, composible: composible)
                }
                #expect(filter.isExactMatch, "Expected \(word) to match before unlearn (allowError=\(allowError))")
            }

            #expect(filter.unlearnWord(word))

            for (allowError, composible) in [(true, true), (false, true), (true, false), (false, false)] {
                filter.reset()
                for scalar in word.unicodeScalars {
                    filter.appendScalar(scalar, allowError: allowError, composible: composible)
                }
                #expect(!filter.isExactMatch, "Expected \(word) to remain unlearned after unlearnWord (allowError=\(allowError), composible=\(composible))")
                #expect(filter.bestMatch != word)
            }

            // Re-learning restores exact match
            #expect(filter.learnWord(word))
            filter.reset()
            for scalar in word.unicodeScalars {
                filter.appendScalar(scalar, allowError: true, composible: true)
            }
            #expect(filter.isExactMatch)
            #expect(filter.bestMatch == word)
        }

        // Also verify unlearning an unspaced multi-word compound not directly in base lexicon
        let compoundOnlyFilter = TrieFilter(words: ["สวัสดี", "วันนี้"])
        compoundOnlyFilter.reset()
        for scalar in "สวัสดีวันนี้".unicodeScalars {
            compoundOnlyFilter.appendScalar(scalar, allowError: true, composible: true)
        }
        #expect(compoundOnlyFilter.isExactMatch)
        #expect(compoundOnlyFilter.unlearnWord("สวัสดีวันนี้"))
        #expect(!compoundOnlyFilter.isExactMatch)
        #expect(!compoundOnlyFilter.unlearnWord("nonexistentcompound"))
    }

    @Test("Tier 5 Iter 4 Gap 1: unlearnWord suppresses composable non-base word even after learnWord or userWords init")
    func unlearnWordSuppressesComposableUserWord() throws {
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let word = "สวัสดีวันนี้"

        // Case 1: learnWord -> unlearnWord -> re-learn -> unlearnWord
        let filter = TrieFilter(words: thWords)
        #expect(filter.learnWord(word))
        #expect(filter.unlearnWord(word))
        #expect(!filter.unlearnWord(word))

        for allowError in [true, false] {
            filter.reset()
            for scalar in word.unicodeScalars {
                filter.appendScalar(scalar, allowError: allowError, composible: true)
            }
            #expect(!filter.isExactMatch, "Expected \(word) to stay suppressed (allowError=\(allowError))")
            #expect(filter.bestMatch != word)
        }

        // Re-learning clears suppression and restores exact match
        #expect(filter.learnWord(word))
        for allowError in [true, false] {
            filter.reset()
            for scalar in word.unicodeScalars {
                filter.appendScalar(scalar, allowError: allowError, composible: true)
            }
            #expect(filter.isExactMatch, "Expected re-learned \(word) to match (allowError=\(allowError))")
            #expect(filter.bestMatch == word)
        }

        // Re-unlearning suppresses again
        #expect(filter.unlearnWord(word))
        for allowError in [true, false] {
            filter.reset()
            for scalar in word.unicodeScalars {
                filter.appendScalar(scalar, allowError: allowError, composible: true)
            }
            #expect(!filter.isExactMatch, "Expected re-unlearned \(word) to stay suppressed (allowError=\(allowError))")
            #expect(filter.bestMatch != word)
        }

        // Case 2: initialized via userWords -> unlearnWord
        let preloaded = TrieFilter(words: thWords, userWords: [word])
        #expect(preloaded.unlearnWord(word))
        for allowError in [true, false] {
            preloaded.reset()
            for scalar in word.unicodeScalars {
                preloaded.appendScalar(scalar, allowError: allowError, composible: true)
            }
            #expect(!preloaded.isExactMatch, "Expected userWords-preloaded \(word) to stay suppressed after unlearnWord (allowError=\(allowError))")
            #expect(preloaded.bestMatch != word)
        }
    }

    @Test("M1.85 F12: TrieFilter containsBaseWord & containsExactSingleWord are non-mutating and respect suppression")
    func trieFilterNonMutatingSingleWordLookups() {
        let filter = TrieFilter(words: ["google", "hello"], userWords: ["figcraft"])
        filter.appendScalar("g")
        filter.appendScalar("o")
        #expect(filter.isExactPrefixMatch)

        #expect(filter.containsBaseWord("google"))
        #expect(filter.containsBaseWord("GOOGLE"))
        #expect(!filter.containsBaseWord("figcraft"))
        #expect(filter.containsExactSingleWord("figcraft"))
        #expect(!filter.containsExactSingleWord("unknown"))
        // Must not disturb active DP prefix state
        #expect(filter.isExactPrefixMatch)

        #expect(filter.unlearnWord("google"))
        #expect(!filter.containsBaseWord("google"))
        #expect(!filter.containsExactSingleWord("google"))
    }

    @Test("M1.85 F12: AutoLearnValidator rejects cross-layout poison, Thai/English hygiene violations, and existing words")
    func autoLearnValidatorHygieneAndPoisonRejection() throws {
        let thFilter = TrieFilter(words: ["สวัสดี", "พัด", "บน"])
        let enFilter = TrieFilter(words: ["google", "app", "hello"])
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-autolearn-val-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let thDict = try UserDictionary(fileURL: tempDir.appendingPathComponent("user.th.txt"))
        let enDict = try UserDictionary(fileURL: tempDir.appendingPathComponent("user.en.txt"))
        try enDict.learnWord("existingcustom")
        try thDict.learnWord("คำผู้ใช้")

        // Cross-layout poison rejection
        #expect(AutoLearnValidator.validate(
            candidate: "เนนเสำ",
            language: .thai,
            thaiFilter: thFilter,
            englishFilter: enFilter
        ) == .rejected(.crossLayoutDictionaryCollision))
        #expect(AutoLearnValidator.validate(
            candidate: "ฟยย",
            language: .thai,
            thaiFilter: thFilter,
            englishFilter: enFilter
        ) == .rejected(.crossLayoutDictionaryCollision))
        #expect(AutoLearnValidator.validate(
            candidate: "ryf",
            language: .english,
            thaiFilter: thFilter,
            englishFilter: enFilter
        ) == .rejected(.crossLayoutDictionaryCollision))
        #expect(AutoLearnValidator.validate(
            candidate: "[o",
            language: .english,
            thaiFilter: thFilter,
            englishFilter: enFilter
        ) == .rejected(.invalidLength))
        #expect(AutoLearnValidator.validate(
            candidate: "[o",
            language: .thai,
            thaiFilter: thFilter,
            englishFilter: enFilter
        ) == .rejected(.invalidLength))

        // Thai hygiene rejection
        #expect(AutoLearnValidator.validate(candidate: "เเม่", language: .thai, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidThaiStructure))
        #expect(AutoLearnValidator.validate(candidate: "ถถถ", language: .thai, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidThaiStructure))
        #expect(AutoLearnValidator.validate(candidate: "ถถถถ", language: .thai, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidThaiStructure))
        #expect(AutoLearnValidator.validate(candidate: "ก\u{200B}ขค", language: .thai, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.emptyOrWhitespace))
        #expect(AutoLearnValidator.validate(candidate: "๑๒๓", language: .thai, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidScript))
        #expect(AutoLearnValidator.validate(candidate: "\u{0E48}กก", language: .thai, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidThaiStructure))
        #expect(AutoLearnValidator.validate(candidate: "\u{0E31}กก", language: .thai, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidThaiStructure))
        #expect(AutoLearnValidator.validate(candidate: "\u{0E34}กก", language: .thai, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidThaiStructure))
        #expect(AutoLearnValidator.validate(candidate: "฿กก", language: .thai, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidScript))
        #expect(AutoLearnValidator.validate(candidate: "กก", language: .thai, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidLength))

        // English hygiene: rejects short, overlong, pure numeric, punctuation, and alphanumeric cross-layout poison;
        // accepts safe alphanumeric English identifiers with >= 1 letter (e.g. v2ray, gpt5, ipv6).
        #expect(AutoLearnValidator.validate(candidate: "ok", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidLength))
        #expect(AutoLearnValidator.validate(candidate: String(repeating: "a", count: 25), language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidLength))
        #expect(AutoLearnValidator.validate(candidate: "5555", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidScript))
        #expect(AutoLearnValidator.validate(candidate: "1234", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidScript))
        #expect(AutoLearnValidator.validate(candidate: "v2ray", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .accepted(normalizedWord: "v2ray", language: .english))
        #expect(AutoLearnValidator.validate(candidate: "V2ray", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .accepted(normalizedWord: "v2ray", language: .english))
        #expect(AutoLearnValidator.validate(candidate: "GPT5", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .accepted(normalizedWord: "gpt5", language: .english))
        #expect(AutoLearnValidator.validate(candidate: "5ga", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .accepted(normalizedWord: "5ga", language: .english))
        #expect(AutoLearnValidator.validate(candidate: "/stop", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidScript))
        #expect(AutoLearnValidator.validate(candidate: "a-b", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.invalidScript))
        #expect(AutoLearnValidator.validate(candidate: "foo bar", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.emptyOrWhitespace))

        // Alphanumeric cross-layout poison ("4k8" -> "ภาค" on Kedmanee) is still blocked
        let thWithPhak = TrieFilter(words: ["ภาค", "สวัสดี"])
        #expect(AutoLearnValidator.validate(candidate: "4k8", language: .english, thaiFilter: thWithPhak, englishFilter: enFilter) == .rejected(.crossLayoutDictionaryCollision))

        // Already known in base or user dictionary
        #expect(AutoLearnValidator.validate(candidate: "hello", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .rejected(.alreadyKnownInTarget))
        #expect(AutoLearnValidator.validate(candidate: "existingcustom", language: .english, thaiFilter: thFilter, englishFilter: enFilter, thaiUserDictionary: thDict, englishUserDictionary: enDict) == .rejected(.alreadyKnownInTarget))
        #expect(AutoLearnValidator.validate(candidate: "คำผู้ใช้", language: .thai, thaiFilter: thFilter, englishFilter: enFilter, thaiUserDictionary: thDict, englishUserDictionary: enDict) == .rejected(.alreadyKnownInTarget))

        // Clean novel words succeed and normalize
        #expect(AutoLearnValidator.validate(candidate: "Tidaltype", language: .english, thaiFilter: thFilter, englishFilter: enFilter) == .accepted(normalizedWord: "tidaltype", language: .english))
        #expect(AutoLearnValidator.validate(candidate: "ไทดัลไทป์", language: .thai, thaiFilter: thFilter, englishFilter: enFilter) == .accepted(normalizedWord: "ไทดัลไทป์", language: .thai))
    }

    @Test("M1.85 F12: AutoLearnManager enforces 256-entry bounded LRU eviction")
    func autoLearnManagerBoundedLRU() {
        let thFilter = TrieFilter(words: ["สวัสดี"])
        let enFilter = TrieFilter(words: ["hello"])
        let manager = AutoLearnManager(confirmationThreshold: 2, maxEntries: 256)

        func confirmOnce(_ word: String) {
            #expect(manager.stageFromManualConvert(
                candidate: word,
                language: .english,
                thaiFilter: thFilter,
                englishFilter: enFilter
            ))
            #expect(manager.finalizeStagedIfReady(thaiFilter: thFilter, englishFilter: enFilter) == nil)
        }

        for index in 0..<256 {
            let suffix = String(format: "%c%c%c", 97 + (index / 676) % 26, 97 + (index / 26) % 26, 97 + (index % 26))
            confirmOnce("word\(suffix)")
        }
        #expect(manager.trackedEntryCount == 256)
        #expect(manager.confirmationCount(for: "wordaaa", language: .english) == 1)

        // Insert 257th unique word -> evicts oldest ("wordaaa")
        confirmOnce("extranewword")
        #expect(manager.trackedEntryCount == 256)
        #expect(manager.confirmationCount(for: "wordaaa", language: .english) == 0)
        #expect(manager.confirmationCount(for: "extranewword", language: .english) == 1)

        // Re-confirming evicted word only produces count 1 (not promoted)
        confirmOnce("wordaaa")
        #expect(manager.confirmationCount(for: "wordaaa", language: .english) == 1)
        #expect(!enFilter.containsExactSingleWord("wordaaa"))
    }

    @Test("UserDictionary.learnWords and TrieFilter.learnWords batch-add with single write, deduplication, and atomic rollback")
    func batchLearnWordsAndRollback() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-batch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let fileURL = tmpDir.appendingPathComponent("user_en.txt")
        let dict = try UserDictionary(fileURL: fileURL)

        // Empty / whitespace-only batch must not create file on disk
        let emptyAdded = try dict.learnWords(["", "   ", "\n"])
        #expect(emptyAdded.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // Batch normalizes, deduplicates within batch, preserves order, and writes once
        let added1 = try dict.learnWords([" Alpha ", "beta", "ALPHA", "", "gamma", "Beta"])
        #expect(added1 == ["alpha", "beta", "gamma"])
        #expect(dict.allWords() == ["alpha", "beta", "gamma"])
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        let firstAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let firstInode = (firstAttrs[.systemFileNumber] as? NSNumber)?.uint64Value

        // All-duplicate batch must be a no-op with zero disk rewrite (inode unchanged)
        let dupAdded = try dict.learnWords(["alpha", "BETA", "gamma"])
        #expect(dupAdded.isEmpty)
        let secondAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let secondInode = (secondAttrs[.systemFileNumber] as? NSNumber)?.uint64Value
        #expect(firstInode == secondInode)

        // Mixed existing + new batch persists only new words in order and reloads identically
        let added2 = try dict.learnWords(["beta", "delta", "DELTA", "epsilon"])
        #expect(added2 == ["delta", "epsilon"])
        let reloaded = try UserDictionary(fileURL: fileURL)
        #expect(reloaded.allWords() == ["alpha", "beta", "gamma", "delta", "epsilon"])

        // Rollback on disk persistence failure leaves in-memory state untouched
        let failingURL = tmpDir.appendingPathComponent("occupied-as-dir", isDirectory: true)
        let failingDict = try UserDictionary(fileURL: failingURL)
        try FileManager.default.createDirectory(at: failingURL, withIntermediateDirectories: true)
        var didThrow = false
        do {
            _ = try failingDict.learnWords(["zeta", "eta"])
        } catch {
            didThrow = true
        }
        #expect(didThrow)
        #expect(failingDict.allWords().isEmpty)
        #expect(!failingDict.contains("zeta"))

        // TrieFilter.learnWords matches learnWord semantics in one rebuild (new user words + unsuppressed base + composed)
        let filter = TrieFilter(words: ["baseword", "กข", "คง"])
        #expect(filter.unlearnWord("baseword"))
        #expect(filter.unlearnWord("กขคง"))
        #expect(!filter.containsExactSingleWord("baseword"))

        let learned = filter.learnWords([" BaseWord ", "customone", "CUSTOMONE", "", "customtwo", "กขคง"])
        #expect(learned == ["baseword", "customone", "customtwo", "กขคง"])
        #expect(filter.containsExactSingleWord("baseword"))
        #expect(filter.containsExactSingleWord("customone"))
        #expect(filter.containsExactSingleWord("customtwo"))
        for s in "กขคง".unicodeScalars {
            filter.appendScalar(s, allowError: false, composible: true)
        }
        #expect(filter.isExactMatch)
    }

    @Test("BAN-83: CorrectionDecider converts repeated Thai laugh ถ{3,} -> 5{3,} at word boundary keeping Thai layout")
    func thaiLaughNumericReplacementRule() {
        let thFilter = TrieFilter(words: ["สวัสดี", "รถถัง"])
        let enFilter = TrieFilter(words: ["hello"])
        let decider = CorrectionDecider()

        func decide(raw: String, english: String, lang: Language = .thai, atWordBoundary: Bool) -> CorrectionDecision {
            thFilter.reset()
            enFilter.reset()
            for s in raw.unicodeScalars {
                thFilter.appendScalar(s, allowError: true, composible: true)
            }
            for s in english.unicodeScalars {
                enFilter.appendScalar(s, allowError: true, composible: false)
            }
            return decider.decide(
                thaiFilter: thFilter,
                englishFilter: enFilter,
                currentLanguage: lang,
                rawBuffer: raw,
                thaiBuffer: raw,
                englishBuffer: english,
                prefixWhitelist: [],
                atWordBoundary: atWordBoundary
            )
        }

        // At word boundary in Thai mode: 3+ repeated ถ converts to matching-length 5s and stays .thai
        #expect(decide(raw: "ถถถ", english: "555", atWordBoundary: true) == .switchAndReplace(target: .thai, original: "ถถถ", replacement: "555"))
        #expect(decide(raw: "ถถถถ", english: "5555", atWordBoundary: true) == .switchAndReplace(target: .thai, original: "ถถถถ", replacement: "5555"))
        #expect(decide(raw: "ถถถถถถ", english: "555555", atWordBoundary: true) == .switchAndReplace(target: .thai, original: "ถถถถถถ", replacement: "555555"))
        #expect(decide(raw: "(ถถถถ", english: "Z5555", atWordBoundary: true) == .switchAndReplace(target: .thai, original: "(ถถถถ", replacement: "(5555"))
        #expect(decide(raw: "(ถถถถ)", english: "Z5555X", atWordBoundary: true) == .switchAndReplace(target: .thai, original: "(ถถถถ)", replacement: "(5555)"))
        #expect(decide(raw: "\"ถถถถ\"", english: "W5555W", atWordBoundary: true) == .switchAndReplace(target: .thai, original: "\"ถถถถ\"", replacement: "\"5555\""))
        #expect(decide(raw: "ถถถถ)", english: "5555X", atWordBoundary: true) == .switchAndReplace(target: .thai, original: "ถถถถ)", replacement: "5555)"))
        #expect(decide(raw: "ถถถถ.", english: "5555\"", atWordBoundary: true) == .switchAndReplace(target: .thai, original: "ถถถถ.", replacement: "5555."))
        #expect(decide(raw: "ถถถถ,", english: "5555}", atWordBoundary: true) == .switchAndReplace(target: .thai, original: "ถถถถ,", replacement: "5555,"))
        #expect(decide(raw: "ถถถถ?", english: "5555M", atWordBoundary: true) == .switchAndReplace(target: .thai, original: "ถถถถ?", replacement: "5555?"))
        #expect(decide(raw: "ถถถถ!", english: "5555!", atWordBoundary: true) == .switchAndReplace(target: .thai, original: "ถถถถ!", replacement: "5555!"))

        // Mid-word (before word boundary): never splits prematurely
        #expect(decide(raw: "ถถถ", english: "555", atWordBoundary: false) == .none)
        #expect(decide(raw: "ถถถถ", english: "5555", atWordBoundary: false) == .none)

        // Shorter than 3 chars or mixed characters or English mode: untouched
        #expect(decide(raw: "ถถ", english: "55", atWordBoundary: true) == .none)
        #expect(decide(raw: "ถถถา", english: "555k", atWordBoundary: true) == .none)
        #expect(decide(raw: "5555", english: "5555", lang: .english, atWordBoundary: true) == .none)

        // Explicit user-learned "ถถถถ" is respected if manually added to Thai dictionary
        _ = thFilter.learnWord("ถถถถ")
        #expect(decide(raw: "ถถถถ", english: "5555", atWordBoundary: true) == .none)
    }

    @Test("BAN-83: AutoLearnManager persists confirmation counts across restart, clears on promotion/undo, and quarantines corrupt state")
    func autoLearnManagerPersistenceAndCorruptQuarantine() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-autolearn-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let stateURL = tmpDir.appendingPathComponent("auto-learn-state.json")
        let enDictURL = tmpDir.appendingPathComponent("user.en.txt")
        let enDict = try UserDictionary(fileURL: enDictURL)
        let thFilter = TrieFilter(words: ["สวัสดี"])
        let enFilter = TrieFilter(words: ["hello"])

        // Session 1: confirm "v2ray" and "gpt5" once -> persisted to disk
        let mgr1 = AutoLearnManager(confirmationThreshold: 2, storageURL: stateURL)
        #expect(mgr1.stageFromManualConvert(candidate: "v2ray", language: .english, thaiFilter: thFilter, englishFilter: enFilter, englishUserDictionary: enDict))
        #expect(mgr1.finalizeStagedIfReady(thaiFilter: thFilter, englishFilter: enFilter, englishUserDictionary: enDict) == nil)
        #expect(mgr1.stageFromManualConvert(candidate: "gpt5", language: .english, thaiFilter: thFilter, englishFilter: enFilter, englishUserDictionary: enDict))
        #expect(mgr1.finalizeStagedIfReady(thaiFilter: thFilter, englishFilter: enFilter, englishUserDictionary: enDict) == nil)
        #expect(FileManager.default.fileExists(atPath: stateURL.path))

        // Session 2 (simulated app restart): reloads counts from disk; 2nd confirmation promotes "v2ray"
        let mgr2 = AutoLearnManager(confirmationThreshold: 2, storageURL: stateURL)
        #expect(mgr2.confirmationCount(for: "v2ray", language: .english) == 1)
        #expect(mgr2.confirmationCount(for: "gpt5", language: .english) == 1)
        #expect(mgr2.stageFromManualConvert(candidate: "v2ray", language: .english, thaiFilter: thFilter, englishFilter: enFilter, englishUserDictionary: enDict))
        let promoted = mgr2.finalizeStagedIfReady(thaiFilter: thFilter, englishFilter: enFilter, englishUserDictionary: enDict)
        #expect(promoted?.word == "v2ray")
        #expect(promoted?.language == .english)
        #expect(enDict.contains("v2ray"))
        #expect(mgr2.confirmationCount(for: "v2ray", language: .english) == 0)

        // Undo clears persisted count for "gpt5"
        mgr2.handleUndo(word: "gpt5", language: .english)

        // Session 3: verifies promoted "v2ray" and undone "gpt5" are both absent from persisted state
        let mgr3 = AutoLearnManager(confirmationThreshold: 2, storageURL: stateURL)
        #expect(mgr3.confirmationCount(for: "v2ray", language: .english) == 0)
        #expect(mgr3.confirmationCount(for: "gpt5", language: .english) == 0)

        // Corrupt JSON file is quarantined to *.corrupt-<epoch> rather than silently dropped
        try Data("{corrupt json".utf8).write(to: stateURL)
        let mgr4 = AutoLearnManager(confirmationThreshold: 2, storageURL: stateURL)
        #expect(mgr4.trackedEntryCount == 0)
        #expect(!FileManager.default.fileExists(atPath: stateURL.path))
        let dirItems = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path)
        #expect(dirItems.contains { $0.hasPrefix("auto-learn-state.json.corrupt-") })

        // Invalid lexical entries in persisted JSON are filtered out on load (never consume LRU slots)
        let dirtyJSON = """
        {
          "version": 1,
          "entries": [
            {"word": "5555", "language": "english", "count": 1},
            {"word": "ถถถถ", "language": "thai", "count": 1},
            {"word": "x", "language": "english", "count": 1},
            {"word": "ipv6", "language": "english", "count": 1}
          ]
        }
        """
        try Data(dirtyJSON.utf8).write(to: stateURL)
        let mgr5 = AutoLearnManager(confirmationThreshold: 2, storageURL: stateURL)
        #expect(mgr5.trackedEntryCount == 1)
        #expect(mgr5.confirmationCount(for: "ipv6", language: .english) == 1)
        #expect(mgr5.confirmationCount(for: "5555", language: .english) == 0)
        #expect(mgr5.confirmationCount(for: "ถถถถ", language: .thai) == 0)
        mgr5.clearPendingEntry(word: "ipv6", language: .english)
        #expect(mgr5.trackedEntryCount == 0)

        // Future schema version (> currentSchemaVersion) is preserved untouched — never quarantined or overwritten
        let futureData = Data("{\"version\": 99, \"entries\": [{\"word\": \"futureword\", \"count\": 1}]}".utf8)
        try futureData.write(to: stateURL)
        let mgr6 = AutoLearnManager(confirmationThreshold: 2, storageURL: stateURL)
        #expect(mgr6.trackedEntryCount == 0)
        #expect(mgr6.stageFromManualConvert(candidate: "k3sdev", language: .english, thaiFilter: thFilter, englishFilter: enFilter, englishUserDictionary: enDict))
        #expect(mgr6.finalizeStagedIfReady(thaiFilter: thFilter, englishFilter: enFilter, englishUserDictionary: enDict) == nil)
        #expect(FileManager.default.fileExists(atPath: stateURL.path))
        #expect(try Data(contentsOf: stateURL) == futureData)
    }
}

private func zip3<A: Sequence, B: Sequence, C: Sequence>(
    _ a: A,
    _ b: B,
    _ c: C
) -> [(A.Element, B.Element, C.Element)] {
    var iterA = a.makeIterator()
    var iterB = b.makeIterator()
    var iterC = c.makeIterator()
    var result: [(A.Element, B.Element, C.Element)] = []
    while let va = iterA.next(), let vb = iterB.next(), let vc = iterC.next() {
        result.append((va, vb, vc))
    }
    return result
}
