import Foundation
import LayoutKit

public enum AutoLearnRejectionReason: Equatable, Sendable {
    case emptyOrWhitespace
    case invalidLength
    case invalidScript
    case invalidThaiStructure
    case alreadyKnownInTarget
    case crossLayoutDictionaryCollision
}

public enum AutoLearnValidationResult: Equatable, Sendable {
    case accepted(normalizedWord: String, language: Language)
    case rejected(AutoLearnRejectionReason)
}

public struct AutoLearnCandidateKey: Hashable, Sendable {
    public let word: String
    public let language: Language

    public init(word: String, language: Language) {
        self.word = word
        self.language = language
    }
}

public enum AutoLearnValidator {
    public static let minScalarCount = 3
    public static let maxScalarCount = 24

    public static func extractCoreWord(from text: String) -> String {
        let scalars = text.unicodeScalars
        let pairedDelimiters: [(Unicode.Scalar, Unicode.Scalar)] = [
            ("\"", "\""),
            ("(", ")"),
            ("[", "]"),
        ]
        if scalars.count >= 3,
           let first = scalars.first,
           let last = scalars.last,
           pairedDelimiters.contains(where: { $0.0 == first && $0.1 == last }) {
            return String(String.UnicodeScalarView(scalars.dropFirst().dropLast()))
        }
        if let firstScalar = scalars.first,
           TrieFilter.openPunctuationsOrQuotes.contains(firstScalar) {
            return String(String.UnicodeScalarView(scalars.dropFirst()))
        }
        return text
    }

    public static func validateLexicalForm(
        candidate: String,
        language: Language
    ) -> AutoLearnValidationResult {
        guard !candidate.isEmpty else {
            return .rejected(.emptyOrWhitespace)
        }
        for scalar in candidate.unicodeScalars {
            if scalar.value == 0x200B
                || scalar.value == 0x200C
                || scalar.value == 0x200D
                || scalar.value == 0xFEFF {
                return .rejected(.emptyOrWhitespace)
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar)
                || scalar.value < 0x20
                || scalar.value == 0x7F {
                return .rejected(.emptyOrWhitespace)
            }
        }

        let normalized = CompiledLexicon.normalizeWord(candidate)
        let scalars = Array(normalized.unicodeScalars)
        guard scalars.count >= minScalarCount && scalars.count <= maxScalarCount else {
            return .rejected(.invalidLength)
        }

        switch language {
        case .english:
            // Allow lowercase ASCII letters plus digits (e.g. "gpt5", "v2ray", "ipv6", "5ga"),
            // requiring at least one ASCII letter so pure numeric tokens ("5555", "1234") are
            // never promoted into `user.en.txt`.
            var hasLetter = false
            for scalar in scalars {
                let v = scalar.value
                if v >= 0x61 && v <= 0x7A {
                    hasLetter = true
                } else if v >= 0x30 && v <= 0x39 {
                    continue
                } else {
                    return .rejected(.invalidScript)
                }
            }
            guard hasLetter else {
                return .rejected(.invalidScript)
            }

        case .thai:
            guard scalars.allSatisfy({ isAllowedThaiScalar($0.value) }) else {
                return .rejected(.invalidScript)
            }
            if let first = scalars.first, isDisallowedLeadingThaiScalar(first.value) {
                return .rejected(.invalidThaiStructure)
            }
            if containsDoubleSaraE(scalars) {
                return .rejected(.invalidThaiStructure)
            }
            // Never auto-learn repeated "ถ" laugh strings (`ถ{3,}`) into `user.th.txt`,
            // which would shadow the `ถถถ+` -> `555+` Thai laugh replacement rule.
            if scalars.allSatisfy({ $0.value == 0x0E16 }) {
                return .rejected(.invalidThaiStructure)
            }
        }

        return .accepted(normalizedWord: normalized, language: language)
    }

    public static func validate(
        candidate: String,
        language: Language,
        thaiFilter: TrieFilter,
        englishFilter: TrieFilter,
        thaiUserDictionary: UserDictionary? = nil,
        englishUserDictionary: UserDictionary? = nil,
        thaiLayout: KeyboardLayoutID = .thaiKedmanee,
        englishLayout: KeyboardLayoutID = .usQwerty,
        mapper: LayoutMapper = LayoutMapper()
    ) -> AutoLearnValidationResult {
        let normalized: String
        switch validateLexicalForm(candidate: candidate, language: language) {
        case let .accepted(word, _):
            normalized = word
        case let .rejected(reason):
            return .rejected(reason)
        }

        let targetFilter = (language == .thai) ? thaiFilter : englishFilter
        let targetUserDict = (language == .thai) ? thaiUserDictionary : englishUserDictionary
        if targetFilter.containsExactSingleWord(normalized) || targetUserDict?.contains(normalized) == true {
            return .rejected(.alreadyKnownInTarget)
        }

        let oppositeFilter = (language == .thai) ? englishFilter : thaiFilter
        let sourceLayout = (language == .thai) ? thaiLayout : englishLayout
        let oppositeLayout = (language == .thai) ? englishLayout : thaiLayout
        let defaultSourceLayout: KeyboardLayoutID = (language == .thai) ? .thaiKedmanee : .usQwerty
        let defaultOppositeLayout: KeyboardLayoutID = (language == .thai) ? .usQwerty : .thaiKedmanee

        let layoutPairs: [(KeyboardLayoutID, KeyboardLayoutID)] = [
            (sourceLayout, oppositeLayout),
            (defaultSourceLayout, defaultOppositeLayout),
            (sourceLayout, defaultOppositeLayout),
        ]
        for (fromLayout, toLayout) in layoutPairs {
            let mapped = mapper.translateString(normalized, from: fromLayout, to: toLayout)
            if !mapped.isEmpty && oppositeFilter.containsBaseWord(mapped) {
                return .rejected(.crossLayoutDictionaryCollision)
            }
        }

        return .accepted(normalizedWord: normalized, language: language)
    }

    private static func isAllowedThaiScalar(_ value: UInt32) -> Bool {
        (value >= 0x0E01 && value <= 0x0E3A) || (value >= 0x0E40 && value <= 0x0E4E)
    }

    private static func isDisallowedLeadingThaiScalar(_ value: UInt32) -> Bool {
        if value == 0x0E31 || (value >= 0x0E34 && value <= 0x0E3A) || (value >= 0x0E47 && value <= 0x0E4E) {
            return true
        }
        switch value {
        case 0x0E2F, 0x0E30, 0x0E32, 0x0E33, 0x0E45, 0x0E46:
            return true
        default:
            return false
        }
    }

    private static func containsDoubleSaraE(_ scalars: [Unicode.Scalar]) -> Bool {
        guard scalars.count >= 2 else { return false }
        for index in 0..<(scalars.count - 1) {
            if scalars[index].value == 0x0E40 && scalars[index + 1].value == 0x0E40 {
                return true
            }
        }
        return false
    }
}

public final class AutoLearnManager: @unchecked Sendable {
    private struct SchemaVersionHeader: Decodable {
        let version: Int
    }

    private struct PersistedEntry: Codable, Equatable {
        let word: String
        let language: Language
        let count: Int
    }

    private struct PersistedState: Codable, Equatable {
        let version: Int
        let entries: [PersistedEntry]
    }

    private enum LoadedPersistenceState {
        case loaded([(key: AutoLearnCandidateKey, count: Int)])
        case unsupportedFutureVersion
    }

    private static let currentSchemaVersion = 1

    private let lock = NSLock()
    private let persistenceLock = NSLock()
    public let confirmationThreshold: Int
    public let maxEntries: Int
    public let storageURL: URL?
    private let mapper: LayoutMapper
    private let persistenceDisabledForUnsupportedVersion: Bool

    private var _isEnabled: Bool
    private var pendingStaged: AutoLearnCandidateKey?
    private var hasActiveSwitchableCycle = false
    private var suppressToggleForCurrentWord = false
    private var confirmationEntries: [(key: AutoLearnCandidateKey, count: Int)] = []
    private var writeSequence: UInt64 = 0
    private var lastPersistedSequence: UInt64 = 0

    public init(
        isEnabled: Bool = true,
        confirmationThreshold: Int = 2,
        maxEntries: Int = 256,
        mapper: LayoutMapper = LayoutMapper(),
        storageURL: URL? = nil
    ) {
        self._isEnabled = isEnabled
        self.confirmationThreshold = max(1, confirmationThreshold)
        self.maxEntries = max(1, maxEntries)
        self.mapper = mapper
        self.storageURL = storageURL
        if let storageURL {
            switch Self.loadPersistedEntries(
                from: storageURL,
                confirmationThreshold: self.confirmationThreshold,
                maxEntries: self.maxEntries
            ) {
            case let .loaded(entries):
                self.confirmationEntries = entries
                self.persistenceDisabledForUnsupportedVersion = false
            case .unsupportedFutureVersion:
                self.confirmationEntries = []
                self.persistenceDisabledForUnsupportedVersion = true
            }
        } else {
            self.persistenceDisabledForUnsupportedVersion = false
        }
    }

    public var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isEnabled
        }
        set {
            lock.lock()
            _isEnabled = newValue
            if !newValue {
                pendingStaged = nil
                hasActiveSwitchableCycle = false
                suppressToggleForCurrentWord = false
            }
            lock.unlock()
        }
    }

    public var hasActiveCycleOrStaged: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingStaged != nil || hasActiveSwitchableCycle
    }

    public var isExpectingToggleBack: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasActiveSwitchableCycle
    }

    public var pendingCandidate: (word: String, language: Language)? {
        lock.lock()
        defer { lock.unlock() }
        return pendingStaged.map { ($0.word, $0.language) }
    }

    public var trackedEntryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return confirmationEntries.count
    }

    public func confirmationCount(for word: String, language: Language) -> Int {
        let normalized = CompiledLexicon.normalizeWord(word)
        guard !normalized.isEmpty else { return 0 }
        let key = AutoLearnCandidateKey(word: normalized, language: language)
        lock.lock()
        defer { lock.unlock() }
        return confirmationEntries.first(where: { $0.key == key })?.count ?? 0
    }

    @discardableResult
    public func stageFromManualConvert(
        candidate: String,
        language: Language,
        thaiFilter: TrieFilter,
        englishFilter: TrieFilter,
        thaiUserDictionary: UserDictionary? = nil,
        englishUserDictionary: UserDictionary? = nil,
        thaiLayout: KeyboardLayoutID = .thaiKedmanee,
        englishLayout: KeyboardLayoutID = .usQwerty
    ) -> Bool {
        lock.lock()
        let enabled = _isEnabled
        let suppressed = suppressToggleForCurrentWord
        lock.unlock()

        guard enabled, !suppressed else {
            return false
        }

        let validation = AutoLearnValidator.validate(
            candidate: candidate,
            language: language,
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            thaiUserDictionary: thaiUserDictionary,
            englishUserDictionary: englishUserDictionary,
            thaiLayout: thaiLayout,
            englishLayout: englishLayout,
            mapper: mapper
        )

        lock.lock()
        defer { lock.unlock() }
        guard _isEnabled, !suppressToggleForCurrentWord else {
            return false
        }
        hasActiveSwitchableCycle = true
        switch validation {
        case let .accepted(normalizedWord, validLanguage):
            pendingStaged = AutoLearnCandidateKey(word: normalizedWord, language: validLanguage)
            return true
        case .rejected:
            pendingStaged = nil
            return false
        }
    }

    public func handleToggleBack() {
        lock.lock()
        pendingStaged = nil
        hasActiveSwitchableCycle = true
        suppressToggleForCurrentWord = true
        lock.unlock()
    }

    public func discardStaged(resetCycle: Bool = true) {
        lock.lock()
        pendingStaged = nil
        if resetCycle {
            hasActiveSwitchableCycle = false
            suppressToggleForCurrentWord = false
        }
        lock.unlock()
    }

    @discardableResult
    public func finalizeStagedIfReady(
        thaiFilter: TrieFilter,
        englishFilter: TrieFilter,
        thaiUserDictionary: UserDictionary? = nil,
        englishUserDictionary: UserDictionary? = nil
    ) -> (word: String, language: Language)? {
        lock.lock()
        let staged = pendingStaged
        let enabled = _isEnabled
        pendingStaged = nil
        hasActiveSwitchableCycle = false
        suppressToggleForCurrentWord = false

        guard enabled, let key = staged else {
            lock.unlock()
            return nil
        }

        let existingIndex = confirmationEntries.firstIndex(where: { $0.key == key })
        let newCount = (existingIndex.map { confirmationEntries[$0].count } ?? 0) + 1
        let shouldPromote = newCount >= confirmationThreshold

        if !shouldPromote {
            if let existingIndex {
                confirmationEntries.remove(at: existingIndex)
            } else if confirmationEntries.count >= maxEntries {
                confirmationEntries.removeFirst()
            }
            confirmationEntries.append((key: key, count: newCount))
            writeSequence &+= 1
            lock.unlock()

            persistLatestStateIfConfigured()
            return nil
        }

        // Release lock before writing user dictionary / filter so confirmation state is only
        // cleared from auto-learn-state.json after the promoted word is durably persisted.
        lock.unlock()

        let targetFilter = (key.language == .thai) ? thaiFilter : englishFilter
        let targetUserDict = (key.language == .thai) ? thaiUserDictionary : englishUserDictionary
        var dictAdded = false
        var dictWriteSucceeded = true
        if let targetUserDict {
            do {
                dictAdded = try targetUserDict.learnWord(key.word)
            } catch {
                dictWriteSucceeded = false
            }
        }
        let filterAdded = targetFilter.learnWord(key.word)

        if dictWriteSucceeded {
            lock.lock()
            let beforeCount = confirmationEntries.count
            confirmationEntries.removeAll { $0.key == key }
            let didMutate = (confirmationEntries.count != beforeCount)
            if didMutate {
                writeSequence &+= 1
            }
            lock.unlock()
            if didMutate {
                persistLatestStateIfConfigured()
            }
        }

        return (dictAdded || filterAdded) ? (word: key.word, language: key.language) : nil
    }

    public func clearPendingEntry(word: String, language: Language) {
        let normalized = CompiledLexicon.normalizeWord(word)
        guard !normalized.isEmpty else { return }
        let key = AutoLearnCandidateKey(word: normalized, language: language)
        lock.lock()
        let beforeCount = confirmationEntries.count
        confirmationEntries.removeAll { $0.key == key }
        let didMutate = (confirmationEntries.count != beforeCount)
        if didMutate {
            writeSequence &+= 1
        }
        lock.unlock()

        if didMutate {
            persistLatestStateIfConfigured()
        }
    }

    public func handleUndo(word: String, language: Language) {
        let normalized = CompiledLexicon.normalizeWord(word)
        lock.lock()
        pendingStaged = nil
        hasActiveSwitchableCycle = false
        suppressToggleForCurrentWord = false
        var didMutate = false
        if !normalized.isEmpty {
            let key = AutoLearnCandidateKey(word: normalized, language: language)
            let beforeCount = confirmationEntries.count
            confirmationEntries.removeAll { $0.key == key }
            didMutate = (confirmationEntries.count != beforeCount)
        }
        if didMutate {
            writeSequence &+= 1
        }
        lock.unlock()

        if didMutate {
            persistLatestStateIfConfigured()
        }
    }

    // MARK: - Crash-Safe Persistence

    private func snapshotPersistedEntriesLocked() -> [PersistedEntry] {
        guard storageURL != nil else { return [] }
        return confirmationEntries.map {
            PersistedEntry(word: $0.key.word, language: $0.key.language, count: $0.count)
        }
    }

    private func persistLatestStateIfConfigured() {
        guard let storageURL, !persistenceDisabledForUnsupportedVersion else { return }
        // Lock order is strictly `persistenceLock -> lock` (never reversed) so every disk
        // flush captures the latest in-memory snapshot and cannot regress after a transient error.
        persistenceLock.lock()
        defer { persistenceLock.unlock() }

        lock.lock()
        let currentSequence = writeSequence
        let entries = snapshotPersistedEntriesLocked()
        lock.unlock()

        guard currentSequence > lastPersistedSequence else { return }

        let state = PersistedState(version: Self.currentSchemaVersion, entries: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state) else { return }

        let fileManager = FileManager.default
        let directory = storageURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let tempURL = directory.appendingPathComponent(
                ".\(storageURL.lastPathComponent).tmp.\(UUID().uuidString)",
                isDirectory: false
            )
            defer {
                if fileManager.fileExists(atPath: tempURL.path) {
                    try? fileManager.removeItem(at: tempURL)
                }
            }

            let created = fileManager.createFile(atPath: tempURL.path, contents: nil)
            guard created else { return }
            let handle = try FileHandle(forWritingTo: tempURL)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }

            if rename(tempURL.path, storageURL.path) == 0 {
                lastPersistedSequence = currentSequence
            }
        } catch {
            // Non-fatal: keep in-memory counts functional even if disk is temporarily read-only.
        }
    }

    private static func loadPersistedEntries(
        from url: URL,
        confirmationThreshold: Int,
        maxEntries: Int
    ) -> LoadedPersistenceState {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            return .loaded([])
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .loaded([])
        }

        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(SchemaVersionHeader.self, from: data) else {
            quarantineCorruptFile(at: url, fileManager: fileManager)
            return .loaded([])
        }
        if header.version > currentSchemaVersion {
            // Preserve valid state created by a newer build untouched; run in-memory instead of quarantining.
            return .unsupportedFutureVersion
        }
        guard header.version == currentSchemaVersion,
              let decoded = try? decoder.decode(PersistedState.self, from: data) else {
            quarantineCorruptFile(at: url, fileManager: fileManager)
            return .loaded([])
        }

        var loaded: [(key: AutoLearnCandidateKey, count: Int)] = []
        for entry in decoded.entries {
            guard entry.count > 0,
                  entry.count < confirmationThreshold,
                  case let .accepted(normalized, _) = AutoLearnValidator.validateLexicalForm(
                      candidate: entry.word,
                      language: entry.language
                  ) else {
                continue
            }
            let key = AutoLearnCandidateKey(word: normalized, language: entry.language)
            if let existingIdx = loaded.firstIndex(where: { $0.key == key }) {
                let prev = loaded.remove(at: existingIdx)
                loaded.append((key: key, count: max(prev.count, entry.count)))
            } else {
                loaded.append((key: key, count: entry.count))
            }
        }

        if loaded.count > maxEntries {
            loaded = Array(loaded.suffix(maxEntries))
        }
        return .loaded(loaded)
    }

    private static func quarantineCorruptFile(at url: URL, fileManager: FileManager) {
        let epoch = Int(Date().timeIntervalSince1970)
        let directory = url.deletingLastPathComponent()
        var candidate = directory.appendingPathComponent(
            "\(url.lastPathComponent).corrupt-\(epoch)",
            isDirectory: false
        )
        if fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent(
                "\(url.lastPathComponent).corrupt-\(epoch)-\(UUID().uuidString.prefix(8))",
                isDirectory: false
            )
        }
        try? fileManager.moveItem(at: url, to: candidate)
    }
}
