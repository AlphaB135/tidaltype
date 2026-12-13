import Foundation
import LangEngine
import LayoutKit
import Testing

@Suite("Tier 2 — F1..F8 LayoutKit & LangEngine Boundaries")
struct Tier2LanguageEngineTests {
    private func feed(_ text: String, into filter: TrieFilter, allowError: Bool = true, composible: Bool = false) {
        for scalar in text.unicodeScalars {
            filter.appendScalar(scalar, allowError: allowError, composible: composible)
        }
    }

    // MARK: - F1: Incremental Weighted Trie Filter (5 tests)

    @Test("F1/T2: Empty trie and whitespace-only inputs produce no matches", .tags(.m0, .tier2))
    func f01_t2_m0_emptyTrieAndWhitespaceInputProduceNoMatches() {
        let empty = TrieFilter(words: [])
        #expect(empty.wordCount == 0)
        empty.removeLast()
        feed("hello", into: empty)
        #expect(!empty.isExactMatch)
        #expect(!empty.isCloseMatch)
        #expect(!empty.isExactPrefixMatch)
        #expect(empty.bestMatch == nil)
        #expect(empty.bestDistance == .infinity)

        let populated = TrieFilter(words: ["hello"])
        feed("   ", into: populated)
        #expect(!populated.isExactMatch)
        #expect(!populated.isCloseMatch)
        #expect(populated.bestMatch == nil)
    }

    @Test("F1/T2: Oversized 200-scalar input exceeds bound table without crash or false switch", .tags(.m1, .tier2))
    func f01_t2_oversized200ScalarInputExceedsBoundTableWithoutCrash() {
        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["apple", "hello"])
        let longInput = String(repeating: "x", count: 200)
        feed(longInput, into: englishFilter)
        feed(longInput, into: thaiFilter)

        #expect(!englishFilter.isExactMatch)
        #expect(!englishFilter.isCloseMatch)
        #expect(englishFilter.bestMatch == nil)

        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: longInput,
            thaiBuffer: longInput,
            englishBuffer: longInput,
            prefixWhitelist: []
        )
        #expect(decision == .none)

        let mixedDecision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "l;ส",
            thaiBuffer: "สวัสดี",
            englishBuffer: "l;ส",
            prefixWhitelist: []
        )
        #expect(mixedDecision == .none)
    }

    @Test("F1/T2: Zero-width scalars do not match or corrupt exact words", .tags(.m1, .tier2))
    func f01_t2_zeroWidthCharsDoNotMatchOrCorruptExactWords() {
        let english = TrieFilter(words: ["hello"])
        feed("he\u{200B}llo", into: english)
        #expect(!english.isExactMatch)
        #expect(!english.isCloseMatch)
        #expect(english.bestMatch == nil)

        let thai = TrieFilter(words: ["สวัสดี"])
        feed("สวั\u{FEFF}สดี", into: thai)
        #expect(!thai.isExactMatch)
        #expect(!thai.isCloseMatch)
        #expect(thai.bestMatch == nil)
    }

    @Test("F1/T2: Quota boundary uses strict less-than comparison", .tags(.m1, .tier2))
    func f01_t2_quotaStrictLessThanBoundaryExactVsJustOutside() {
        // Default quota = 0.12 -> for 5-char "hello", threshold = 0.60.
        // "hellp" has adj-col cost 0.5 < 0.60; "helll" has adj-row cost 0.7 >= 0.60.
        let closeFilter = TrieFilter(words: ["hello"], config: EngineConfig(quota: 0.12))
        feed("hellp", into: closeFilter, allowError: true)
        #expect(closeFilter.isCloseMatch)
        #expect(closeFilter.bestMatch == "hello")

        let outsideDefault = TrieFilter(words: ["hello"], config: EngineConfig(quota: 0.12))
        feed("helll", into: outsideDefault, allowError: true)
        #expect(!outsideDefault.isCloseMatch)

        // Exact binary-representable boundary: distance("a", "s") = 0.5; length = 2 -> 0.25 * 2 = 0.50.
        let exactBoundary = TrieFilter(words: ["as"], config: EngineConfig(quota: 0.25))
        feed("aa", into: exactBoundary, allowError: true)
        #expect(!exactBoundary.isCloseMatch)

        let justInside = TrieFilter(words: ["as"], config: EngineConfig(quota: 0.251))
        feed("aa", into: justInside, allowError: true)
        #expect(justInside.isCloseMatch)
        #expect(justInside.bestMatch == "as")
    }

    @Test("F1/T2: Epsilon strict less-than and allowError false boundaries hold", .tags(.m1, .tier2))
    func f01_t2_epsilonStrictLessThanAndAllowErrorFalseBoundary() {
        let belowEpsilon = FixedCharacterDistanceProvider(
            overrides: [
                FixedCharacterDistanceProvider.ScalarPair("e", "a"): 5e-7,
                FixedCharacterDistanceProvider.ScalarPair("a", "e"): 5e-7,
            ]
        )
        let exactFilter = TrieFilter(words: ["catty"], config: EngineConfig(), distanceProvider: belowEpsilon)
        feed("cetty", into: exactFilter, allowError: true)
        #expect(exactFilter.isExactMatch)
        #expect(exactFilter.isCloseMatch)
        #expect(exactFilter.bestMatch == "catty")

        let aboveEpsilon = FixedCharacterDistanceProvider(
            overrides: [
                FixedCharacterDistanceProvider.ScalarPair("e", "a"): 2e-6,
                FixedCharacterDistanceProvider.ScalarPair("a", "e"): 2e-6,
            ]
        )
        let closeOnlyFilter = TrieFilter(words: ["catty"], config: EngineConfig(), distanceProvider: aboveEpsilon)
        feed("cetty", into: closeOnlyFilter, allowError: true)
        #expect(!closeOnlyFilter.isExactMatch)
        #expect(closeOnlyFilter.isCloseMatch)

        let strictExactOnly = TrieFilter(words: ["hello"])
        feed("hellp", into: strictExactOnly, allowError: false)
        #expect(!strictExactOnly.isExactMatch)
        #expect(!strictExactOnly.isCloseMatch)
        #expect(strictExactOnly.bestMatch == nil)
    }

    // MARK: - F2: Compound / Thai No-Space Suffix Composition (5 tests)

    @Test("F2/T2: Thai compound with Sara Am, tone marks, and Mai Han-Akat composes exactly", .tags(.m1, .tier2))
    func f02_t2_thaiCompoundWithSaraAmToneMarksAndMaiHanAkat() {
        let filter = TrieFilter(words: ["น้ำ", "ใส", "ใจ", "จริง"])
        feed("น้ำใสใจจริง", into: filter, allowError: true, composible: true)
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "น้ำใสใจจริง")
        #expect(filter.bestDistance == 0.0)
    }

    @Test("F2/T2: Two-part Thai compound composes across allowError modes only when composible", .tags(.m1, .tier2))
    func f02_t2_twoPartThaiCompoundComposesAcrossAllowErrorModes() {
        let allowErrorFilter = TrieFilter(words: ["ก", "ข"])
        feed("กข", into: allowErrorFilter, allowError: true, composible: true)
        #expect(allowErrorFilter.isExactMatch)
        #expect(allowErrorFilter.bestMatch == "กข")
        #expect(allowErrorFilter.bestDistance == 0.0)

        let exactOnlyFilter = TrieFilter(words: ["ก", "ข"])
        feed("กข", into: exactOnlyFilter, allowError: false, composible: true)
        #expect(exactOnlyFilter.isExactMatch)
        #expect(exactOnlyFilter.bestMatch == "กข")

        let nonComposibleFilter = TrieFilter(words: ["ก", "ข"])
        feed("กข", into: nonComposibleFilter, allowError: true, composible: false)
        #expect(!nonComposibleFilter.isExactMatch)

        let singleUnknown = TrieFilter(words: ["ก", "ข"])
        feed("ค", into: singleUnknown, allowError: true, composible: true)
        #expect(!singleUnknown.isExactMatch)
        #expect(!singleUnknown.isCloseMatch)
        #expect(singleUnknown.bestDistance >= 1.0)

        let exactOnlyUnknown = TrieFilter(words: ["ก", "ข"])
        feed("ค", into: exactOnlyUnknown, allowError: false, composible: true)
        #expect(!exactOnlyUnknown.isExactMatch)
        #expect(exactOnlyUnknown.bestMatch == nil)
    }

    @Test("F2/T2: Zero-width space breaks Thai compound composition", .tags(.m1, .tier2))
    func f02_t2_zeroWidthSpaceBreaksThaiCompoundComposition() {
        let filter = TrieFilter(words: ["รัก", "มาก"])
        feed("รัก\u{200B}มาก", into: filter, allowError: true, composible: true)
        #expect(!filter.isExactMatch)
        #expect(filter.bestMatch == nil)
    }

    @Test("F2/T2: Trailing unknown scalar clears partial compound prefix state", .tags(.m1, .tier2))
    func f02_t2_compoundTrailingUnknownScalarClearsPartialPrefixState() {
        let filter = TrieFilter(words: ["ระบบ", "ทดสอบ"])
        feed("ระบบทด", into: filter, allowError: true, composible: true)
        #expect(filter.isExactPrefixMatch)
        #expect(!filter.isExactMatch)

        filter.appendScalar("z", allowError: true, composible: true)
        #expect(!filter.isExactPrefixMatch)
        #expect(!filter.isExactMatch)
    }

    @Test("F2/T2: Compound with leading open punctuation computes effective length excluding prefix", .tags(.m1, .tier2))
    func f02_t2_compoundWithLeadingOpenPunctuationComputesEffectiveLength() {
        let fourScalar = TrieFilter(words: ["รัก", "ดี"])
        feed("(รักดี", into: fourScalar, allowError: true, composible: true)
        #expect(fourScalar.isExactMatch)
        #expect(fourScalar.bestMatch == "รักดี")
        #expect(fourScalar.bestDistance == 0.0)

        let singleScalarNonCompound = TrieFilter(words: ["รัก", "ดี"])
        feed("(ก", into: singleScalarNonCompound, allowError: true, composible: true)
        #expect(!singleScalarNonCompound.isExactMatch)
        #expect(!singleScalarNonCompound.isCloseMatch)
        #expect(singleScalarNonCompound.bestMatch == nil)

        let twoScalar = TrieFilter(words: ["ก", "ข"])
        feed("(กข", into: twoScalar, allowError: true, composible: true)
        #expect(twoScalar.isExactMatch)
        #expect(twoScalar.bestMatch == "กข")
        #expect(twoScalar.bestDistance == 0.0)
    }

    // MARK: - F3: Keyboard-Adjacency Substitution Cost Model (5 tests)

    @Test("F3/T2: Unmapped space and zero-width scalars fall back to substitution cost", .tags(.m1, .tier2))
    func f03_t2_unmappedSpaceAndZeroWidthScalarsUseSubstitutionCost() {
        let model = KeyboardDistanceModel(layout: .usQwerty)
        #expect(model.distance(from: " ", to: " ") == 0.0)
        #expect(model.distance(from: " ", to: "a") == 1.0)
        #expect(model.distance(from: "\u{200B}", to: "\u{200B}") == 0.0)
        #expect(model.distance(from: "\u{200B}", to: "a") == 1.0)
        #expect(model.distance(from: "Ω", to: "a") == 1.0)
    }

    @Test("F3/T2: ANSI stagger boundary and custom cost capping hold accurately", .tags(.m1, .tier2))
    func f03_t2_ansiStaggerBoundaryAndCustomCostCapping() {
        let model = KeyboardDistanceModel(layout: .usQwerty)
        // Row 0 stagger = 0.0, Row 1 stagger = 1.5; |0.0 - 1.5| = 1.5 > 1.0 -> full substitution 1.0
        #expect(model.distance(from: "`", to: "q") == 1.0)
        // "1" is (0,1) x=1.0, "q" is (1,0) x=1.5 -> |1.0 - 1.5| = 0.5 <= 1.0 -> adjacentRow 0.7
        #expect(model.distance(from: "1", to: "q") == 0.7)
        // "3" is (0,3) x=3.0, "q" is (1,0) x=1.5 -> |3.0 - 1.5| = 1.5 > 1.0 -> 1.0
        #expect(model.distance(from: "3", to: "q") == 1.0)

        let cappedModel = KeyboardDistanceModel(
            layout: .usQwerty,
            costs: KeyboardDistanceCosts(substitution: 1.0, adjacentRow: 0.9, adjacentColumn: 0.5, shifted: 0.5)
        )
        // Adjacent row + shift (0.9 + 0.5 = 1.4) must cap at substitution (1.0).
        #expect(cappedModel.distance(from: "q", to: "A") == 1.0)
    }

    @Test("F3/T2: maxInsertDelete tolerance three accepts two deletions and rejects three", .tags(.m1, .tier2))
    func f03_t2_maxInsertDeleteToleranceThreeExactVsJustOutside() {
        let config = EngineConfig(quota: 1.0, maxInsertDelete: 3)

        let twoDeletes = TrieFilter(words: ["abcdefx", "abcdefy"], config: config)
        feed("abcde", into: twoDeletes, allowError: true)
        #expect(twoDeletes.isCloseMatch)
        #expect(twoDeletes.bestMatch == "abcdefx" || twoDeletes.bestMatch == "abcdefy")

        let threeDeletes = TrieFilter(words: ["abcdefx", "abcdefy"], config: config)
        feed("abcd", into: threeDeletes, allowError: true)
        #expect(!threeDeletes.isCloseMatch)
    }

    @Test("F3/T2: maxDepth boundary gates deep trie expansion", .tags(.m1, .tier2))
    func f03_t2_maxDepthBoundaryGatesDeepTrieExpansion() {
        let shallow = TrieFilter(
            words: ["abcdef", "abcdeg"],
            config: EngineConfig(addDistance: 0.1, quota: 1.0, maxDepth: 0, maxInsertDelete: 3)
        )
        feed("ab", into: shallow, allowError: true)
        #expect(!shallow.isCloseMatch)
        #expect(shallow.bestMatch == nil)

        let deep = TrieFilter(
            words: ["abcdef", "abcdeg"],
            config: EngineConfig(addDistance: 0.1, quota: 1.0, maxDepth: 3, maxInsertDelete: 3)
        )
        feed("ab", into: deep, allowError: true)
        #expect(deep.isCloseMatch)
        #expect(deep.bestMatch == "abcdef" || deep.bestMatch == "abcdeg")
    }

    @Test("F3/T2: CorrectionDecider thresholdMin rejects close match accepted by trie quota", .tags(.m1, .tier2))
    func f03_t2_thresholdMinRejectsCloseMatchAcceptedByTrieQuota() {
        let config = EngineConfig(quota: 0.12, thresholdMin: 0.05, thresholdMax: 0.0)
        let englishFilter = TrieFilter(words: ["hello"], config: config)
        let thaiFilter = TrieFilter(words: ["สวัสดี"], config: config)

        // "hellp" has adj-col cost 0.5 (< 0.12 * 5 = 0.60), so trie accepts it,
        // while normalized distance 0.5 / 5 = 0.10 > thresholdMin (0.05).
        feed("hellp", into: englishFilter, allowError: true)
        feed("้ำสสน", into: thaiFilter, allowError: true)
        #expect(englishFilter.isCloseMatch)

        let decision = CorrectionDecider(config: config).decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .thai,
            rawBuffer: "้ำสสน",
            thaiBuffer: "้ำสสน",
            englishBuffer: "hellp",
            prefixWhitelist: [],
            atWordBoundary: true
        )
        #expect(decision == .none)
    }

    // MARK: - F4: Leading Open-Punctuation / Quote Handling (5 tests)

    @Test("F4/T2: Closing punctuation at index zero incurs delete cost", .tags(.m1, .tier2))
    func f04_t2_closingPunctuationAtIndexZeroIncursDeleteCost() {
        let paren = TrieFilter(words: ["hello"])
        feed(")hello", into: paren, allowError: true)
        #expect(!paren.isExactMatch)
        #expect(!paren.isCloseMatch)
        #expect(paren.bestDistance >= 1.0)

        let bracket = TrieFilter(words: ["hello"])
        feed("]hello", into: bracket, allowError: true)
        #expect(!bracket.isExactMatch)
        #expect(!bracket.isCloseMatch)
        #expect(bracket.bestDistance >= 1.0)
    }

    @Test("F4/T2: Double leading open punctuation incurs delete cost on second symbol", .tags(.m1, .tier2))
    func f04_t2_doubleLeadingOpenPunctuationIncursDeleteCostOnSecond() {
        let filter = TrieFilter(words: ["hello"])
        feed("((hello", into: filter, allowError: true)
        #expect(!filter.isExactMatch)
        #expect(!filter.isCloseMatch)
        #expect(filter.bestDistance >= 1.0)
    }

    @Test("F4/T2: Lone open punctuation only produces no match or language switch", .tags(.m1, .tier2))
    func f04_t2_loneOpenPunctuationOnlyProducesNoMatchOrSwitch() {
        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        feed("(", into: thaiFilter, allowError: true)
        feed("(", into: englishFilter, allowError: true)

        #expect(!englishFilter.isExactMatch)
        #expect(!englishFilter.isCloseMatch)
        #expect(englishFilter.bestMatch == nil)

        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "(",
            thaiBuffer: "(",
            englishBuffer: "(",
            prefixWhitelist: [],
            atWordBoundary: true
        )
        #expect(decision == .none)
    }

    @Test("F4/T2: Open-punctuation effective length enforces mid-word vs boundary thresholds", .tags(.m1, .tier2))
    func f04_t2_openPunctuationEffectiveLengthBoundaryMidWordVsBoundary() {
        let decider = CorrectionDecider()

        let twoCharThai = TrieFilter(words: ["ดี"])
        let twoCharEn = TrieFilter(words: ["hello"])
        feed("(ดี", into: twoCharThai, allowError: true)
        feed("(fu", into: twoCharEn, allowError: true)

        let midWord = decider.decide(
            thaiFilter: twoCharThai,
            englishFilter: twoCharEn,
            currentLanguage: .english,
            rawBuffer: "(fu",
            thaiBuffer: "(ดี",
            englishBuffer: "(fu",
            prefixWhitelist: [],
            atWordBoundary: false
        )
        #expect(midWord == .none)

        let atBoundary = decider.decide(
            thaiFilter: twoCharThai,
            englishFilter: twoCharEn,
            currentLanguage: .english,
            rawBuffer: "(fu",
            thaiBuffer: "(ดี",
            englishBuffer: "(fu",
            prefixWhitelist: [],
            atWordBoundary: true
        )
        #expect(atBoundary == .switchAndReplace(target: .thai, original: "(fu", replacement: "(ดี"))

        let oneCharThai = TrieFilter(words: ["ด"])
        let oneCharEn = TrieFilter(words: ["hello"])
        feed("(ด", into: oneCharThai, allowError: true)
        feed("(f", into: oneCharEn, allowError: true)
        let tooShortEvenAtBoundary = decider.decide(
            thaiFilter: oneCharThai,
            englishFilter: oneCharEn,
            currentLanguage: .english,
            rawBuffer: "(f",
            thaiBuffer: "(ด",
            englishBuffer: "(f",
            prefixWhitelist: [],
            atWordBoundary: true
        )
        #expect(tooShortEvenAtBoundary == .none)
    }

    @Test("F4/T2: ALL_CAPS acronym guard 10-vs-11 boundary and extended CJK open quote", .tags(.m1, .tier2))
    func f04_t2_allCapsGuardBoundaryTenVsElevenLettersAndExtendedQuotes() {
        let mapper = LayoutMapper()
        let tenCaps = "ABCDEFGHIJ"
        let elevenCaps = "ABCDEFGHIJK"
        let mixed = "Api"
        let thaiTen = mapper.translateString(tenCaps, from: .usQwerty, to: .thaiKedmanee)
        let thaiEleven = mapper.translateString(elevenCaps, from: .usQwerty, to: .thaiKedmanee)
        let thaiMixed = mapper.translateString(mixed, from: .usQwerty, to: .thaiKedmanee)

        let decider = CorrectionDecider()

        let thai10 = TrieFilter(words: [thaiTen])
        let en10 = TrieFilter(words: ["hello"])
        feed(thaiTen, into: thai10)
        feed(tenCaps, into: en10)
        #expect(decider.decide(
            thaiFilter: thai10,
            englishFilter: en10,
            currentLanguage: .english,
            rawBuffer: tenCaps,
            thaiBuffer: thaiTen,
            englishBuffer: tenCaps,
            prefixWhitelist: [],
            atWordBoundary: true
        ) == .none)

        let thai11 = TrieFilter(words: [thaiEleven])
        let en11 = TrieFilter(words: ["hello"])
        feed(thaiEleven, into: thai11)
        feed(elevenCaps, into: en11)
        #expect(decider.decide(
            thaiFilter: thai11,
            englishFilter: en11,
            currentLanguage: .english,
            rawBuffer: elevenCaps,
            thaiBuffer: thaiEleven,
            englishBuffer: elevenCaps,
            prefixWhitelist: [],
            atWordBoundary: true
        ) == .switchAndReplace(target: .thai, original: elevenCaps, replacement: thaiEleven))

        let thaiMix = TrieFilter(words: [thaiMixed])
        let enMix = TrieFilter(words: ["hello"])
        feed(thaiMixed, into: thaiMix)
        feed(mixed, into: enMix)
        #expect(decider.decide(
            thaiFilter: thaiMix,
            englishFilter: enMix,
            currentLanguage: .english,
            rawBuffer: mixed,
            thaiBuffer: thaiMixed,
            englishBuffer: mixed,
            prefixWhitelist: [],
            atWordBoundary: true
        ) == .switchAndReplace(target: .thai, original: mixed, replacement: thaiMixed))

        let cornerBracket = TrieFilter(words: ["hello"])
        feed("\u{300C}hello", into: cornerBracket, allowError: true)
        #expect(cornerBracket.bestMatch == "hello")
        #expect(cornerBracket.bestDistance <= cornerBracket.config.epsilon)
    }

    // MARK: - F5: Prefix Whitelist (prefix.en.txt) (5 tests)

    @Test("F5/T2: WordlistLoader loadLines strips comments/blanks and throws on missing file", .tags(.m0, .tier2))
    func f05_t2_m0_wordlistLoaderLoadLinesHandlesCommentsBlanksAndMissingFile() throws {
        try TempWorkspace.withDirectory(prefix: "tidaltype-f5-lines") { workspace in
            let fileURL = try workspace.writeFile(
                relativePath: "prefix.en.txt",
                content: "# comment\n\n  PRE \n  sub  \n# tail\n"
            )
            let lines = try WordlistLoader.loadLines(from: fileURL)
            #expect(lines == ["PRE", "sub"])

            let missingURL = workspace.directoryURL.appendingPathComponent("does-not-exist.txt")
            #expect(throws: (any Error).self) {
                _ = try WordlistLoader.loadLines(from: missingURL)
            }
        }
    }

    @Test("F5/T2: Word boundary allows exact match for whitelisted prefix while mid-word suppresses", .tags(.m1, .tier2))
    func f05_t2_wordBoundaryAllowsExactMatchForWhitelistedPrefix() {
        let thaiCandidate = LayoutMapper().translateString("pre", from: .usQwerty, to: .thaiKedmanee)
        let thaiFilter = TrieFilter(words: [thaiCandidate])
        let englishFilter = TrieFilter(words: ["hello"])
        feed(thaiCandidate, into: thaiFilter)
        feed("pre", into: englishFilter)

        let decider = CorrectionDecider()
        let midWord = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "pre",
            thaiBuffer: thaiCandidate,
            englishBuffer: "pre",
            prefixWhitelist: ["pre"],
            atWordBoundary: false
        )
        #expect(midWord == .none)

        let atBoundary = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "pre",
            thaiBuffer: thaiCandidate,
            englishBuffer: "pre",
            prefixWhitelist: ["pre"],
            atWordBoundary: true
        )
        #expect(atBoundary == .switchAndReplace(target: .thai, original: "pre", replacement: thaiCandidate))
    }

    @Test("F5/T2: Word boundary suppresses fuzzy close match for whitelisted prefix", .tags(.m1, .tier2))
    func f05_t2_wordBoundarySuppressesFuzzyCloseMatchForWhitelistedPrefix() {
        // "pseudo" -> "ยหำีกน"; "ยหำีกร" differs only at adjacent-column น/ร (dist 0.5 < 0.72).
        let thaiBuffer = LayoutMapper().translateString("pseudo", from: .usQwerty, to: .thaiKedmanee)
        let closeThaiWord = "ยหำีกร"
        let thaiFilter = TrieFilter(words: [closeThaiWord])
        let englishFilter = TrieFilter(words: ["hello"])
        feed(thaiBuffer, into: thaiFilter, allowError: true)
        feed("pseudo", into: englishFilter, allowError: true)
        #expect(thaiFilter.isCloseMatch)
        #expect(!thaiFilter.isExactMatch)

        let decider = CorrectionDecider()
        let withoutWhitelist = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "pseudo",
            thaiBuffer: thaiBuffer,
            englishBuffer: "pseudo",
            prefixWhitelist: [],
            atWordBoundary: true
        )
        #expect(withoutWhitelist == .switchAndReplace(target: .thai, original: "pseudo", replacement: closeThaiWord))

        let withWhitelist = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "pseudo",
            thaiBuffer: thaiBuffer,
            englishBuffer: "pseudo",
            prefixWhitelist: ["pseudo"],
            atWordBoundary: true
        )
        #expect(withWhitelist == .none)
    }

    @Test("F5/T2: Leading open punctuation is stripped before prefix whitelist lookup", .tags(.m1, .tier2))
    func f05_t2_leadingOpenPunctuationStrippedBeforeWhitelistLookup() {
        let thaiPre = LayoutMapper().translateString("pre", from: .usQwerty, to: .thaiKedmanee)
        let thaiFilter = TrieFilter(words: [thaiPre])
        let englishFilter = TrieFilter(words: ["hello"])
        feed("(\(thaiPre)", into: thaiFilter, allowError: true)
        feed("(pre", into: englishFilter, allowError: true)

        let decider = CorrectionDecider()
        let withoutWhitelist = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "(pre",
            thaiBuffer: "(\(thaiPre)",
            englishBuffer: "(pre",
            prefixWhitelist: [],
            atWordBoundary: false
        )
        #expect(withoutWhitelist == .switchAndReplace(target: .thai, original: "(pre", replacement: "(\(thaiPre)"))

        let suppressed = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "(pre",
            thaiBuffer: "(\(thaiPre)",
            englishBuffer: "(pre",
            prefixWhitelist: ["pre"],
            atWordBoundary: false
        )
        #expect(suppressed == .none)
    }

    @Test("F5/T2: Empty or non-matching prefix whitelist does not suppress valid switch", .tags(.m1, .tier2))
    func f05_t2_emptyOrNonMatchingWhitelistDoesNotSuppressValidSwitch() {
        let thaiPre = LayoutMapper().translateString("pre", from: .usQwerty, to: .thaiKedmanee)
        let thaiFilter = TrieFilter(words: [thaiPre])
        let englishFilter = TrieFilter(words: ["hello"])
        feed(thaiPre, into: thaiFilter)
        feed("pre", into: englishFilter)

        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "pre",
            thaiBuffer: thaiPre,
            englishBuffer: "pre",
            prefixWhitelist: ["", "pr", "prefix"],
            atWordBoundary: false
        )
        #expect(decision == .switchAndReplace(target: .thai, original: "pre", replacement: thaiPre))
    }

    // MARK: - F6: Auto-Learn, Staged Learning & Unlearn (5 tests)

    @Test("F6/T2: Learning or unlearning empty or whitespace strings returns false", .tags(.m0, .tier2))
    func f06_t2_m0_learnAndUnlearnEmptyOrWhitespaceReturnFalse() throws {
        let filter = TrieFilter(words: ["hello"])
        #expect(!filter.learnWord(""))
        #expect(!filter.learnWord("   \t\n "))
        #expect(!filter.unlearnWord(""))
        #expect(!filter.unlearnWord("  "))
        #expect(filter.wordCount == 1)

        let dict = try UserDictionary(fileURL: nil)
        #expect(try !dict.learnWord(""))
        #expect(try !dict.learnWord("  \n"))
        #expect(try !dict.unlearnWord(""))
        #expect(try !dict.unlearnWord("   "))
        #expect(dict.count == 0)
    }

    @Test("F6/T2: Unlearning non-existent words and unlearnLastWord on empty dict return false", .tags(.m0, .tier2))
    func f06_t2_m0_unlearnNonExistentAndEmptyDictUnlearnLastReturnFalse() throws {
        let filter = TrieFilter(words: ["alpha"])
        #expect(!filter.unlearnWord("missing"))
        #expect(filter.unlearnWord("alpha"))
        #expect(!filter.unlearnWord("alpha"))
        #expect(filter.wordCount == 0)

        let dict = try UserDictionary(fileURL: nil)
        #expect(try !dict.unlearnLastWord())
        #expect(try !dict.unlearnWord("missing"))
    }

    @Test("F6/T2: Unlearning base word suppresses match and re-learning restores via history replay", .tags(.m0, .tier2))
    func f06_t2_m0_unlearnBaseWordSuppressesAndReLearnRestoresWithReplay() {
        let filter = TrieFilter(words: ["world", "word"])
        feed("world", into: filter)
        #expect(filter.isExactMatch)
        #expect(filter.wordCount == 2)

        #expect(filter.unlearnWord("world"))
        #expect(filter.wordCount == 1)
        #expect(!filter.isExactMatch)

        #expect(filter.learnWord("world"))
        #expect(filter.wordCount == 2)
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "world")
    }

    @Test("F6/T2: Staged learning rejects empty, discarded, and double-committed tokens", .tags(.m0, .tier2))
    func f06_t2_m0_stagedLearningEmptyDiscardAndDoubleCommitReturnFalse() throws {
        let dict = try UserDictionary(fileURL: nil)

        let emptyTok = dict.stageLearning("   ")
        #expect(try !dict.commitLearning(emptyTok))

        let tok1 = dict.stageLearning("Custom")
        #expect(try dict.commitLearning(tok1))
        #expect(try !dict.commitLearning(tok1))

        let tokDup = dict.stageLearning("custom")
        #expect(try !dict.commitLearning(tokDup))

        let tokDiscarded = dict.stageLearning("Other")
        dict.discardStagedLearning(tokDiscarded)
        #expect(try !dict.commitLearning(tokDiscarded))
        #expect(dict.allWords() == ["custom"])
    }

    @Test("F6/T2: UserDictionary persistence preserves hashtags, skips blanks, enforces limits, and reloads edits", .tags(.m0, .tier2))
    func f06_t2_m0_userDictionaryPersistenceHashtagsLimitsAndReload() throws {
        try TempWorkspace.withDirectory(prefix: "tidaltype-f6-persist") { workspace in
            let fileURL = try workspace.writeFile(
                relativePath: "user.en.txt",
                content: "\n   \n#TidalType\n  Alpha \nalpha\nBeta\n"
            )
            let dict = try UserDictionary(fileURL: fileURL)
            #expect(dict.count == 3)
            #expect(dict.allWords() == ["#tidaltype", "alpha", "beta"])
            #expect(dict.allWords(limit: 0) == [])
            #expect(dict.allWords(limit: -5) == [])
            #expect(dict.allWords(limit: 1) == ["#tidaltype"])
            #expect(dict.allWords(limit: 2) == ["#tidaltype", "alpha"])

            #expect(try !(dict.learnWord("#tidaltype")))
            #expect(try dict.learnWord("Gamma"))
            #expect(try dict.unlearnWord("ALPHA"))
            #expect(!dict.contains("alpha"))
            #expect(dict.contains("#TidalType"))

            let reloaded = try UserDictionary(fileURL: fileURL)
            #expect(reloaded.allWords() == ["#tidaltype", "beta", "gamma"])
            #expect(try reloaded.unlearnWord("#tidaltype"))

            let afterUnlearn = try UserDictionary(fileURL: fileURL)
            #expect(afterUnlearn.allWords() == ["beta", "gamma"])
        }
    }

    // MARK: - F7: Physical Keycode & Layout Translation (5 tests)

    @Test("F7/T2: CapsLock invertAlphaShift flips only ASCII alpha scalars", .tags(.m1, .tier2))
    func f07_t2_capsLockInvertAlphaShiftFlipsOnlyASCIIAlpha() {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("L;YLFU", from: .usQwerty, to: .thaiKedmanee, invertAlphaShift: true) == "สวัสดี")
        #expect(mapper.translateString("&;", from: .usQwerty, to: .thaiKedmanee, invertAlphaShift: true) == "฿ว")
        #expect(mapper.translateString("Ab1!", from: .usQwerty, to: .usQwerty, invertAlphaShift: true) == "aB1!")
    }

    @Test("F7/T2: Unmapped non-ASCII and zero-width scalars are preserved untouched", .tags(.m1, .tier2))
    func f07_t2_unmappedNonASCIIAndZeroWidthScalarsPreserved() {
        let mapper = LayoutMapper()
        #expect(mapper.map("Ω", from: .usQwerty, to: .thaiKedmanee) == nil)
        #expect(mapper.map("\u{200B}", from: .usQwerty, to: .thaiKedmanee) == nil)
        #expect(mapper.translateString("l;ylfu\u{200B}Ω", from: .usQwerty, to: .thaiKedmanee) == "สวัสดี\u{200B}Ω")
    }

    @Test("F7/T2: Out-of-range keycodes and space coordinates return nil", .tags(.m1, .tier2))
    func f07_t2_outOfRangeKeyCodeAndSpacePositionReturnNil() {
        let mapper = LayoutMapper()
        #expect(mapper.scalar(forKeyCode: 999, isShifted: false, in: .usQwerty) == nil)
        #expect(mapper.scalar(forKeyCode: 999, isShifted: true, in: .thaiKedmanee) == nil)
        #expect(mapper.keyCode(for: " ", in: .usQwerty) == nil)
        #expect(mapper.keyCode(for: "Ω", in: .thaiKedmanee) == nil)
        #expect(mapper.keyPosition(for: " ", in: .thaiKedmanee) == nil)
    }

    @Test("F7/T2: shiftPair, unshiftedScalar, and shiftedScalar accessors round-trip", .tags(.m1, .tier2))
    func f07_t2_shiftPairAndUnshiftedShiftedAccessorsRoundTrip() {
        let mapper = LayoutMapper()
        #expect(mapper.shiftPair(for: "1", in: .usQwerty) == "!")
        #expect(mapper.shiftPair(for: "!", in: .usQwerty) == "1")
        #expect(mapper.shiftPair(for: "ฃ", in: .thaiKedmanee) == "ฅ")
        #expect(mapper.unshiftedScalar(for: "?", in: .thaiKedmanee) == "ท")
        #expect(mapper.shiftedScalar(for: "ท", in: .thaiKedmanee) == "?")
        #expect(mapper.shiftPair(for: " ", in: .usQwerty) == nil)
    }

    @Test("F7/T2: Mixed text with newlines, tabs, and Thai combining marks round-trips cleanly", .tags(.m1, .tier2))
    func f07_t2_mixedTextWithNewlinesTabsAndThaiCombiningRoundTrips() {
        let mapper = LayoutMapper()
        let raw = "l;ylfu\t\n;yoouh"
        let thai = mapper.translateString(raw, from: .usQwerty, to: .thaiKedmanee)
        #expect(thai == "สวัสดี\t\nวันนี้")
        #expect(mapper.translateString(thai, from: .thaiKedmanee, to: .usQwerty) == raw)
    }

    // MARK: - F8: Multi-Layout Data Model (5 tests)

    @Test("F8/T2: Pattachote unmapped slots keyCode 18 and 50 shifted return nil", .tags(.m1, .tier2))
    func f08_t2_pattachoteUnmappedSlotsKeyCode18And50ReturnNil() {
        let mapper = LayoutMapper()
        #expect(mapper.scalar(forKeyCode: 18, isShifted: false, in: .thaiPattachote) == nil)
        #expect(mapper.scalar(forKeyCode: 18, isShifted: true, in: .thaiPattachote) == nil)
        #expect(mapper.scalar(forKeyCode: 50, isShifted: false, in: .thaiPattachote) == "\u{0E3F}")
        #expect(mapper.scalar(forKeyCode: 50, isShifted: true, in: .thaiPattachote) == nil)
        #expect(mapper.shiftedScalar(for: "\u{0E3F}", in: .thaiPattachote) == nil)
        #expect(mapper.shiftPair(for: "\u{0E3F}", in: .thaiPattachote) == nil)
        #expect(mapper.map("1", from: .usQwerty, to: .thaiPattachote) == nil)
        #expect(mapper.translateString("1", from: .usQwerty, to: .thaiPattachote) == "1")
    }

    @Test("F8/T2: Pattachote duplicate U+0E31 deterministically prefers unshifted slot", .tags(.m1, .tier2))
    func f08_t2_pattachoteDuplicateU0E31DeterministicallyPrefersUnshiftedSlot() {
        let mapper = LayoutMapper()
        let pos = mapper.keyPosition(for: "\u{0E31}", in: .thaiPattachote)
        #expect(pos == KeyCoordinate(row: 2, column: 4, isShifted: false))
        let kc = mapper.keyCode(for: "\u{0E31}", in: .thaiPattachote)
        #expect(kc?.isShifted == false)
    }

    @Test("F8/T2: Dvorak to Kedmanee physical translation and punctuation shift pairs hold", .tags(.m1, .tier2))
    func f08_t2_dvorakToKedmaneePhysicalTranslationAndPunctuationPairs() {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("aoeu", from: .dvorak, to: .thaiKedmanee) == "ฟหกด")
        #expect(mapper.shiftPair(for: "[", in: .dvorak) == "{")
        #expect(mapper.shiftPair(for: "-", in: .dvorak) == "_")
        #expect(mapper.map("1", from: .dvorak, to: .thaiPattachote) == nil)
    }

    @Test("F8/T2: Empty custom definitions degrade gracefully without crashes", .tags(.m1, .tier2))
    func f08_t2_emptyOrPartialCustomDefinitionsDegradeGracefully() {
        let mapper = LayoutMapper(definitions: [])
        #expect(mapper.map("a", from: .usQwerty, to: .thaiKedmanee) == nil)
        #expect(mapper.map("a", from: .usQwerty, to: .usQwerty) == "a")
        #expect(mapper.translateString("abc", from: .usQwerty, to: .thaiKedmanee) == "abc")
        #expect(mapper.rowStaggers(for: .dvorak) == KeyboardLayoutDefinition.defaultANSIStaggers)
    }

    @Test("F8/T2: KeySlot nil scalars and KeyboardLayoutDefinition Codable reject unknown layout ID", .tags(.m0, .tier2))
    func f08_t2_m0_keySlotNilValuesAndLayoutDefinitionCodableRejectsInvalidEnum() throws {
        let nilSlot = KeySlot(row: 0, column: 1, keyCode: 18, unshifted: nil, shifted: nil)
        #expect(nilSlot.unshifted == nil)
        #expect(nilSlot.shifted == nil)

        let data = try JSONEncoder().encode(KeyboardLayoutDefinition.thaiPattachote)
        let decoded = try JSONDecoder().decode(KeyboardLayoutDefinition.self, from: data)
        #expect(decoded == KeyboardLayoutDefinition.thaiPattachote)

        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(KeyboardLayoutID.self, from: Data(#""colemak""#.utf8))
        }
    }
}
