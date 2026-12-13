import Foundation
import LangEngine
import LayoutKit
import Testing

@Suite("Tier 3 — F1..F8 + F24 Pairwise Engine & Layout Combinations")
struct Tier3EngineLayoutPairsTests {
    private func feed(_ text: String, into filter: TrieFilter, allowError: Bool = true, composible: Bool = false) {
        for scalar in text.unicodeScalars {
            filter.appendScalar(scalar, allowError: allowError, composible: composible)
        }
    }

    @Test("F1+F3/T3: TrieFilter uses keyboard adjacency costs to rank close matches under decider thresholds", .tags(.m1, .tier3))
    func f01_f03_trieFilterUsesKeyboardAdjacencyToRankCloseMatch() {
        let config = EngineConfig()
        let closeFilter = TrieFilter(words: ["apple"], config: config)
        feed("applr", into: closeFilter, allowError: true)
        #expect(closeFilter.isCloseMatch)
        #expect(closeFilter.bestMatch == "apple")
        #expect(closeFilter.bestDistance == 0.5)

        let distantFilter = TrieFilter(words: ["apple"], config: config)
        feed("applz", into: distantFilter, allowError: true)
        #expect(!distantFilter.isCloseMatch)

        let thaiWrong = TrieFilter(words: ["สวัสดี"], config: config)
        feed("้ำสสน", into: thaiWrong, allowError: true)
        let enTypo = TrieFilter(words: ["hello"], config: config)
        feed("hellp", into: enTypo, allowError: true)
        let decision = CorrectionDecider(config: config).decide(
            thaiFilter: thaiWrong,
            englishFilter: enTypo,
            currentLanguage: .thai,
            rawBuffer: "้ำสสน",
            thaiBuffer: "้ำสสน",
            englishBuffer: "hellp",
            prefixWhitelist: [],
            atWordBoundary: true
        )
        #expect(decision == .switchAndReplace(target: .english, original: "้ำสสน", replacement: "hello"))
    }

    @Test("F1+F2/T3: Incremental trie compound composes, backtracks via removeLast, and restores on re-append", .tags(.m1, .tier3))
    func f01_f02_incrementalTrieCompoundComposesAndBacktracksViaRemoveLast() {
        let thaiFilter = TrieFilter(words: ["สวัสดี", "ครับ"])
        let englishFilter = TrieFilter(words: ["hello"])

        feed("สวัสดีครั", into: thaiFilter, allowError: true, composible: true)
        #expect(thaiFilter.isExactPrefixMatch)
        #expect(!thaiFilter.isExactMatch)

        thaiFilter.appendScalar("บ", allowError: true, composible: true)
        #expect(thaiFilter.isExactMatch)
        #expect(thaiFilter.bestMatch == "สวัสดีครับ")
        #expect(thaiFilter.bestDistance == 0.0)

        thaiFilter.removeLast()
        #expect(!thaiFilter.isExactMatch)

        thaiFilter.appendScalar("บ", allowError: true, composible: true)
        feed("l;ylfu8iy[", into: englishFilter, allowError: true, composible: false)
        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "l;ylfu8iy[",
            thaiBuffer: "สวัสดีครับ",
            englishBuffer: "l;ylfu8iy[",
            prefixWhitelist: []
        )
        #expect(decision == .switchAndReplace(target: .thai, original: "l;ylfu8iy[", replacement: "สวัสดีครับ"))
    }

    @Test("F1+F4/T3: Leading open-quote zero-delete propagates through TrieFilter and CorrectionDecider", .tags(.m1, .tier3))
    func f01_f04_leadingQuoteZeroDeletePropagatesThroughCorrectionDecider() {
        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        feed("\"สวัสดี", into: thaiFilter, allowError: true)
        feed("\"l;ylfu", into: englishFilter, allowError: true)
        #expect(thaiFilter.bestDistance == 0.0)

        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "\"l;ylfu",
            thaiBuffer: "\"สวัสดี",
            englishBuffer: "\"l;ylfu",
            prefixWhitelist: []
        )
        #expect(decision == .switchAndReplace(target: .thai, original: "\"l;ylfu", replacement: "\"สวัสดี"))
    }

    @Test("F1+F5/T3: Prefix whitelist suppresses mid-word switch while yielding to exact match at boundary", .tags(.m1, .tier3))
    func f01_f05_prefixWhitelistSuppressesMidWordButYieldsAtWordBoundary() {
        let thaiPre = LayoutMapper().translateString("pre", from: .usQwerty, to: .thaiKedmanee)
        let thaiFilter = TrieFilter(words: [thaiPre])
        let englishFilter = TrieFilter(words: ["hello"])
        feed(thaiPre, into: thaiFilter)
        feed("pre", into: englishFilter)
        let decider = CorrectionDecider()

        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "pre",
            thaiBuffer: thaiPre,
            englishBuffer: "pre",
            prefixWhitelist: ["pre"],
            atWordBoundary: false
        ) == .none)

        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "pre",
            thaiBuffer: thaiPre,
            englishBuffer: "pre",
            prefixWhitelist: [],
            atWordBoundary: false
        ) == .switchAndReplace(target: .thai, original: "pre", replacement: thaiPre))

        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "pre",
            thaiBuffer: thaiPre,
            englishBuffer: "pre",
            prefixWhitelist: ["pre"],
            atWordBoundary: true
        ) == .switchAndReplace(target: .thai, original: "pre", replacement: thaiPre))
    }

    @Test("F1+F6/T3: Staged UserDictionary commit and TrieFilter learnWord replay active buffer", .tags(.m1, .tier3))
    func f01_f06_stagedUserDictCommitAndTrieLearnReplayActiveBuffer() throws {
        let dict = try UserDictionary(fileURL: nil)
        let trie = TrieFilter(words: ["hello"])
        feed("tidaltype", into: trie)
        #expect(!trie.isExactMatch)

        let token = dict.stageLearning("TidalType")
        #expect(!trie.isExactMatch)

        #expect(try dict.commitLearning(token))
        for word in dict.allWords() {
            _ = trie.learnWord(word)
        }
        #expect(trie.isExactMatch)
        #expect(trie.bestMatch == "tidaltype")

        #expect(trie.unlearnWord("tidaltype"))
        #expect(!trie.isExactMatch)
    }

    @Test("F2+F7/T3: LayoutMapper translates unspaced QWERTY keystrokes into Thai compound match", .tags(.m1, .tier3))
    func f02_f07_layoutMapperTranslatesUnspacedQwertyIntoThaiCompound() {
        let raw = "[hkofu"
        let thaiTranslated = LayoutMapper().translateString(raw, from: .usQwerty, to: .thaiKedmanee)
        #expect(thaiTranslated == "บ้านดี")

        let thaiFilter = TrieFilter(words: ["บ้าน", "ดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        feed(thaiTranslated, into: thaiFilter, allowError: true, composible: true)
        feed(raw, into: englishFilter, allowError: true, composible: false)

        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: raw,
            thaiBuffer: thaiTranslated,
            englishBuffer: raw,
            prefixWhitelist: []
        )
        #expect(decision == .switchAndReplace(target: .thai, original: raw, replacement: "บ้านดี"))
    }

    @Test("F3+F8/T3: KeyboardDistanceModel derives adjacency directly from layout-specific coordinates", .tags(.m1, .tier3))
    func f03_f08_distanceModelDerivesAdjacencyFromSpecificLayoutCoords() {
        let dvorak = KeyboardDistanceModel(layout: .dvorak)
        #expect(dvorak.distance(from: "o", to: "e") == 0.5)
        #expect(dvorak.distance(from: "e", to: "r") == 1.0)

        let pattachote = KeyboardDistanceModel(layout: .thaiPattachote)
        #expect(pattachote.distance(from: "ท", to: "ง") == 0.5)
    }

    @Test("F4+F5/T3: Leading open parenthesis preserves prefix whitelist suppression before boundary", .tags(.m1, .tier3))
    func f04_f05_leadingOpenParenPreservesPrefixWhitelistSuppression() {
        let thaiPre = LayoutMapper().translateString("pre", from: .usQwerty, to: .thaiKedmanee)
        let thaiFilter = TrieFilter(words: [thaiPre])
        let englishFilter = TrieFilter(words: ["hello"])
        feed("(\(thaiPre)", into: thaiFilter, allowError: true)
        feed("(pre", into: englishFilter, allowError: true)

        let decider = CorrectionDecider()
        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "(pre",
            thaiBuffer: "(\(thaiPre)",
            englishBuffer: "(pre",
            prefixWhitelist: ["pre"],
            atWordBoundary: false
        ) == .none)

        #expect(decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "(pre",
            thaiBuffer: "(\(thaiPre)",
            englishBuffer: "(pre",
            prefixWhitelist: [],
            atWordBoundary: false
        ) == .switchAndReplace(target: .thai, original: "(pre", replacement: "(\(thaiPre)"))
    }

    @Test("F6+F24/T3: Imported user dictionary feeds TrieFilter and persists unlearn without mutating source", .tags(.m1, .tier3))
    func f06_f24_userDictImportFeedsTrieAndPersistsUnlearnReadOnlySource() throws {
        try TempWorkspace.withDirectory(prefix: "tidaltype-t3-f6-f24") { workspace in
            let sourceURL = try workspace.writeFile(relativePath: "source/user.th.txt", content: "ทดสอบ\nไทดัล\n")
            let sourceBefore = try Data(contentsOf: sourceURL)
            let appDictURL = workspace.directoryURL.appendingPathComponent("app/user.th.txt")

            let imported = try WordlistLoader.loadLines(from: sourceURL)
            let appDict = try UserDictionary(fileURL: appDictURL)
            for word in imported {
                _ = try appDict.learnWord(word)
            }

            let thaiFilter = TrieFilter(words: [], userWords: appDict.allWords())
            let englishFilter = TrieFilter(words: ["hello"])
            feed("ทดสอบ", into: thaiFilter)
            feed("mflv[", into: englishFilter)

            let decision = CorrectionDecider().decide(
                thaiFilter: thaiFilter,
                englishFilter: englishFilter,
                currentLanguage: .english,
                rawBuffer: "mflv[",
                thaiBuffer: "ทดสอบ",
                englishBuffer: "mflv[",
                prefixWhitelist: []
            )
            #expect(decision == .switchAndReplace(target: .thai, original: "mflv[", replacement: "ทดสอบ"))

            #expect(try appDict.unlearnWord("ทดสอบ"))
            #expect(thaiFilter.unlearnWord("ทดสอบ"))
            let reloaded = try UserDictionary(fileURL: appDictURL)
            #expect(reloaded.allWords() == ["ไทดัล"])
            #expect(try Data(contentsOf: sourceURL) == sourceBefore)
        }
    }

    @Test("F7+F8/T3: Physical keycode mapping and CapsLock shift inversion span all four layouts", .tags(.m1, .tier3))
    func f07_f08_crossLayoutKeycodeAndCapsInvertAcrossAllFourLayouts() throws {
        let mapper = LayoutMapper()
        let kc = try #require(mapper.keyCode(for: "a", in: .usQwerty))
        #expect(mapper.scalar(forKeyCode: kc.keyCode, isShifted: false, in: .dvorak) == "a")
        #expect(mapper.scalar(forKeyCode: kc.keyCode, isShifted: false, in: .thaiKedmanee) == "ฟ")
        #expect(mapper.scalar(forKeyCode: kc.keyCode, isShifted: false, in: .thaiPattachote) == "้")

        #expect(mapper.translateString("AOEU1", from: .dvorak, to: .thaiKedmanee, invertAlphaShift: true) == "ฟหกด\u{0E45}")
    }
}
