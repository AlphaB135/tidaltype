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
            guard scalars.allSatisfy({ $0.value >= 0x61 && $0.value <= 0x7A }) else {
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
    private let lock = NSLock()
    public let confirmationThreshold: Int
    public let maxEntries: Int
    private let mapper: LayoutMapper

    private var _isEnabled: Bool
    private var pendingStaged: AutoLearnCandidateKey?
    private var hasActiveSwitchableCycle = false
    private var suppressToggleForCurrentWord = false
    private var confirmationEntries: [(key: AutoLearnCandidateKey, count: Int)] = []

    public init(
        isEnabled: Bool = true,
        confirmationThreshold: Int = 2,
        maxEntries: Int = 256,
        mapper: LayoutMapper = LayoutMapper()
    ) {
        self._isEnabled = isEnabled
        self.confirmationThreshold = max(1, confirmationThreshold)
        self.maxEntries = max(1, maxEntries)
        self.mapper = mapper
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

        let newCount: Int
        if let existingIndex = confirmationEntries.firstIndex(where: { $0.key == key }) {
            let entry = confirmationEntries.remove(at: existingIndex)
            newCount = entry.count + 1
            confirmationEntries.append((key: key, count: newCount))
        } else {
            newCount = 1
            if confirmationEntries.count >= maxEntries {
                confirmationEntries.removeFirst()
            }
            confirmationEntries.append((key: key, count: newCount))
        }

        let shouldPromote = newCount >= confirmationThreshold
        if shouldPromote, let promotedIndex = confirmationEntries.firstIndex(where: { $0.key == key }) {
            confirmationEntries.remove(at: promotedIndex)
        }
        lock.unlock()

        guard shouldPromote else {
            return nil
        }

        let targetFilter = (key.language == .thai) ? thaiFilter : englishFilter
        let targetUserDict = (key.language == .thai) ? thaiUserDictionary : englishUserDictionary
        let dictAdded = (try? targetUserDict?.learnWord(key.word)) ?? false
        let filterAdded = targetFilter.learnWord(key.word)
        return (dictAdded || filterAdded) ? (word: key.word, language: key.language) : nil
    }

    public func handleUndo(word: String, language: Language) {
        let normalized = CompiledLexicon.normalizeWord(word)
        lock.lock()
        pendingStaged = nil
        hasActiveSwitchableCycle = false
        suppressToggleForCurrentWord = false
        if !normalized.isEmpty {
            let key = AutoLearnCandidateKey(word: normalized, language: language)
            confirmationEntries.removeAll { $0.key == key }
        }
        lock.unlock()
    }
}
