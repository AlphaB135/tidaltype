import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import Testing
@testable import TidalTypeAppCore

@Suite("AppSettingsStore Tests")
struct AppSettingsStoreTests {
    private func makeIsolatedStore() -> (store: AppSettingsStore, suiteName: String) {
        let suiteName = "com.tidaltype.tests.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (AppSettingsStore(defaults: defaults), suiteName)
    }

    @Test("Defaults match EngineConfig parity and HotkeyBinding defaults")
    func defaultsMatchParity() {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        #expect(store.engineConfig == EngineConfig())
        #expect(store.allowTypoCorrection == true)
        #expect(store.globalCorrectionMode == .automatic)
        #expect(store.hotkeyBindings == HotkeyBinding.defaultBindings)
        #expect(store.hasCompletedOnboarding == false)
        #expect(store.correctionNotificationsEnabled == true)
        #expect(store.autoLearnEnabled == true)
    }

    @Test("Round-trip persistence preserves modified config, hotkeys, and toggles")
    func roundTripPersistence() {
        let suite = "com.tidaltype.tests.settings.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let defaults = UserDefaults(suiteName: suite)!

        let writer = AppSettingsStore(defaults: defaults)
        var customConfig = EngineConfig()
        customConfig.quota = 0.25
        customConfig.maxDepth = 4
        customConfig.maxInsertDelete = 2
        customConfig.thresholdMin = 0.2
        customConfig.thresholdMax = 0.8
        customConfig.distanceCosts.adjacentColumn = 0.45

        writer.engineConfig = customConfig
        writer.globalCorrectionMode = .manual
        writer.hasCompletedOnboarding = true
        writer.correctionNotificationsEnabled = false
        writer.autoLearnEnabled = false
        var customHotkeys = HotkeyBinding.defaultBindings
        customHotkeys[.pushToTalk] = HotkeyBinding(keyCode: nil, modifiers: [.option], isModifierOnly: true)
        writer.hotkeyBindings = customHotkeys

        let reader = AppSettingsStore(defaults: defaults)
        #expect(reader.engineConfig == customConfig)
        #expect(reader.globalCorrectionMode == .manual)
        #expect(reader.hasCompletedOnboarding == true)
        #expect(reader.correctionNotificationsEnabled == false)
        #expect(reader.autoLearnEnabled == false)
        #expect(reader.hotkeyBindings[.pushToTalk] == HotkeyBinding(keyCode: nil, modifiers: [.option], isModifierOnly: true))
    }

    @Test("Invalid numeric EngineConfig values are clamped/sanitized safely")
    func invalidBoundsAreSanitized() {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let invalid = EngineConfig(
            addDistance: -2.0,
            deleteDistance: 0.0,
            epsilon: -1.0,
            quota: .nan,
            maxDepth: 0,
            maxInsertDelete: -4,
            suggestionSize: 99,
            thresholdMin: -0.5,
            thresholdMax: 50.0,
            distanceCosts: KeyboardDistanceCosts(
                substitution: -1.0,
                adjacentRow: .infinity,
                adjacentColumn: 0.5,
                shifted: -0.2
            )
        )
        store.engineConfig = invalid
        let loaded = store.engineConfig
        let defaults = EngineConfig()

        #expect(loaded.addDistance == defaults.addDistance)
        #expect(loaded.deleteDistance == defaults.deleteDistance)
        #expect(loaded.epsilon == 0.0)
        #expect(loaded.quota == defaults.quota)
        #expect(loaded.maxDepth == 1)
        #expect(loaded.maxInsertDelete == 0)
        #expect(loaded.suggestionSize == 10)
        #expect(loaded.thresholdMin == 0.0)
        #expect(loaded.thresholdMax == 10.0)
        #expect(loaded.distanceCosts.substitution == 0.0)
        #expect(loaded.distanceCosts.adjacentRow == defaults.distanceCosts.adjacentRow)
        #expect(loaded.distanceCosts.adjacentColumn == 0.5)
        #expect(loaded.distanceCosts.shifted == 0.0)
    }

    @Test("allowTypoCorrection toggles maxInsertDelete cleanly")
    func allowTypoCorrectionToggle() {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        store.allowTypoCorrection = false
        #expect(store.engineConfig.maxInsertDelete == 0)
        #expect(store.allowTypoCorrection == false)

        store.allowTypoCorrection = true
        #expect(store.engineConfig.maxInsertDelete == EngineConfig().maxInsertDelete)
        #expect(store.allowTypoCorrection == true)
    }

    @Test("sanitizeEngineConfig enforces thresholdMin <= thresholdMax when thresholdMax > 0 while preserving 0.0 sentinel")
    func sanitizeThresholdOrderingAndZeroSentinel() {
        var inverted = EngineConfig()
        inverted.thresholdMin = 5.0
        inverted.thresholdMax = 0.5
        let sanitizedInverted = AppSettingsStore.sanitizeEngineConfig(inverted)
        #expect(sanitizedInverted.thresholdMin == 5.0)
        #expect(sanitizedInverted.thresholdMax == 5.0)

        var sentinel = EngineConfig()
        sentinel.thresholdMin = 5.0
        sentinel.thresholdMax = 0.0
        let sanitizedSentinel = AppSettingsStore.sanitizeEngineConfig(sentinel)
        #expect(sanitizedSentinel.thresholdMin == 5.0)
        #expect(sanitizedSentinel.thresholdMax == 0.0)
    }

    @Test("Tier 5 Gap 2: Disabling allowTypoCorrection preserves exact Thai and English TrieFilter/WordBuffer matching")
    func disabledAllowTypoCorrectionPreservesExactMatching() throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        store.allowTypoCorrection = false
        let config = store.engineConfig
        #expect(config.maxInsertDelete == 0)

        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        let buffer = WordBuffer(
            thaiFilter: TrieFilter(words: thWords, config: config),
            englishFilter: TrieFilter(words: enWords, config: config),
            decider: CorrectionDecider(config: config),
            prefixWhitelist: prefixes
        )

        let mapper = LayoutMapper()
        let translator = UCKeyTranslator()
        // "้ำสสน" hits "hell" mid-word at char 4 ("้ำสส") and then 'o' types in .english to yield "hello"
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

        buffer.reset()
        var enToThOutcome: WordBufferOutcome = .none
        for scalar in "l;ylfu".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            let translated = translator.translate(keyCode: kc.keyCode, modifiers: [], currentLanguage: .english)
            enToThOutcome = buffer.processKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode),
                translated: translated,
                currentLanguage: .english,
                correctionMode: .automatic
            )
        }
        #expect(enToThOutcome == .replace(
            targetLanguage: .thai,
            original: "l;ylfu",
            replacement: "สวัสดี",
            trailingText: "",
            backspaceCount: 6,
            atWordBoundary: false
        ))
    }

    @Test("Schema v1->v2 migration upgrades legacy Option+Space default to Right Option while preserving custom overrides")
    func hotkeySchemaMigrationV1ToV2() throws {
        // 1. Legacy v1 payload where user customized cycleMode but left PTT as legacy Option+Space -> migrates PTT to Right Option
        do {
            let (store, suite) = makeIsolatedStore()
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
            let defaults = UserDefaults(suiteName: suite)!

            let customCycle = HotkeyBinding(keyCode: 46, modifiers: [.control, .shift], isModifierOnly: false)
            let legacyPayload: [String: HotkeyBinding] = [
                HotkeyAction.cycleMode.rawValue: customCycle,
                HotkeyAction.manualConvert.rawValue: .defaultManualConvert,
                HotkeyAction.undoLastCorrection.rawValue: .defaultUndoLastCorrection,
                HotkeyAction.pushToTalk.rawValue: .legacyDefaultPushToTalk,
            ]
            let data = try JSONEncoder().encode(legacyPayload)
            defaults.set(data, forKey: "tidaltype.hotkeyBindings")

            let loaded = store.hotkeyBindings
            #expect(loaded[.pushToTalk] == .defaultPushToTalk)
            #expect(loaded[.cycleMode] == customCycle)
            #expect(defaults.integer(forKey: "tidaltype.hotkeySchemaVersion") == 2)
        }

        // 2. Legacy v1 payload with an explicit custom PTT override -> preserved after migration
        do {
            let (store, suite) = makeIsolatedStore()
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
            let defaults = UserDefaults(suiteName: suite)!

            let customPTT = HotkeyBinding(keyCode: 46, modifiers: [.command, .shift], isModifierOnly: false)
            let legacyPayload: [String: HotkeyBinding] = [
                HotkeyAction.pushToTalk.rawValue: customPTT,
            ]
            defaults.set(try JSONEncoder().encode(legacyPayload), forKey: "tidaltype.hotkeyBindings")

            let loaded = store.hotkeyBindings
            #expect(loaded[.pushToTalk] == customPTT)
            #expect(defaults.integer(forKey: "tidaltype.hotkeySchemaVersion") == 2)
        }

        // 3. Explicit Option+Space chosen under v2 stays Option+Space across reloads
        do {
            let suite = "com.tidaltype.tests.settings.\(UUID().uuidString)"
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
            let defaults = UserDefaults(suiteName: suite)!

            let writer = AppSettingsStore(defaults: defaults)
            var updated = writer.hotkeyBindings
            updated[.pushToTalk] = .legacyDefaultPushToTalk
            writer.hotkeyBindings = updated

            let reader = AppSettingsStore(defaults: defaults)
            #expect(reader.hotkeyBindings[.pushToTalk] == .legacyDefaultPushToTalk)
            #expect(defaults.integer(forKey: "tidaltype.hotkeySchemaVersion") == 2)
        }
    }
}
