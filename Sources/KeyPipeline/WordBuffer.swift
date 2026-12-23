import Foundation
import LangEngine
import LayoutKit

public enum KeyClassifier {
    public static let spaceKeyCode: UInt16 = 49
    public static let returnKeyCode: UInt16 = 36
    public static let enterKeyCode: UInt16 = 76
    public static let tabKeyCode: UInt16 = 48
    public static let backspaceKeyCode: UInt16 = 51
    public static let forwardDeleteKeyCode: UInt16 = 117
    public static let escapeKeyCode: UInt16 = 53

    public static let editingControlKeyCodes: Set<UInt16> = [
        115, // Home
        116, // Page Up
        117, // Forward Delete
        119, // End
        121, // Page Down
        123, // Left Arrow
        124, // Right Arrow
        125, // Down Arrow
        126, // Up Arrow
    ]

    public static let functionKeyCodes: Set<UInt16> = [
        122, // F1
        120, // F2
        99,  // F3
        118, // F4
        96,  // F5
        97,  // F6
        98,  // F7
        100, // F8
        101, // F9
        109, // F10
        103, // F11
        111, // F12
        105, // F13
        107, // F14
        113, // F15
        106, // F16
        64,  // F17
        79,  // F18
        80,  // F19
        90,  // F20
    ]

    public static func classify(
        _ event: RawKeyEvent,
        translatedScalar: Unicode.Scalar? = nil
    ) -> KeyClassification {
        switch event.kind {
        case .leftMouseDown, .rightMouseDown, .tapDisabled, .tapReset, .flagsChanged, .keyUp:
            return .otherControl
        case .keyDown:
            break
        }

        if event.modifiers.contains(.command)
            || event.modifiers.contains(.control)
            || event.modifiers.contains(.option) {
            return .shortcutSuppressed
        }

        if event.keyCode == backspaceKeyCode {
            return .backspace
        }
        if event.keyCode == spaceKeyCode {
            return .space
        }
        if event.keyCode == returnKeyCode
            || event.keyCode == enterKeyCode
            || event.keyCode == tabKeyCode {
            return .otherWhitespace
        }
        if editingControlKeyCodes.contains(event.keyCode) {
            return .editingControl
        }
        if event.keyCode == escapeKeyCode || functionKeyCodes.contains(event.keyCode) {
            return .otherControl
        }

        guard let scalar = translatedScalar else {
            return .otherControl
        }
        if scalar == " " {
            return .space
        }
        if scalar.value < 0x20 || scalar.value == 0x7F {
            return .otherControl
        }
        return .text
    }
}

public enum WordBufferOutcome: Equatable, Sendable {
    case none
    case replace(
        targetLanguage: Language,
        original: String,
        replacement: String,
        trailingText: String,
        backspaceCount: Int,
        atWordBoundary: Bool
    )
}

public struct LockedClosingDelimiterUndoContext: Equatable, Sendable {
    public let fullOriginalRawText: String
    public let fullReplacementText: String
    public let originalLanguage: Language
    public let preservedPrefix: String

    public init(
        fullOriginalRawText: String,
        fullReplacementText: String,
        originalLanguage: Language,
        preservedPrefix: String = ""
    ) {
        self.fullOriginalRawText = fullOriginalRawText
        self.fullReplacementText = fullReplacementText
        self.originalLanguage = originalLanguage
        self.preservedPrefix = preservedPrefix
    }
}

public struct SwitchableWordSnapshot: Equatable, Sendable {
    public var rawText: String
    public var thaiText: String
    public var englishText: String
    public var currentLanguage: Language
    public var trailingSpaceCount: Int
    public var wasAutoCorrected: Bool
    public var autoCorrectedFromText: String?
    public var precedingScalar: Unicode.Scalar?
    public var isSameLanguageToggle: Bool

    public init(
        rawText: String,
        thaiText: String,
        englishText: String,
        currentLanguage: Language,
        trailingSpaceCount: Int = 0,
        wasAutoCorrected: Bool = false,
        autoCorrectedFromText: String? = nil,
        precedingScalar: Unicode.Scalar? = nil,
        isSameLanguageToggle: Bool = false
    ) {
        self.rawText = rawText
        self.thaiText = thaiText
        self.englishText = englishText
        self.currentLanguage = currentLanguage
        self.trailingSpaceCount = trailingSpaceCount
        self.wasAutoCorrected = wasAutoCorrected
        self.autoCorrectedFromText = autoCorrectedFromText
        self.precedingScalar = precedingScalar
        self.isSameLanguageToggle = isSameLanguageToggle
    }
}

public final class WordBuffer: @unchecked Sendable {
    public static let defaultMaxBufferScalars = 128

    private let lock = NSLock()
    private var _rawScalars = String.UnicodeScalarView()
    private var _thaiScalars = String.UnicodeScalarView()
    private var _englishScalars = String.UnicodeScalarView()
    private var _isOverflowed = false
    private var _lockedDirectionUntilBoundary = false
    private var _lockedFromLanguage: Language?
    private var _lockedToLanguage: Language?
    private var _lockedRunOriginalRaw: String?
    private var _lockedRunReplacedText: String?
    private var _lockedRunPreservedPrefix: String = ""
    private var _lockedRunFromLanguage: Language?
    private var _lockedRunSeededScalarCount: Int = 0
    private var _precedingScalar: Unicode.Scalar?
    private var _lastPreservedPrefix = ""
    private var _lastLockedClosingUndoContext: LockedClosingDelimiterUndoContext?
    private var _lastSwitchableWord: SwitchableWordSnapshot?
    private var _thaiLaughRunActive = false
    private var _thaiLaughRunLength = 0
    private var _exactThaiMatchLengths: [Int] = []
    private let mapper = LayoutMapper()

    public let thaiFilter: TrieFilter
    public let englishFilter: TrieFilter
    public let decider: CorrectionDecider
    public let prefixWhitelist: Set<String>
    public let maxBufferScalars: Int

    public init(
        thaiFilter: TrieFilter,
        englishFilter: TrieFilter,
        decider: CorrectionDecider = CorrectionDecider(),
        prefixWhitelist: Set<String> = [],
        maxBufferScalars: Int = WordBuffer.defaultMaxBufferScalars
    ) {
        self.thaiFilter = thaiFilter
        self.englishFilter = englishFilter
        self.decider = decider
        self.prefixWhitelist = prefixWhitelist
        self.maxBufferScalars = max(1, maxBufferScalars)
    }

    public var rawText: String {
        lock.lock()
        defer { lock.unlock() }
        return String(_rawScalars)
    }

    public var thaiText: String {
        lock.lock()
        defer { lock.unlock() }
        return String(_thaiScalars)
    }

    public var englishText: String {
        lock.lock()
        defer { lock.unlock() }
        return String(_englishScalars)
    }

    public var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _rawScalars.isEmpty
    }

    public var hasSwitchableWord: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _lastSwitchableWord != nil
    }

    public var lastSwitchableWord: SwitchableWordSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return _lastSwitchableWord
    }

    public func clearSwitchableWord() {
        lock.lock()
        _lastSwitchableWord = nil
        _thaiLaughRunActive = false
        _thaiLaughRunLength = 0
        lock.unlock()
    }

    public func restoreSwitchableWord(_ snapshot: SwitchableWordSnapshot?) {
        lock.lock()
        _lastSwitchableWord = snapshot
        _thaiLaughRunActive = false
        _thaiLaughRunLength = 0
        lock.unlock()
    }

    public var isInThaiLaughRun: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _thaiLaughRunActive
    }

    @discardableResult
    public func recordReplayedThaiLaughDigit() -> (original: String, replacement: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard _thaiLaughRunActive else { return nil }
        _thaiLaughRunLength += 1
        let fullOriginal = String(repeating: "ถ", count: _thaiLaughRunLength)
        let fullReplacement = String(repeating: "5", count: _thaiLaughRunLength)
        _lastSwitchableWord = SwitchableWordSnapshot(
            rawText: fullReplacement,
            thaiText: fullOriginal,
            englishText: fullReplacement,
            currentLanguage: .thai,
            trailingSpaceCount: 0,
            wasAutoCorrected: true,
            autoCorrectedFromText: fullOriginal,
            precedingScalar: nil,
            isSameLanguageToggle: true
        )
        return (original: fullOriginal, replacement: fullReplacement)
    }

    public func rollbackReplayedThaiLaughDigit() {
        lock.lock()
        defer { lock.unlock() }
        guard _thaiLaughRunActive, _thaiLaughRunLength > 3 else { return }
        _thaiLaughRunLength -= 1
        let fullOriginal = String(repeating: "ถ", count: _thaiLaughRunLength)
        let fullReplacement = String(repeating: "5", count: _thaiLaughRunLength)
        _lastSwitchableWord = SwitchableWordSnapshot(
            rawText: fullReplacement,
            thaiText: fullOriginal,
            englishText: fullReplacement,
            currentLanguage: .thai,
            trailingSpaceCount: 0,
            wasAutoCorrected: true,
            autoCorrectedFromText: fullOriginal,
            precedingScalar: nil,
            isSameLanguageToggle: true
        )
    }

    public var scalarCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _rawScalars.count
    }

    public var isOverflowed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isOverflowed
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetLocked()
    }

    public func consumeLastPreservedPrefix() -> String {
        lock.lock()
        defer { lock.unlock() }
        let prefix = _lastPreservedPrefix
        _lastPreservedPrefix = ""
        return prefix
    }

    public func consumeLastLockedClosingDelimiterUndoContext() -> LockedClosingDelimiterUndoContext? {
        lock.lock()
        defer { lock.unlock() }
        let context = _lastLockedClosingUndoContext
        _lastLockedClosingUndoContext = nil
        return context
    }

    public func removeLastScalar() {
        lock.lock()
        defer { lock.unlock() }
        removeLastLocked(granularity: .unicodeScalar)
    }

    public static func backspaceCount(
        for text: String,
        granularity: DeletionGranularity
    ) -> Int {
        switch granularity {
        case .unicodeScalar:
            return text.unicodeScalars.count
        case .graphemeCluster:
            return text.count
        }
    }

    public func append(raw: Unicode.Scalar, thai: Unicode.Scalar, english: Unicode.Scalar) {
        lock.lock()
        defer { lock.unlock() }
        if _isOverflowed {
            return
        }
        if _rawScalars.count >= maxBufferScalars {
            resetLocked(precedingScalar: nil, clearSwitchableWord: true)
            _isOverflowed = true
            return
        }
        appendLocked(raw: raw, thai: thai, english: english, currentLanguage: nil)
    }

    public func processKeyEvent(
        _ event: RawKeyEvent,
        translated: TranslatedKey?,
        currentLanguage: Language,
        correctionMode: CorrectionMode
    ) -> WordBufferOutcome {
        processKeyEvent(
            event,
            translated: translated,
            currentLanguage: currentLanguage,
            correctionMode: correctionMode,
            deletionGranularity: .unicodeScalar,
            thaiLayout: .thaiKedmanee,
            englishLayout: .usQwerty
        )
    }

    public func processKeyEvent(
        _ event: RawKeyEvent,
        translated: TranslatedKey?,
        currentLanguage: Language,
        correctionMode: CorrectionMode,
        deletionGranularity: DeletionGranularity,
        thaiLayout: KeyboardLayoutID = .thaiKedmanee,
        englishLayout: KeyboardLayoutID = .usQwerty
    ) -> WordBufferOutcome {
        if event.kind == .keyUp || event.kind == .flagsChanged {
            return .none
        }

        let classification = KeyClassifier.classify(event, translatedScalar: translated?.rawScalar)

        lock.lock()
        defer { lock.unlock() }
        _lastPreservedPrefix = ""
        _lastLockedClosingUndoContext = nil

        switch classification {
        case .shortcutSuppressed, .otherWhitespace, .editingControl, .otherControl:
            resetLocked(precedingScalar: nil)
            return .none

        case .backspace:
            if _thaiLaughRunActive {
                _thaiLaughRunActive = false
                _thaiLaughRunLength = 0
                _lastSwitchableWord = nil
                return .none
            }
            if _isOverflowed {
                return .none
            }
            if _rawScalars.isEmpty {
                _precedingScalar = nil
                if var snap = _lastSwitchableWord, snap.trailingSpaceCount > 0 {
                    snap.trailingSpaceCount -= 1
                    _lastSwitchableWord = snap
                } else {
                    _lastSwitchableWord = nil
                }
            } else {
                removeLastLocked(granularity: deletionGranularity)
            }
            return .none

        case .space:
            if _isOverflowed {
                resetLocked(precedingScalar: " ", clearSwitchableWord: true)
                return .none
            }
            guard !_rawScalars.isEmpty else {
                if var snap = _lastSwitchableWord {
                    snap.trailingSpaceCount += 1
                    _lastSwitchableWord = snap
                }
                resetLocked(precedingScalar: " ", clearSwitchableWord: false)
                return .none
            }
            let raw = String(_rawScalars)
            let thai = String(_thaiScalars)
            let english = String(_englishScalars)
            let wordPrecedingScalar = _precedingScalar
            let wasMidWordAutoCorrected = _lockedDirectionUntilBoundary
                && _lockedRunOriginalRaw != nil
                && _rawScalars.count == _lockedRunSeededScalarCount
            let midWordOriginal = wasMidWordAutoCorrected ? _lockedRunOriginalRaw : nil

            let laughReplacement = (currentLanguage == .thai && !wasMidWordAutoCorrected)
                ? CorrectionDecider.thaiLaughNumericReplacement(rawBuffer: raw, englishBuffer: english)
                : nil

            guard correctionMode == .automatic else {
                resetLocked(precedingScalar: " ", clearSwitchableWord: false)
                _lastSwitchableWord = SwitchableWordSnapshot(
                    rawText: raw,
                    thaiText: laughReplacement != nil ? raw : thai,
                    englishText: laughReplacement ?? english,
                    currentLanguage: currentLanguage,
                    trailingSpaceCount: 1,
                    wasAutoCorrected: wasMidWordAutoCorrected,
                    autoCorrectedFromText: midWordOriginal,
                    precedingScalar: wordPrecedingScalar,
                    isSameLanguageToggle: laughReplacement != nil
                )
                return .none
            }

            var decision = decider.decide(
                thaiFilter: thaiFilter,
                englishFilter: englishFilter,
                currentLanguage: currentLanguage,
                rawBuffer: raw,
                thaiBuffer: thai,
                englishBuffer: english,
                prefixWhitelist: prefixWhitelist,
                atWordBoundary: true
            )
            var closingSuffix = ""
            if case .none = decision,
               let stripped = evaluateMatchedClosingDelimiterLocked(
                   raw: raw,
                   thai: thai,
                   english: english,
                   currentLanguage: currentLanguage
               ) {
                decision = stripped.decision
                closingSuffix = stripped.closingDelimiter
            }
            if case .none = decision,
               let bracketDecision = evaluateBracketOpenFallbackLocked(
                   atWordBoundary: true,
                   currentLanguage: currentLanguage,
                   stripTrailingForClosingDelimiter: false
               ) {
                decision = bracketDecision
            }

            switch decision {
            case .none:
                resetLocked(precedingScalar: " ", clearSwitchableWord: false)
                _lastSwitchableWord = SwitchableWordSnapshot(
                    rawText: raw,
                    thaiText: laughReplacement != nil ? raw : thai,
                    englishText: laughReplacement ?? english,
                    currentLanguage: currentLanguage,
                    trailingSpaceCount: 1,
                    wasAutoCorrected: wasMidWordAutoCorrected,
                    autoCorrectedFromText: midWordOriginal,
                    precedingScalar: wordPrecedingScalar,
                    isSameLanguageToggle: laughReplacement != nil
                )
                return .none
            case let .switchAndReplace(target, original, replacement):
                if _lockedDirectionUntilBoundary && target == _lockedFromLanguage {
                    resetLocked(precedingScalar: " ", clearSwitchableWord: false)
                    _lastSwitchableWord = SwitchableWordSnapshot(
                        rawText: raw,
                        thaiText: thai,
                        englishText: english,
                        currentLanguage: currentLanguage,
                        trailingSpaceCount: 1,
                        wasAutoCorrected: wasMidWordAutoCorrected,
                        autoCorrectedFromText: midWordOriginal,
                        precedingScalar: wordPrecedingScalar
                    )
                    return .none
                }
                let fullOriginal = closingSuffix.isEmpty ? original : raw
                let fullReplacement = replacement + closingSuffix
                let preservedPrefix = graphemePreservedPrefixLocked(
                    for: fullOriginal,
                    granularity: deletionGranularity
                )
                let isSameLanguage = (target == currentLanguage)
                let snapThai: String
                let snapEnglish: String
                if isSameLanguage {
                    snapThai = (currentLanguage == .thai) ? fullOriginal : fullReplacement
                    snapEnglish = (currentLanguage == .thai) ? fullReplacement : fullOriginal
                } else {
                    snapThai = (target == .thai) ? fullReplacement : fullOriginal
                    snapEnglish = (target == .english) ? fullReplacement : fullOriginal
                }
                resetLocked(precedingScalar: " ", clearSwitchableWord: false)
                _lastPreservedPrefix = preservedPrefix
                _lastSwitchableWord = SwitchableWordSnapshot(
                    rawText: fullReplacement,
                    thaiText: snapThai,
                    englishText: snapEnglish,
                    currentLanguage: target,
                    trailingSpaceCount: 1,
                    wasAutoCorrected: true,
                    autoCorrectedFromText: fullOriginal,
                    precedingScalar: wordPrecedingScalar,
                    isSameLanguageToggle: isSameLanguage
                )
                return .replace(
                    targetLanguage: target,
                    original: fullOriginal,
                    replacement: preservedPrefix + fullReplacement,
                    trailingText: " ",
                    backspaceCount: Self.backspaceCount(for: fullOriginal, granularity: deletionGranularity) + 1,
                    atWordBoundary: true
                )
            }

        case .text:
            _lastSwitchableWord = nil
            if _isOverflowed {
                return .none
            }
            guard let translated else {
                resetLocked(precedingScalar: nil)
                return .none
            }
            if _thaiLaughRunActive {
                if correctionMode == .automatic,
                   currentLanguage == .thai,
                   translated.rawScalar.value == 0x0E16,
                   translated.englishScalar.value == 0x35 {
                    _thaiLaughRunLength += 1
                    let fullOriginal = String(repeating: "ถ", count: _thaiLaughRunLength)
                    let fullReplacement = String(repeating: "5", count: _thaiLaughRunLength)
                    _lastLockedClosingUndoContext = LockedClosingDelimiterUndoContext(
                        fullOriginalRawText: fullOriginal,
                        fullReplacementText: fullReplacement,
                        originalLanguage: .thai,
                        preservedPrefix: ""
                    )
                    _lastSwitchableWord = SwitchableWordSnapshot(
                        rawText: fullReplacement,
                        thaiText: fullOriginal,
                        englishText: fullReplacement,
                        currentLanguage: .thai,
                        trailingSpaceCount: 0,
                        wasAutoCorrected: true,
                        autoCorrectedFromText: fullOriginal,
                        precedingScalar: nil,
                        isSameLanguageToggle: true
                    )
                    return .replace(
                        targetLanguage: .thai,
                        original: "ถ",
                        replacement: "5",
                        trailingText: "",
                        backspaceCount: 1,
                        atWordBoundary: false
                    )
                }
                _thaiLaughRunActive = false
                _thaiLaughRunLength = 0
            }
            if _lockedDirectionUntilBoundary,
               let lockedTo = _lockedToLanguage,
               currentLanguage != lockedTo {
                resetLocked(precedingScalar: nil)
            }
            if correctionMode == .automatic,
               let closeReplacement = evaluateLockedClosingDelimiterLocked(
                   translated: translated,
                   currentLanguage: currentLanguage
               ) {
                let rawChar = String(translated.rawScalar)
                let bsCount = Self.backspaceCount(for: rawChar, granularity: deletionGranularity)
                var mergedUndoContext: LockedClosingDelimiterUndoContext?
                if let origPrefix = _lockedRunOriginalRaw,
                   let replPrefix = _lockedRunReplacedText,
                   let fromLang = _lockedRunFromLanguage,
                   _rawScalars.count >= _lockedRunSeededScalarCount {
                    let postReplaceRaw: String
                    switch fromLang {
                    case .english:
                        postReplaceRaw = String(_englishScalars.dropFirst(_lockedRunSeededScalarCount))
                            + String(translated.englishScalar)
                    case .thai:
                        postReplaceRaw = String(_thaiScalars.dropFirst(_lockedRunSeededScalarCount))
                            + String(translated.thaiScalar)
                    }
                    let postReplaceConverted = String(_rawScalars.dropFirst(_lockedRunSeededScalarCount)) + closeReplacement
                    mergedUndoContext = LockedClosingDelimiterUndoContext(
                        fullOriginalRawText: origPrefix + postReplaceRaw,
                        fullReplacementText: replPrefix + postReplaceConverted,
                        originalLanguage: fromLang,
                        preservedPrefix: _lockedRunPreservedPrefix
                    )
                }
                resetLocked(precedingScalar: nil)
                _lastLockedClosingUndoContext = mergedUndoContext
                return .replace(
                    targetLanguage: currentLanguage,
                    original: rawChar,
                    replacement: closeReplacement,
                    trailingText: "",
                    backspaceCount: bsCount,
                    atWordBoundary: false
                )
            }
            if _rawScalars.count >= maxBufferScalars {
                resetLocked(precedingScalar: nil, clearSwitchableWord: true)
                _isOverflowed = true
                return .none
            }
            appendLocked(
                raw: translated.rawScalar,
                thai: translated.thaiScalar,
                english: translated.englishScalar,
                currentLanguage: currentLanguage
            )
            guard correctionMode == .automatic else {
                return .none
            }
            if currentLanguage == .thai,
               hasTrailingThaiLaughTripleLocked(),
               (_rawScalars.count - 3) >= (_exactThaiMatchLengths.last ?? 0),
               !thaiFilter.isExactMatch,
               !thaiFilter.isExactPrefixMatch,
               !thaiFilter.containsExactSingleWord("ถถถ"),
               !englishFilter.isExactMatch,
               !englishFilter.isExactPrefixMatch {
                resetLocked(precedingScalar: nil, clearSwitchableWord: false)
                _thaiLaughRunActive = true
                _thaiLaughRunLength = 3
                _lastSwitchableWord = SwitchableWordSnapshot(
                    rawText: "555",
                    thaiText: "ถถถ",
                    englishText: "555",
                    currentLanguage: .thai,
                    trailingSpaceCount: 0,
                    wasAutoCorrected: true,
                    autoCorrectedFromText: "ถถถ",
                    precedingScalar: nil,
                    isSameLanguageToggle: true
                )
                return .replace(
                    targetLanguage: .thai,
                    original: "ถถถ",
                    replacement: "555",
                    trailingText: "",
                    backspaceCount: 3,
                    atWordBoundary: false
                )
            }
            let raw = String(_rawScalars)
            let thai = String(_thaiScalars)
            let english = String(_englishScalars)
            var decision = decider.decide(
                thaiFilter: thaiFilter,
                englishFilter: englishFilter,
                currentLanguage: currentLanguage,
                rawBuffer: raw,
                thaiBuffer: thai,
                englishBuffer: english,
                prefixWhitelist: prefixWhitelist,
                atWordBoundary: false
            )
            if case .none = decision,
               let bracketDecision = evaluateBracketOpenFallbackLocked(
                   atWordBoundary: false,
                   currentLanguage: currentLanguage,
                   stripTrailingForClosingDelimiter: false
               ) {
                decision = bracketDecision
            }
            switch decision {
            case .none:
                return .none
            case let .switchAndReplace(target, original, replacement):
                if _lockedDirectionUntilBoundary && target != _lockedToLanguage {
                    return .none
                }
                let targetIsExact = (target == .thai) ? thaiFilter.isExactMatch : englishFilter.isExactMatch
                guard targetIsExact else {
                    return .none
                }
                let preservedPrefix = graphemePreservedPrefixLocked(
                    for: original,
                    granularity: deletionGranularity
                )
                _lastPreservedPrefix = preservedPrefix
                let bsCount = Self.backspaceCount(for: original, granularity: deletionGranularity)
                seedAfterMidWordReplaceLocked(
                    fromLanguage: currentLanguage,
                    targetLanguage: target,
                    original: original,
                    replacement: replacement,
                    preservedPrefix: preservedPrefix,
                    thaiLayout: thaiLayout,
                    englishLayout: englishLayout
                )
                return .replace(
                    targetLanguage: target,
                    original: original,
                    replacement: preservedPrefix + replacement,
                    trailingText: "",
                    backspaceCount: bsCount,
                    atWordBoundary: false
                )
            }
        }
    }

    public func manualConvert(
        currentLanguage: Language,
        deletionGranularity: DeletionGranularity = .unicodeScalar
    ) -> WordBufferOutcome {
        lock.lock()
        defer { lock.unlock() }
        _lastPreservedPrefix = ""
        _lastLockedClosingUndoContext = nil
        _thaiLaughRunActive = false
        _thaiLaughRunLength = 0
        if _rawScalars.isEmpty {
            guard var snap = _lastSwitchableWord else {
                return .none
            }
            let targetLanguage: Language = snap.isSameLanguageToggle
                ? snap.currentLanguage
                : ((snap.currentLanguage == .english) ? .thai : .english)
            let nextWord: String
            if snap.wasAutoCorrected, let originalBeforeAuto = snap.autoCorrectedFromText {
                nextWord = originalBeforeAuto
            } else if snap.isSameLanguageToggle {
                nextWord = (snap.rawText == snap.thaiText) ? snap.englishText : snap.thaiText
            } else {
                nextWord = (targetLanguage == .thai) ? snap.thaiText : snap.englishText
            }
            let original = snap.rawText
            let trailingSpaces = String(repeating: " ", count: snap.trailingSpaceCount)
            let preservedPrefix = graphemePreservedPrefixLocked(
                for: original,
                precedingScalar: snap.precedingScalar,
                granularity: deletionGranularity
            )
            let bsCount = Self.backspaceCount(for: original, granularity: deletionGranularity) + snap.trailingSpaceCount
            snap.rawText = nextWord
            snap.currentLanguage = targetLanguage
            snap.wasAutoCorrected = false
            snap.autoCorrectedFromText = nil
            _lastSwitchableWord = snap
            _lastPreservedPrefix = preservedPrefix
            return .replace(
                targetLanguage: targetLanguage,
                original: original,
                replacement: preservedPrefix + nextWord,
                trailingText: trailingSpaces,
                backspaceCount: bsCount,
                atWordBoundary: true
            )
        }

        let raw = String(_rawScalars)
        let thai = String(_thaiScalars)
        let english = String(_englishScalars)
        let wordPrecedingScalar = _precedingScalar

        var decision = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: currentLanguage,
            rawBuffer: raw,
            thaiBuffer: thai,
            englishBuffer: english,
            prefixWhitelist: prefixWhitelist,
            atWordBoundary: true
        )
        var closingSuffix = ""
        if case .none = decision,
           let stripped = evaluateMatchedClosingDelimiterLocked(
               raw: raw,
               thai: thai,
               english: english,
               currentLanguage: currentLanguage
           ) {
            decision = stripped.decision
            closingSuffix = stripped.closingDelimiter
        }
        if case .none = decision,
           let bracketDecision = evaluateBracketOpenFallbackLocked(
               atWordBoundary: true,
               currentLanguage: currentLanguage,
               stripTrailingForClosingDelimiter: false
           ) {
            decision = bracketDecision
        }
        if case let .switchAndReplace(target, original, replacement) = decision {
            let fullOriginal = closingSuffix.isEmpty ? original : raw
            let fullReplacement = replacement + closingSuffix
            let preservedPrefix = graphemePreservedPrefixLocked(
                for: fullOriginal,
                granularity: deletionGranularity
            )
            let isSameLanguage = (target == currentLanguage)
            let snapThai: String
            let snapEnglish: String
            if isSameLanguage {
                snapThai = (currentLanguage == .thai) ? fullOriginal : fullReplacement
                snapEnglish = (currentLanguage == .thai) ? fullReplacement : fullOriginal
            } else {
                snapThai = (target == .thai) ? fullReplacement : fullOriginal
                snapEnglish = (target == .english) ? fullReplacement : fullOriginal
            }
            resetLocked(precedingScalar: nil, clearSwitchableWord: false)
            _lastPreservedPrefix = preservedPrefix
            _lastSwitchableWord = SwitchableWordSnapshot(
                rawText: fullReplacement,
                thaiText: snapThai,
                englishText: snapEnglish,
                currentLanguage: target,
                trailingSpaceCount: 0,
                wasAutoCorrected: false,
                autoCorrectedFromText: nil,
                precedingScalar: wordPrecedingScalar,
                isSameLanguageToggle: isSameLanguage
            )
            return .replace(
                targetLanguage: target,
                original: fullOriginal,
                replacement: preservedPrefix + fullReplacement,
                trailingText: "",
                backspaceCount: Self.backspaceCount(for: fullOriginal, granularity: deletionGranularity),
                atWordBoundary: true
            )
        }

        let targetLanguage: Language = (currentLanguage == .english) ? .thai : .english
        let replacement: String
        let checkScalars: String.UnicodeScalarView = (currentLanguage == .thai) ? _englishScalars : _rawScalars
        let pairs: [(Unicode.Scalar, Unicode.Scalar)] = [
            ("\"", "\""),
            ("(", ")"),
            ("[", "]"),
        ]
        if checkScalars.count >= 3,
           let first = checkScalars.first,
           let last = checkScalars.last,
           pairs.contains(where: { $0.0 == first && $0.1 == last }) {
            let innerTarget = (targetLanguage == .thai)
                ? String(_thaiScalars.dropFirst().dropLast())
                : String(_englishScalars.dropFirst().dropLast())
            replacement = String(first) + innerTarget + String(last)
        } else {
            replacement = (targetLanguage == .thai) ? thai : english
        }
        let preservedPrefix = graphemePreservedPrefixLocked(
            for: raw,
            granularity: deletionGranularity
        )
        let snapThai = (targetLanguage == .thai) ? replacement : raw
        let snapEnglish = (targetLanguage == .english) ? replacement : raw
        resetLocked(precedingScalar: nil, clearSwitchableWord: false)
        _lastPreservedPrefix = preservedPrefix
        _lastSwitchableWord = SwitchableWordSnapshot(
            rawText: replacement,
            thaiText: snapThai,
            englishText: snapEnglish,
            currentLanguage: targetLanguage,
            trailingSpaceCount: 0,
            wasAutoCorrected: false,
            autoCorrectedFromText: nil,
            precedingScalar: wordPrecedingScalar
        )
        return .replace(
            targetLanguage: targetLanguage,
            original: raw,
            replacement: preservedPrefix + replacement,
            trailingText: "",
            backspaceCount: Self.backspaceCount(for: raw, granularity: deletionGranularity),
            atWordBoundary: true
        )
    }

    private func resetLocked(
        precedingScalar: Unicode.Scalar? = nil,
        clearSwitchableWord: Bool = true
    ) {
        _rawScalars.removeAll(keepingCapacity: true)
        _thaiScalars.removeAll(keepingCapacity: true)
        _englishScalars.removeAll(keepingCapacity: true)
        _isOverflowed = false
        _lockedDirectionUntilBoundary = false
        _lockedFromLanguage = nil
        _lockedToLanguage = nil
        _lockedRunOriginalRaw = nil
        _lockedRunReplacedText = nil
        _lockedRunPreservedPrefix = ""
        _lockedRunFromLanguage = nil
        _lockedRunSeededScalarCount = 0
        _precedingScalar = precedingScalar
        _lastPreservedPrefix = ""
        _lastLockedClosingUndoContext = nil
        _thaiLaughRunActive = false
        _thaiLaughRunLength = 0
        _exactThaiMatchLengths.removeAll(keepingCapacity: true)
        if clearSwitchableWord {
            _lastSwitchableWord = nil
        }
        thaiFilter.reset()
        englishFilter.reset()
    }

    private func hasTrailingThaiLaughTripleLocked() -> Bool {
        guard _rawScalars.count >= 3, _rawScalars.count == _englishScalars.count else {
            return false
        }
        var rawIdx = _rawScalars.endIndex
        var engIdx = _englishScalars.endIndex
        for _ in 0..<3 {
            rawIdx = _rawScalars.index(before: rawIdx)
            engIdx = _englishScalars.index(before: engIdx)
            guard _rawScalars[rawIdx].value == 0x0E16 && _englishScalars[engIdx].value == 0x35 else {
                return false
            }
        }
        return true
    }

    private func seedAfterMidWordReplaceLocked(
        fromLanguage: Language,
        targetLanguage: Language,
        original: String,
        replacement: String,
        preservedPrefix: String,
        thaiLayout: KeyboardLayoutID,
        englishLayout: KeyboardLayoutID
    ) {
        _rawScalars.removeAll(keepingCapacity: true)
        _thaiScalars.removeAll(keepingCapacity: true)
        _englishScalars.removeAll(keepingCapacity: true)
        thaiFilter.reset()
        englishFilter.reset()

        let replacementScalarCount = replacement.unicodeScalars.count
        if replacementScalarCount > maxBufferScalars {
            resetLocked(precedingScalar: nil, clearSwitchableWord: true)
            _isOverflowed = true
            return
        }

        _isOverflowed = false
        _thaiLaughRunActive = false
        _thaiLaughRunLength = 0
        _exactThaiMatchLengths.removeAll(keepingCapacity: true)
        _lockedDirectionUntilBoundary = true
        _lockedFromLanguage = fromLanguage
        _lockedToLanguage = targetLanguage
        _lockedRunOriginalRaw = original
        _lockedRunReplacedText = replacement
        _lockedRunPreservedPrefix = preservedPrefix
        _lockedRunFromLanguage = fromLanguage
        _lockedRunSeededScalarCount = replacementScalarCount

        for (index, scalar) in replacement.unicodeScalars.enumerated() {
            _rawScalars.append(scalar)
            let thaiScalar: Unicode.Scalar
            let englishScalar: Unicode.Scalar
            switch targetLanguage {
            case .thai:
                thaiScalar = scalar
                if index == 0 && (scalar == "\"" || scalar == "(" || scalar == "[") {
                    englishScalar = scalar
                } else {
                    englishScalar = mapper.map(scalar, from: thaiLayout, to: englishLayout) ?? scalar
                }
            case .english:
                englishScalar = scalar
                thaiScalar = mapper.map(scalar, from: englishLayout, to: thaiLayout) ?? scalar
            }
            _thaiScalars.append(thaiScalar)
            _englishScalars.append(englishScalar)
            thaiFilter.appendScalar(thaiScalar, allowError: true, composible: true)
            englishFilter.appendScalar(englishScalar, allowError: true, composible: false)
        }
        if targetLanguage == .thai && thaiFilter.isExactMatch {
            _exactThaiMatchLengths.append(_rawScalars.count)
        }
    }

    private func removeLastLocked(granularity: DeletionGranularity) {
        guard !_rawScalars.isEmpty else { return }
        let popCount: Int
        switch granularity {
        case .unicodeScalar:
            popCount = 1
        case .graphemeCluster:
            let clusterScalars = String(_rawScalars).last?.unicodeScalars.count ?? 1
            popCount = max(1, min(clusterScalars, _rawScalars.count))
        }

        for _ in 0..<popCount {
            if !_rawScalars.isEmpty {
                _rawScalars.removeLast()
            }
            if !_thaiScalars.isEmpty {
                _thaiScalars.removeLast()
            }
            if !_englishScalars.isEmpty {
                _englishScalars.removeLast()
            }
        }
        thaiFilter.removeLast(count: popCount)
        englishFilter.removeLast(count: popCount)
        while let lastExact = _exactThaiMatchLengths.last, lastExact > _rawScalars.count {
            _exactThaiMatchLengths.removeLast()
        }
        if _rawScalars.count < _lockedRunSeededScalarCount {
            _lockedRunOriginalRaw = nil
            _lockedRunReplacedText = nil
            _lockedRunPreservedPrefix = ""
            _lockedRunFromLanguage = nil
            _lockedRunSeededScalarCount = 0
        }
        if _rawScalars.isEmpty {
            _lockedDirectionUntilBoundary = false
            _lockedFromLanguage = nil
            _lockedToLanguage = nil
        }
    }

    private func appendLocked(
        raw: Unicode.Scalar,
        thai: Unicode.Scalar,
        english: Unicode.Scalar,
        currentLanguage: Language?
    ) {
        var effectiveThai = thai
        if _rawScalars.isEmpty && currentLanguage == .english {
            if raw == "\"" || raw == "(" {
                effectiveThai = raw
            }
        }
        _rawScalars.append(raw)
        _thaiScalars.append(effectiveThai)
        _englishScalars.append(english)
        thaiFilter.appendScalar(effectiveThai, allowError: true, composible: true)
        englishFilter.appendScalar(english, allowError: true, composible: false)
        if currentLanguage == .thai && thaiFilter.isExactMatch {
            if _exactThaiMatchLengths.last != _rawScalars.count {
                _exactThaiMatchLengths.append(_rawScalars.count)
            }
        }
    }

    private func evaluateBracketOpenFallbackLocked(
        atWordBoundary: Bool,
        currentLanguage: Language,
        stripTrailingForClosingDelimiter: Bool
    ) -> CorrectionDecision? {
        let activeScalars = stripTrailingForClosingDelimiter ? _rawScalars.dropLast() : _rawScalars[...]
        let activeThaiScalars = stripTrailingForClosingDelimiter ? _thaiScalars.dropLast() : _thaiScalars[...]
        let activeEnglishScalars = stripTrailingForClosingDelimiter ? _englishScalars.dropLast() : _englishScalars[...]

        guard currentLanguage == .english,
              activeScalars.first == "[",
              activeScalars.count >= 3 else {
            return nil
        }

        if !atWordBoundary {
            if thaiFilter.isExactPrefixMatch || thaiFilter.isClosePrefixMatch {
                return nil
            }
        }

        var altThaiScalars = String.UnicodeScalarView()
        altThaiScalars.reserveCapacity(activeThaiScalars.count)
        altThaiScalars.append("[")
        for s in activeThaiScalars.dropFirst() {
            altThaiScalars.append(s)
        }

        thaiFilter.reset()
        for s in altThaiScalars {
            thaiFilter.appendScalar(s, allowError: true, composible: true)
        }

        let decision = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: currentLanguage,
            rawBuffer: String(activeScalars),
            thaiBuffer: String(altThaiScalars),
            englishBuffer: String(activeEnglishScalars),
            prefixWhitelist: prefixWhitelist,
            atWordBoundary: atWordBoundary
        )

        let accepted: Bool
        if case let .switchAndReplace(target, _, _) = decision, target == .thai {
            accepted = atWordBoundary ? true : thaiFilter.isExactMatch
        } else {
            accepted = false
        }

        if accepted {
            return decision
        }

        thaiFilter.reset()
        for s in activeThaiScalars {
            thaiFilter.appendScalar(s, allowError: true, composible: true)
        }
        return nil
    }

    private func graphemePreservedPrefixLocked(
        for original: String,
        granularity: DeletionGranularity
    ) -> String {
        graphemePreservedPrefixLocked(
            for: original,
            precedingScalar: _precedingScalar,
            granularity: granularity
        )
    }

    private func graphemePreservedPrefixLocked(
        for original: String,
        precedingScalar: Unicode.Scalar?,
        granularity: DeletionGranularity
    ) -> String {
        guard granularity == .graphemeCluster,
              let preceding = precedingScalar,
              !original.isEmpty else {
            return ""
        }
        let prefix = String(preceding)
        if (prefix + original).count == original.count {
            return prefix
        }
        return ""
    }

    private func evaluateLockedClosingDelimiterLocked(
        translated: TranslatedKey,
        currentLanguage: Language
    ) -> String? {
        guard _lockedDirectionUntilBoundary,
              _lockedFromLanguage == .english,
              _lockedToLanguage == .thai,
              currentLanguage == .thai,
              let firstRaw = _rawScalars.first else {
            return nil
        }
        let pairs: [(Unicode.Scalar, Unicode.Scalar)] = [
            ("\"", "\""),
            ("(", ")"),
            ("[", "]"),
        ]
        guard let (_, expectedClose) = pairs.first(where: { $0.0 == firstRaw }),
              translated.englishScalar == expectedClose,
              translated.rawScalar != expectedClose else {
            return nil
        }
        if expectedClose == "]" {
            thaiFilter.appendScalar(translated.thaiScalar, allowError: false, composible: false)
            let formsExactWord = thaiFilter.isExactMatch
            thaiFilter.removeLast()
            if formsExactWord {
                return nil
            }
        }
        return String(expectedClose)
    }

    private func evaluateMatchedClosingDelimiterLocked(
        raw: String,
        thai: String,
        english: String,
        currentLanguage: Language
    ) -> (decision: CorrectionDecision, closingDelimiter: String)? {
        guard _rawScalars.count >= 3 else { return nil }
        let currentMatched = (currentLanguage == .thai) ? thaiFilter.isExactMatch : englishFilter.isExactMatch
        guard !currentMatched else { return nil }

        let pairs: [(Unicode.Scalar, Unicode.Scalar)] = [
            ("\"", "\""),
            ("(", ")"),
            ("[", "]"),
        ]

        let checkScalars: String.UnicodeScalarView = (currentLanguage == .thai) ? _englishScalars : _rawScalars
        guard let first = checkScalars.first, let last = checkScalars.last else { return nil }
        guard pairs.contains(where: { $0.0 == first && $0.1 == last }) else { return nil }

        thaiFilter.removeLast()
        englishFilter.removeLast()

        let strippedRaw = String(_rawScalars.dropLast())
        let strippedThai = String(_thaiScalars.dropLast())
        let strippedEnglish = String(_englishScalars.dropLast())

        var decision = decider.decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: currentLanguage,
            rawBuffer: strippedRaw,
            thaiBuffer: strippedThai,
            englishBuffer: strippedEnglish,
            prefixWhitelist: prefixWhitelist,
            atWordBoundary: true
        )
        if case .none = decision,
           let bracketDecision = evaluateBracketOpenFallbackLocked(
               atWordBoundary: true,
               currentLanguage: currentLanguage,
               stripTrailingForClosingDelimiter: true
           ) {
            decision = bracketDecision
        }

        if case .switchAndReplace = decision {
            return (decision: decision, closingDelimiter: String(last))
        }
        return nil
    }
}
