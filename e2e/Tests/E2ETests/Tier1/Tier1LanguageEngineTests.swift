import Foundation
import LangEngine
import LayoutKit
import Testing

@Suite("Tier 1 — F1..F8 LayoutKit & LangEngine")
struct Tier1LanguageEngineTests {
    private func feed(_ text: String, into filter: TrieFilter, allowError: Bool = true, composible: Bool = false) {
        for scalar in text.unicodeScalars {
            filter.appendScalar(scalar, allowError: allowError, composible: composible)
        }
    }

    // MARK: - F1: Incremental Weighted Trie Filter (6 tests)

    @Test("F1/T1: Exact English word matches English trie with zero distance", .tags(.m0, .tier1))
    func f01_m0_exactEnglishWordMatchesEnglishTrie() {
        let filter = TrieFilter(words: ["hello", "world"])
        feed("hello", into: filter)
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "hello")
        #expect(filter.bestDistance == 0.0)
    }

    @Test("F1/T1: Exact Thai word matches Thai trie with zero distance", .tags(.m0, .tier1))
    func f01_m0_exactThaiWordMatchesThaiTrie() {
        let filter = TrieFilter(words: ["สวัสดี", "ขอบคุณ"])
        feed("สวัสดี", into: filter)
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "สวัสดี")
        #expect(filter.bestDistance == 0.0)
    }

    @Test("F1/T1: Single typo within quota matches close candidate", .tags(.m1, .tier1))
    func f01_singleTypoWithinQuotaMatchesCloseMatch() {
        let filter = TrieFilter(words: ["hello", "world"], config: EngineConfig())
        feed("hellp", into: filter, allowError: true)
        #expect(!filter.isExactMatch)
        #expect(filter.isCloseMatch)
        #expect(filter.bestMatch == "hello")
        #expect(filter.bestDistance > 0.0 && filter.bestDistance <= 1.0)
    }

    @Test("F1/T1: Removing last scalar updates trie match state cleanly", .tags(.m0, .tier1))
    func f01_m0_removeLastUpdatesTrieMatchState() {
        let filter = TrieFilter(words: ["hello"])
        feed("hello", into: filter)
        #expect(filter.isExactMatch)

        filter.removeLast()
        #expect(!filter.isExactMatch)
        #expect(filter.bestDistance > 0.0)
    }

    @Test("F1/T1: Reset clears buffered scalars and restores clean trie state", .tags(.m0, .tier1))
    func f01_m0_resetClearsBufferedScalarsAndMatches() {
        let filter = TrieFilter(words: ["world"])
        feed("world", into: filter)
        #expect(filter.isExactMatch)

        filter.reset()
        filter.appendScalar("w")
        #expect(!filter.isExactMatch)
        #expect(filter.bestDistance > 0.0)

        filter.reset()
        feed("world", into: filter)
        #expect(filter.isExactMatch)
    }

    @Test("F1/T1: CorrectionDecider switches wrong-layout English input to Thai", .tags(.m1, .tier1))
    func f01_deciderSwitchesWrongLayoutEnglishToThai() {
        let thaiFilter = TrieFilter(words: ["สวัสดี", "ครับ"])
        let englishFilter = TrieFilter(words: ["hello", "world"])
        feed("สวัสดี", into: thaiFilter)
        feed("l;ylfu", into: englishFilter)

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
    }

    // MARK: - F2: Compound / Thai No-Space Suffix Composition (5 tests)

    @Test("F2/T1: Two-word Thai compound composes via suffix splitting", .tags(.m1, .tier1))
    func f02_twoWordThaiCompoundComposesViaSuffix() {
        let filter = TrieFilter(words: ["รัก", "มาก"])
        feed("รักมาก", into: filter, composible: true)
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "รักมาก")
        #expect(filter.bestDistance == 0.0)
    }

    @Test("F2/T1: Three-word unspaced Thai phrase composes cleanly", .tags(.m1, .tier1))
    func f02_threeWordThaiUnspacedPhraseComposes() {
        let filter = TrieFilter(words: ["ทดสอบ", "ระบบ", "พิมพ์"])
        feed("ทดสอบระบบพิมพ์", into: filter, composible: true)
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "ทดสอบระบบพิมพ์")
    }

    @Test("F2/T1: Wrong-layout Thai compound triggers switch and replace", .tags(.m1, .tier1))
    func f02_wrongLayoutThaiCompoundTriggersSwitchAndReplace() {
        let thaiFilter = TrieFilter(words: ["บ้าน", "ดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        feed("บ้านดี", into: thaiFilter, composible: true)
        feed("[hkofu", into: englishFilter, composible: false)

        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "[hkofu",
            thaiBuffer: "บ้านดี",
            englishBuffer: "[hkofu",
            prefixWhitelist: []
        )
        #expect(decision == .switchAndReplace(target: .thai, original: "[hkofu", replacement: "บ้านดี"))
    }

    @Test("F2/T1: Compound composition is gated by composible flag", .tags(.m1, .tier1))
    func f02_composibleFlagControlsCompoundWordComposition() {
        let nonComposible = TrieFilter(words: ["รัก", "มาก"])
        feed("รักมาก", into: nonComposible, allowError: true, composible: false)
        #expect(!nonComposible.isExactMatch)

        let composible = TrieFilter(words: ["รัก", "มาก"])
        feed("รักมาก", into: composible, allowError: true, composible: true)
        #expect(composible.isExactMatch)
        #expect(composible.bestMatch == "รักมาก")
    }

    @Test("F2/T1: Incremental compound prefix stays active mid-phrase", .tags(.m1, .tier1))
    func f02_incrementalCompoundPrefixRemainsActiveMidWord() {
        let filter = TrieFilter(words: ["ระบบ", "ทดสอบ"])
        feed("ระบบทด", into: filter, composible: true)
        #expect(filter.isExactPrefixMatch)
    }

    // MARK: - F3: Keyboard-Adjacency Substitution Cost Model (5 tests)

    @Test("F3/T1: EngineConfig and KeyboardDistanceCosts expose expected defaults", .tags(.m0, .tier1))
    func f03_m0_engineConfigExposesExpectedDefaults() {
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
        #expect(config.distanceCosts.substitution == 1.0)
        #expect(config.distanceCosts.adjacentRow == 0.7)
        #expect(config.distanceCosts.adjacentColumn == 0.5)
        #expect(config.distanceCosts.shifted == 0.3)
    }

    @Test("F3/T1: TrieFilter honors injected CharacterDistanceProviding weights", .tags(.m1, .tier1))
    func f03_trieFilterHonorsCustomDistanceProviderForCloseMatch() {
        let provider = FixedCharacterDistanceProvider(
            overrides: [
                FixedCharacterDistanceProvider.ScalarPair("g", "i"): 0.25,
                FixedCharacterDistanceProvider.ScalarPair("g", "a"): 1.0,
            ],
            defaultSubstitutionCost: 1.0
        )
        let filter = TrieFilter(words: ["fit", "fat"], config: EngineConfig(), distanceProvider: provider)
        feed("fgt", into: filter, allowError: true)
        #expect(filter.isCloseMatch)
        #expect(filter.bestMatch == "fit")
        #expect(filter.bestDistance < 0.5)
    }

    @Test("F3/T1: Adjacent-column typo scores lower than distant key substitution", .tags(.m1, .tier1))
    func f03_adjacentColumnTypoScoresLowerThanDistantKey() {
        let config = EngineConfig()
        let adjacentFilter = TrieFilter(words: ["apple"], config: config)
        feed("applr", into: adjacentFilter, allowError: true)
        #expect(adjacentFilter.isCloseMatch)
        #expect(adjacentFilter.bestMatch == "apple")
        #expect(adjacentFilter.bestDistance > 0.0 && adjacentFilter.bestDistance < config.distanceCosts.substitution)

        let distantFilter = TrieFilter(words: ["apple"], config: config)
        feed("applz", into: distantFilter, allowError: true)
        #expect(!distantFilter.isCloseMatch)
        #expect(adjacentFilter.bestDistance < distantFilter.bestDistance)
    }

    @Test("F3/T1: Adjacent-row typo scores lower than full distant substitution", .tags(.m1, .tier1))
    func f03_adjacentRowTypoScoresLowerThanDistantSubstitution() {
        let config = EngineConfig()
        let adjacentFilter = TrieFilter(words: ["planet"], config: config)
        feed("plqnet", into: adjacentFilter, allowError: true)
        #expect(adjacentFilter.isCloseMatch)
        #expect(adjacentFilter.bestMatch == "planet")
        #expect(adjacentFilter.bestDistance > 0.0 && adjacentFilter.bestDistance < config.distanceCosts.substitution)

        let distantFilter = TrieFilter(words: ["planet"], config: config)
        feed("plmnet", into: distantFilter, allowError: true)
        #expect(!distantFilter.isCloseMatch)
        #expect(adjacentFilter.bestDistance < distantFilter.bestDistance)
    }

    @Test("F3/T1: Kedmanee shifted and unshifted variants share physical key coordinates", .tags(.m1, .tier1))
    func f03_shiftedVariantKeyPositionDistinguishesShiftCost() {
        let mapper = LayoutMapper()
        let unshifted = mapper.keyPosition(for: "ท", in: .thaiKedmanee)
        let shifted = mapper.keyPosition(for: "?", in: .thaiKedmanee)
        #expect(unshifted != nil)
        #expect(shifted != nil)
        if let unshifted, let shifted {
            #expect(unshifted.row == shifted.row)
            #expect(unshifted.column == shifted.column)
            #expect(unshifted.isShifted == false)
            #expect(shifted.isShifted == true)
        }
    }

    // MARK: - F4: Leading Open-Punctuation / Quote Handling (5 tests)

    @Test("F4/T1: Leading double quote matches English word with zero penalty", .tags(.m1, .tier1))
    func f04_leadingDoubleQuoteMatchesEnglishWordWithZeroPenalty() {
        let filter = TrieFilter(words: ["hello"])
        feed("\"hello", into: filter, allowError: true)
        #expect(filter.isExactMatch || filter.isCloseMatch)
        #expect(filter.bestMatch == "hello")
        #expect(filter.bestDistance <= filter.config.epsilon)
    }

    @Test("F4/T1: Leading open parenthesis allows wrong-layout switch to Thai", .tags(.m1, .tier1))
    func f04_leadingOpenParenMatchesThaiWordInWrongLayout() {
        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        feed("(สวัสดี", into: thaiFilter, allowError: true)
        feed("(l;ylfu", into: englishFilter, allowError: true)

        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "(l;ylfu",
            thaiBuffer: "(สวัสดี",
            englishBuffer: "(l;ylfu",
            prefixWhitelist: []
        )
        #expect(decision != .none)
    }

    @Test("F4/T1: Leading single quote preserves exact prefix state", .tags(.m1, .tier1))
    func f04_leadingSingleQuoteDoesNotBreakExactPrefix() {
        let filter = TrieFilter(words: ["apple"])
        feed("'app", into: filter, allowError: true)
        #expect(filter.isExactPrefixMatch)
    }

    @Test("F4/T1: Leading square bracket allows match below full delete cost", .tags(.m1, .tier1))
    func f04_leadingSquareBracketAllowsMatchWhenTrailingLettersMatch() {
        let filter = TrieFilter(words: ["world"])
        feed("[world", into: filter, allowError: true)
        #expect(filter.bestMatch == "world")
        #expect(filter.bestDistance < filter.config.deleteDistance)
    }

    @Test("F4/T1: Leading open-brace zero-delete applies strictly at index zero", .tags(.m1, .tier1))
    func f04_leadingOpenBraceZeroDeleteAppliesOnlyAtIndexZero() {
        let leadingFilter = TrieFilter(words: ["hello"])
        feed("{hello", into: leadingFilter, allowError: true)
        #expect(leadingFilter.bestDistance <= leadingFilter.config.epsilon)

        let midFilter = TrieFilter(words: ["hello"])
        feed("he{llo", into: midFilter, allowError: true)
        #expect(midFilter.bestDistance >= midFilter.config.deleteDistance)
    }

    // MARK: - F5: Prefix Whitelist (prefix.en.txt) (5 tests)

    @Test("F5/T1: WordlistLoader loads clean-room English prefix whitelist", .tags(.m0, .tier1))
    func f05_m0_wordlistLoaderLoadsNonEmptyEnglishPrefixes() throws {
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        #expect(prefixes.count >= 20)
        #expect(prefixes.contains("pre"))
        #expect(prefixes.contains("auto"))
        #expect(prefixes.contains("inter"))
        #expect(prefixes.contains("sub"))
        #expect(prefixes.contains("trans"))
    }

    @Test("F5/T1: Whitelisted prefix pre suppresses premature switch to Thai", .tags(.m1, .tier1))
    func f05_whitelistedPrefixSuppressesPrematureSwitchToThai() {
        let decider = CorrectionDecider()
        let thaiWordForPre = LayoutMapper().translateString("pre", from: .usQwerty, to: .thaiKedmanee)
        let thaiCandidate = thaiWordForPre.isEmpty ? "ยพำ" : thaiWordForPre
        let thaiFilter = TrieFilter(words: [thaiCandidate])
        // Deliberately omit any "pre*" English words so suppression comes strictly from prefixWhitelist.
        let englishFilter = TrieFilter(words: ["hello", "world"])
        feed(thaiCandidate, into: thaiFilter)
        feed("pre", into: englishFilter)

        let withoutWhitelist = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "pre",
            thaiBuffer: thaiCandidate,
            englishBuffer: "pre",
            prefixWhitelist: []
        )
        #expect(withoutWhitelist == .switchAndReplace(target: .thai, original: "pre", replacement: thaiCandidate))

        let suppressed = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "pre",
            thaiBuffer: thaiCandidate,
            englishBuffer: "pre",
            prefixWhitelist: ["pre"]
        )
        #expect(suppressed == .none)
    }

    @Test("F5/T1: Whitelisted prefix auto suppresses mid-word switch", .tags(.m1, .tier1))
    func f05_whitelistedPrefixAutoSuppressesMidWordSwitch() {
        let decider = CorrectionDecider()
        let thaiWordForAuto = LayoutMapper().translateString("auto", from: .usQwerty, to: .thaiKedmanee)
        let thaiCandidate = thaiWordForAuto.isEmpty ? "ฟีะน" : thaiWordForAuto
        let thaiFilter = TrieFilter(words: [thaiCandidate])
        // Deliberately omit any "auto*" English words so suppression comes strictly from prefixWhitelist.
        let englishFilter = TrieFilter(words: ["hello", "world"])
        feed(thaiCandidate, into: thaiFilter)
        feed("auto", into: englishFilter)

        let withoutWhitelist = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "auto",
            thaiBuffer: thaiCandidate,
            englishBuffer: "auto",
            prefixWhitelist: []
        )
        #expect(withoutWhitelist == .switchAndReplace(target: .thai, original: "auto", replacement: thaiCandidate))

        let decision = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "auto",
            thaiBuffer: thaiCandidate,
            englishBuffer: "auto",
            prefixWhitelist: ["auto"]
        )
        #expect(decision == .none)
    }

    @Test("F5/T1: Non-whitelisted wrong-layout buffer still triggers switch", .tags(.m1, .tier1))
    func f05_nonWhitelistedInvalidPrefixAllowsWrongLayoutSwitch() {
        let thaiFilter = TrieFilter(words: ["สวัสดี"])
        let englishFilter = TrieFilter(words: ["hello"])
        feed("สวัสดี", into: thaiFilter)
        feed("l;ylfu", into: englishFilter)

        let decision = CorrectionDecider().decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "l;ylfu",
            thaiBuffer: "สวัสดี",
            englishBuffer: "l;ylfu",
            prefixWhitelist: ["pre", "auto"]
        )
        #expect(decision == .switchAndReplace(target: .thai, original: "l;ylfu", replacement: "สวัสดี"))
    }

    @Test("F5/T1: Prefix whitelist suppression is case-insensitive", .tags(.m1, .tier1))
    func f05_prefixWhitelistMatchingIsCaseInsensitive() {
        let decider = CorrectionDecider()
        // Use mixed-case "Pre" (not all-caps "PRE", which is treated as an acronym token).
        let thaiWordForPre = LayoutMapper().translateString("Pre", from: .usQwerty, to: .thaiKedmanee)
        let thaiCandidate = thaiWordForPre.isEmpty ? "ญพำ" : thaiWordForPre
        let thaiFilter = TrieFilter(words: [thaiCandidate])
        let englishFilter = TrieFilter(words: ["hello", "world"])
        feed(thaiCandidate, into: thaiFilter)
        feed("Pre", into: englishFilter)

        let withoutWhitelist = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "Pre",
            thaiBuffer: thaiCandidate,
            englishBuffer: "Pre",
            prefixWhitelist: []
        )
        #expect(withoutWhitelist == .switchAndReplace(target: .thai, original: "Pre", replacement: thaiCandidate))

        let decision = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: .english,
            rawBuffer: "Pre",
            thaiBuffer: thaiCandidate,
            englishBuffer: "Pre",
            prefixWhitelist: ["pre"]
        )
        #expect(decision == .none)
    }

    // MARK: - F6: Auto-Learn, Staged Learning & Unlearn (5 tests)

    @Test("F6/T1: learnWord adds custom word and enables immediate trie match", .tags(.m0, .tier1))
    func f06_m0_learnWordAddsCustomWordAndMatchesInTrie() {
        let filter = TrieFilter(words: [])
        #expect(filter.learnWord("TidalType"))
        #expect(filter.wordCount == 1)
        feed("tidaltype", into: filter)
        #expect(filter.isExactMatch)
        #expect(filter.bestMatch == "tidaltype")
    }

    @Test("F6/T1: learnWord normalizes case and rejects duplicates", .tags(.m0, .tier1))
    func f06_m0_learnWordNormalizesCaseAndRejectsDuplicates() {
        let filter = TrieFilter(words: [])
        #expect(filter.learnWord("Kubernetes"))
        #expect(!filter.learnWord("kubernetes"))
        #expect(filter.wordCount == 1)
    }

    @Test("F6/T1: unlearnWord removes custom word from trie immediately", .tags(.m0, .tier1))
    func f06_m0_unlearnWordRemovesWordFromTrieImmediately() {
        let filter = TrieFilter(words: ["customword"])
        feed("customword", into: filter)
        #expect(filter.isExactMatch)

        #expect(filter.unlearnWord("customword"))
        #expect(filter.wordCount == 0)
        #expect(!filter.isExactMatch)
    }

    @Test("F6/T1: TrieFilter init merges base and user words without duplicates", .tags(.m0, .tier1))
    func f06_m0_trieInitMergesBaseAndUserWordsWithoutDuplicates() {
        let filter = TrieFilter(words: ["hello", "world"], userWords: ["world", "tidaltype"])
        #expect(filter.wordCount == 3)
        feed("tidaltype", into: filter)
        #expect(filter.isExactMatch)
    }

    @Test("F6/T1: Learned Thai word participates in CorrectionDecider switching", .tags(.m1, .tier1))
    func f06_learnedWordParticipatesInCorrectionDeciderSwitch() {
        let thaiFilter = TrieFilter(words: [])
        let englishFilter = TrieFilter(words: ["hello"])
        #expect(thaiFilter.learnWord("ทดสอบ"))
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
    }

    // MARK: - F7: Physical Keycode & Layout Translation (6 tests)

    @Test("F7/T1: Same-layout translateString preserves mixed characters", .tags(.m0, .tier1))
    func f07_m0_sameLayoutTranslationPreservesAllCharacters() {
        let mapper = LayoutMapper()
        let input = "hello สวัสดี 123"
        #expect(mapper.translateString(input, from: .usQwerty, to: .usQwerty) == input)
    }

    @Test("F7/T1: US QWERTY to Thai Kedmanee translates wrong-layout sawasdee", .tags(.m1, .tier1))
    func f07_qwertyToKedmaneeTranslatesSawasdee() {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("l;ylfu", from: .usQwerty, to: .thaiKedmanee) == "สวัสดี")
    }

    @Test("F7/T1: Thai Kedmanee to US QWERTY translates wrong-layout hello", .tags(.m1, .tier1))
    func f07_kedmaneeToQwertyTranslatesHello() {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("้ำสสน", from: .thaiKedmanee, to: .usQwerty) == "hello")
    }

    @Test("F7/T1: Shifted US QWERTY characters map to shifted Kedmanee symbols", .tags(.m1, .tier1))
    func f07_shiftedQwertyCharactersMapToShiftedKedmanee() {
        let mapper = LayoutMapper()
        #expect(mapper.map("N", from: .usQwerty, to: .thaiKedmanee) == "์")
        #expect(mapper.map("L", from: .usQwerty, to: .thaiKedmanee) == "ศ")
    }

    @Test("F7/T1: keyPosition returns distinct row and column coordinates", .tags(.m1, .tier1))
    func f07_keyPositionReturnsDistinctCoordinatesForRowAndCol() {
        let mapper = LayoutMapper()
        let posF = mapper.keyPosition(for: "f", in: .usQwerty)
        let posG = mapper.keyPosition(for: "g", in: .usQwerty)
        #expect(posF != nil)
        #expect(posG != nil)
        if let posF, let posG {
            #expect(posF.row == posG.row)
            #expect(posG.column == posF.column + 1)
            #expect(posF.isShifted == false)
            #expect(posG.isShifted == false)
        }
    }

    @Test("F7/T1: Uppercase QWERTY letters map to shifted Kedmanee characters", .tags(.m1, .tier1))
    func f07_uppercaseQwertyLettersMapToShiftedKedmaneeConsonants() {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("HELO", from: .usQwerty, to: .thaiKedmanee) == "็ฎศฯ")
    }

    // MARK: - F8: Multi-Layout Data Model (5 tests)

    @Test("F8/T1: KeyboardLayoutID enumerates all four supported layouts", .tags(.m0, .tier1))
    func f08_m0_keyboardLayoutIDEnumeratesAllFourSupportedLayouts() {
        let all = KeyboardLayoutID.allCases
        #expect(all.count == 4)
        #expect(all.contains(.usQwerty))
        #expect(all.contains(.thaiKedmanee))
        #expect(all.contains(.thaiPattachote))
        #expect(all.contains(.dvorak))
    }

    @Test("F8/T1: LayoutKit value types round-trip cleanly through JSON Codable", .tags(.m0, .tier1))
    func f08_m0_layoutTypesRoundTripThroughJSONCodable() throws {
        struct Payload: Codable, Equatable {
            let language: Language
            let layout: KeyboardLayoutID
            let mode: CorrectionMode
            let coordinate: KeyCoordinate
        }

        let original = Payload(
            language: .thai,
            layout: .thaiPattachote,
            mode: .automatic,
            coordinate: KeyCoordinate(row: 1, column: 3, isShifted: true)
        )
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Payload.self, from: encoded)
        #expect(decoded == original)
    }

    @Test("F8/T1: Dvorak to US QWERTY mapping translates home-row keys", .tags(.m1, .tier1))
    func f08_dvorakToQwertyMappingTranslatesHomeRowKeys() {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("aoeu", from: .dvorak, to: .usQwerty) == "asdf")
    }

    @Test("F8/T1: Thai Pattachote key coordinates populate layout model", .tags(.m1, .tier1))
    func f08_pattachoteKeyCoordinatesPopulateLayoutModel() {
        let mapper = LayoutMapper()
        let posSaraA = mapper.keyPosition(for: "า", in: .thaiPattachote)
        let posSoSua = mapper.keyPosition(for: "ส", in: .thaiPattachote)
        #expect(posSaraA != nil)
        #expect(posSoSua != nil)
    }

    @Test("F8/T1: Thai Pattachote to US QWERTY round-trips mapped home-row keys", .tags(.m1, .tier1))
    func f08_pattachoteToQwertyRoundtripPreservesMappedKeys() {
        let mapper = LayoutMapper()
        let pattachote = mapper.translateString("asdf", from: .usQwerty, to: .thaiPattachote)
        #expect(pattachote != "asdf")
        let roundtrip = mapper.translateString(pattachote, from: .thaiPattachote, to: .usQwerty)
        #expect(roundtrip == "asdf")
    }
}
