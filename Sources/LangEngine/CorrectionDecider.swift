import Foundation
import LayoutKit

public struct CorrectionDecider: Sendable {
    public let config: EngineConfig

    private static let blockedDomainsOrExtensions: [String] = [
        ".com", ".org", ".net", ".io", ".dev", ".ai", ".th", ".app",
        ".swift", ".py", ".ts", ".js", ".json", ".md", ".txt", ".yaml", ".yml", ".sh",
        ".html", ".css", ".rs", ".go", ".c", ".cpp", ".h", ".xml", ".toml", ".env",
    ]

    private static let blockedPathPrefixes: [String] = [
        "./", "../", "~/", "/users/", "/etc/", "/var/", "/tmp/", "/opt/", "/applications/", "/library/",
    ]

    public init(config: EngineConfig = .init()) {
        self.config = config
    }

    public func decide(
        thaiFilter: TrieFilter,
        englishFilter: TrieFilter,
        currentLanguage: Language,
        rawBuffer: String,
        thaiBuffer: String,
        englishBuffer: String,
        prefixWhitelist: Set<String>
    ) -> CorrectionDecision {
        decide(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            currentLanguage: currentLanguage,
            rawBuffer: rawBuffer,
            thaiBuffer: thaiBuffer,
            englishBuffer: englishBuffer,
            prefixWhitelist: prefixWhitelist,
            atWordBoundary: false
        )
    }

    public func decide(
        thaiFilter: TrieFilter,
        englishFilter: TrieFilter,
        currentLanguage: Language,
        rawBuffer: String,
        thaiBuffer: String,
        englishBuffer: String,
        prefixWhitelist: Set<String>,
        atWordBoundary: Bool
    ) -> CorrectionDecision {
        var rawCount = 0
        var hasThai = false
        var hasASCIIAlpha = false
        var hasASCIIDigit = false
        for scalar in rawBuffer.unicodeScalars {
            rawCount += 1
            if scalar.value >= 0x0E00 && scalar.value <= 0x0E7F {
                hasThai = true
            } else if Self.isASCIIAlpha(scalar) {
                hasASCIIAlpha = true
            } else if Self.isASCIIDigit(scalar) {
                hasASCIIDigit = true
            }
            if hasThai && hasASCIIAlpha {
                return .none
            }
        }
        if rawCount < 2 {
            return .none
        }
        if currentLanguage == .thai && hasASCIIAlpha {
            return .none
        }

        // 1. Take snapshot first so digit/noise guards can avoid suppressing real Thai exact matches.
        let thaiSnap = thaiFilter.decisionSnapshot(fetchMatchIfMatched: currentLanguage == .english)
        let englishSnap = englishFilter.decisionSnapshot(fetchMatchIfMatched: currentLanguage == .thai)

        if currentLanguage == .english && hasASCIIDigit {
            if !thaiSnap.isExactMatch {
                return .none
            }
            // Pure ASCII digit strings (e.g. "42", "123", "90", "096") are always treated as numbers.
            if rawBuffer.unicodeScalars.allSatisfy(Self.isASCIIDigit) {
                return .none
            }
            // Protect 2-char digit+unit tech shorthand (e.g. "4k", "8k", "5g") even when a 2-char Thai word collides.
            if rawCount == 2 && Self.isTwoCharDigitUnitToken(rawBuffer.unicodeScalars) {
                return .none
            }
        }

        // 2. URL / Email / File path / Numeric / Acronym / CLI / Code guards.
        if Self.isNonWordNoiseToken(
            rawBuffer,
            rawCount: rawCount,
            currentLanguage: currentLanguage,
            hasThai: hasThai,
            hasASCIIAlpha: hasASCIIAlpha,
            hasASCIIDigit: hasASCIIDigit,
            thaiIsSingleWordExactMatch: thaiSnap.isExactMatch && !thaiSnap.isComposedMatch
        ) {
            return .none
        }

        let currentSnap: TrieFilter.DecisionSnapshot
        let otherSnap: TrieFilter.DecisionSnapshot
        let targetLanguage: Language
        let currentBuffer: String
        let targetBuffer: String

        switch currentLanguage {
        case .english:
            currentSnap = englishSnap
            otherSnap = thaiSnap
            targetLanguage = .thai
            currentBuffer = englishBuffer
            targetBuffer = thaiBuffer
        case .thai:
            currentSnap = thaiSnap
            otherSnap = englishSnap
            targetLanguage = .english
            currentBuffer = thaiBuffer
            targetBuffer = englishBuffer
        }

        // 3. Current language retention.
        // At a word boundary in Thai mode, allow overriding a multi-segment tryCompose
        // artifact (e.g., "ยีสส" = "ยี"+"สส" for "pull", "ดรสำ" = "ดร"+"สำ" for "file")
        // when the English target is a genuine single-word exact match.
        let allowComposedThaiToSingleEnglishOverride =
            atWordBoundary &&
            currentLanguage == .thai &&
            currentSnap.isExactMatch &&
            currentSnap.isComposedMatch &&
            otherSnap.isExactMatch &&
            !otherSnap.isComposedMatch
        if (currentSnap.isExactMatch || currentSnap.isCloseMatch) && !allowComposedThaiToSingleEnglishOverride {
            return .none
        }

        let isWhitelistedPrefix: Bool
        if prefixWhitelist.isEmpty {
            isWhitelistedPrefix = false
        } else {
            let currentLowercased = currentBuffer.lowercased()
            let currentTrimmedPrefix = Self.stripLeadingOpenPunctuation(currentLowercased)
            isWhitelistedPrefix = prefixWhitelist.contains(currentLowercased) || prefixWhitelist.contains(currentTrimmedPrefix)
        }

        if !atWordBoundary {
            if currentSnap.isExactPrefixMatch || currentSnap.isClosePrefixMatch || isWhitelistedPrefix {
                return .none
            }
        } else {
            if isWhitelistedPrefix && !otherSnap.isExactMatch {
                return .none
            }
        }

        // 3b. Thai laugh numeric pattern (Kedmanee `ถ` shares key `5`):
        // At word boundary in Thai mode, convert `ถ{3,}` (e.g. `ถถถ`, `ถถถถ`, `(ถถถถ`) to
        // matching-length `5{3,}` while keeping the active keyboard layout on `.thai` so the
        // user can immediately keep typing Thai after `5555`.
        if currentLanguage == .thai && atWordBoundary,
           let laughReplacement = Self.thaiLaughNumericReplacement(
               rawBuffer: rawBuffer,
               englishBuffer: englishBuffer
           ) {
            return .switchAndReplace(target: .thai, original: rawBuffer, replacement: laughReplacement)
        }

        // 4. Target language acceptance.
        guard otherSnap.isExactMatch || otherSnap.isCloseMatch else {
            return .none
        }
        guard let candidateMatch = otherSnap.bestMatch else {
            return .none
        }

        let targetScalarsView = targetBuffer.unicodeScalars
        let targetLen = targetScalarsView.count
        guard targetLen > 0 else { return .none }

        let leadingPunct: Unicode.Scalar?
        if let firstTarget = targetScalarsView.first, TrieFilter.openPunctuationsOrQuotes.contains(firstTarget) {
            leadingPunct = firstTarget
        } else {
            leadingPunct = nil
        }

        let effectiveTargetLen = leadingPunct == nil ? targetLen : (targetLen - 1)
        guard effectiveTargetLen > 0 else { return .none }

        let normDist = otherSnap.bestDistance / Double(effectiveTargetLen)
        let effectiveThreshold = config.thresholdMax > 0.0 ? config.thresholdMax : config.thresholdMin
        if otherSnap.isExactMatch {
            if normDist > config.epsilon && normDist > effectiveThreshold {
                return .none
            }
        } else if normDist > effectiveThreshold {
            return .none
        }

        if !atWordBoundary {
            if effectiveTargetLen < 3 {
                return .none
            }
        } else {
            if effectiveTargetLen < 2 {
                return .none
            }
            if effectiveTargetLen == 2 && !otherSnap.isExactMatch {
                return .none
            }
        }

        var replacement = candidateMatch
        if targetLanguage == .english {
            let strippedTarget = leadingPunct == nil ? targetBuffer : String(String.UnicodeScalarView(targetScalarsView.dropFirst()))
            replacement = Self.restoreEnglishCase(match: replacement, source: strippedTarget)
        }

        if let leadingPunct {
            let punctStr = String(leadingPunct)
            if !replacement.hasPrefix(punctStr) {
                replacement = punctStr + replacement
            }
        }

        return .switchAndReplace(target: targetLanguage, original: rawBuffer, replacement: replacement)
    }

    // MARK: - Guards & Helpers

    private static let trailingLaughPunctuation: Set<Unicode.Scalar> = [
        ")", "]", "}", ">", "\"", "'",
        ".", ",", "!", "?", ":", ";",
        "\u{00BB}", "\u{2019}", "\u{201D}", "\u{300D}", "\u{300F}", "\u{FF09}", "\u{3011}", "\u{300B}",
    ]

    public static func thaiLaughNumericReplacement(
        rawBuffer: String,
        englishBuffer: String
    ) -> String? {
        let rawScalars = Array(rawBuffer.unicodeScalars)
        let engScalars = Array(englishBuffer.unicodeScalars)
        guard rawScalars.count == engScalars.count, rawScalars.count >= 3 else {
            return nil
        }

        var startIndex = 0
        while startIndex < rawScalars.count && TrieFilter.openPunctuationsOrQuotes.contains(rawScalars[startIndex]) {
            startIndex += 1
        }

        var endIndex = rawScalars.count
        while endIndex > startIndex && trailingLaughPunctuation.contains(rawScalars[endIndex - 1]) {
            endIndex -= 1
        }

        let coreCount = endIndex - startIndex
        guard coreCount >= 3 else {
            return nil
        }

        for idx in startIndex..<endIndex {
            guard rawScalars[idx].value == 0x0E16 && engScalars[idx].value == 0x35 else {
                return nil
            }
        }

        let leadingPrefix = String(String.UnicodeScalarView(rawScalars[0..<startIndex]))
        let trailingSuffix = String(String.UnicodeScalarView(rawScalars[endIndex..<rawScalars.count]))
        return leadingPrefix + String(repeating: "5", count: coreCount) + trailingSuffix
    }

    private static func isNonWordNoiseToken(
        _ raw: String,
        rawCount: Int,
        currentLanguage: Language,
        hasThai: Bool,
        hasASCIIAlpha: Bool,
        hasASCIIDigit: Bool,
        thaiIsSingleWordExactMatch: Bool
    ) -> Bool {
        let utf8 = raw.utf8
        var firstByte: UInt8 = 0
        var hasFirst = false
        var hasDot = false
        var hasColon = false
        var hasAt = false
        var hasUnderscore = false
        var slashCount = 0
        var allASCIIUpperAlpha = true

        for b in utf8 {
            if !hasFirst {
                firstByte = b
                hasFirst = true
            }
            if b == 0x2E { // '.'
                hasDot = true
            } else if b == 0x3A { // ':'
                hasColon = true
            } else if b == 0x40 { // '@'
                hasAt = true
            } else if b == 0x5F { // '_'
                hasUnderscore = true
            } else if b == 0x2F { // '/'
                slashCount += 1
            }
            if b < 0x41 || b > 0x5A {
                allASCIIUpperAlpha = false
            }
        }

        // URLs, emails, and known paths
        if hasColon {
            if asciiContainsCaseInsensitive(utf8, "://") || asciiContainsCaseInsensitive(utf8, "mailto:") {
                return true
            }
        }
        if firstByte == UInt8(ascii: "w") || firstByte == UInt8(ascii: "W") {
            if asciiHasPrefixCaseInsensitive(utf8, "www.") {
                return true
            }
        }
        if hasAt && hasASCIIAlpha {
            return true
        }
        if firstByte == UInt8(ascii: ".") || firstByte == UInt8(ascii: "~") || firstByte == UInt8(ascii: "/") {
            for prefix in blockedPathPrefixes where asciiHasPrefixCaseInsensitive(utf8, prefix) {
                return true
            }
        }
        if hasDot {
            for ext in blockedDomainsOrExtensions where rawCount > ext.count && asciiHasSuffixCaseInsensitive(utf8, ext) {
                return true
            }
        }

        // Multiple slashes with ASCII segments (e.g. "a/b/c", "Sources/LangEngine/LangEngine.swift")
        if hasASCIIAlpha && slashCount >= 2 {
            return true
        }

        let scalars = raw.unicodeScalars

        // Pure numeric, IP, version, percentage (e.g. "123", "3.14", "99.5%", "192.168.1.1", "2.0.1")
        if !hasThai && !hasASCIIAlpha && hasASCIIDigit {
            var numericOnly = true
            for s in scalars {
                if isASCIIDigit(s) || s == "." || s == "," || s == ":" || s == "/" || s == "-" || s == "+" || s == "%" {
                    continue
                }
                numericOnly = false
                break
            }
            if numericOnly {
                return true
            }
        }

        // Semver like "v1.2.0"
        if (firstByte == UInt8(ascii: "v") || firstByte == UInt8(ascii: "V")) && rawCount >= 4 && hasDot {
            let afterV = scalars.dropFirst()
            if let first = afterV.first, isASCIIDigit(first) {
                if afterV.allSatisfy({ isASCIIDigit($0) || $0 == "." || $0 == "-" || isASCIIAlpha($0) }) {
                    return true
                }
            }
        }

        // Hex literal: 0x...
        if firstByte == UInt8(ascii: "0") && rawCount >= 3 {
            var iter = scalars.makeIterator()
            _ = iter.next()
            if let second = iter.next(), (second == "x" || second == "X") {
                var allHex = true
                while let s = iter.next() {
                    if !isHexDigit(s) {
                        allHex = false
                        break
                    }
                }
                if allHex {
                    return true
                }
            }
        }

        // CLI flags: "--flag", "-rf" (only ASCII letters/hyphens after leading '-').
        // Exempt `-[0-9]...` ONLY when it maps to a genuine single-word Thai exact match
        // (e.g., "-7ho" -> "ขึ้น"), while keeping letter-leading flags ("-rf", "-v",
        // "-okf", "-vFmK", "--flag", "-O2", "-j8") and non-Thai digit flags ("-7z", "-3d")
        // unconditionally suppressed.
        if firstByte == UInt8(ascii: "-") && rawCount >= 2 && hasASCIIAlpha {
            let tail = scalars.dropFirst()
            if tail.allSatisfy({ isASCIIAlpha($0) || isASCIIDigit($0) || $0 == "-" || $0 == "_" }) {
                let startsWithDigitAfterHyphen = tail.first.map(isASCIIDigit) ?? false
                if !(startsWithDigitAfterHyphen && thaiIsSingleWordExactMatch) {
                    return true
                }
            }
        }

        // snake_case identifiers (contains '_' alongside ASCII letters, when in English mode or no Thai)
        if !hasThai && hasASCIIAlpha && hasUnderscore {
            return true
        }

        // ALL_CAPS acronyms (2...10 ASCII uppercase letters, e.g. "API", "JSON", "HTTP", "CLI", "SSD").
        // Allow 2-char exact single-word Thai matches (e.g. "FC" -> "โฉ", "FV" -> "โฮ") while blocking
        // 1-char+1-char tryCompose artifacts (e.g. "DS" -> "ฏฆ") and >=3-char acronyms.
        if currentLanguage == .english && rawCount >= 2 && rawCount <= 10 && allASCIIUpperAlpha && (rawCount >= 3 || !thaiIsSingleWordExactMatch) {
            return true
        }

        return false
    }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
    }

    private static func asciiHasPrefixCaseInsensitive(_ utf8: String.UTF8View, _ asciiPrefix: String) -> Bool {
        let pBytes = asciiPrefix.utf8
        if utf8.count < pBytes.count { return false }
        var uIter = utf8.makeIterator()
        for pb in pBytes {
            guard let ub = uIter.next(), asciiLower(ub) == pb else {
                return false
            }
        }
        return true
    }

    private static func asciiHasSuffixCaseInsensitive(_ utf8: String.UTF8View, _ asciiSuffix: String) -> Bool {
        let sBytes = asciiSuffix.utf8
        if utf8.count < sBytes.count { return false }
        let start = utf8.index(utf8.endIndex, offsetBy: -sBytes.count)
        var uIdx = start
        for sb in sBytes {
            if asciiLower(utf8[uIdx]) != sb {
                return false
            }
            uIdx = utf8.index(after: uIdx)
        }
        return true
    }

    private static func asciiContainsCaseInsensitive(_ utf8: String.UTF8View, _ asciiNeedle: String) -> Bool {
        let nBytes = Array(asciiNeedle.utf8)
        let nCount = nBytes.count
        guard nCount > 0, utf8.count >= nCount else { return false }
        var idx = utf8.startIndex
        let limit = utf8.index(utf8.endIndex, offsetBy: -nCount)
        while idx <= limit {
            var matched = true
            var subIdx = idx
            for j in 0..<nCount {
                if asciiLower(utf8[subIdx]) != nBytes[j] {
                    matched = false
                    break
                }
                subIdx = utf8.index(after: subIdx)
            }
            if matched { return true }
            if idx == limit { break }
            idx = utf8.index(after: idx)
        }
        return false
    }

    private static func isTwoCharDigitUnitToken(_ scalars: String.UnicodeScalarView) -> Bool {
        var iter = scalars.makeIterator()
        guard let first = iter.next(), isASCIIDigit(first),
              let second = iter.next(), iter.next() == nil else {
            return false
        }
        switch second {
        case "k", "K", "m", "M", "g", "G", "b", "B":
            return true
        default:
            return false
        }
    }

    private static func restoreEnglishCase(match: String, source: String) -> String {
        let matchScalars = Array(match.unicodeScalars)
        let sourceScalars = Array(source.unicodeScalars)
        guard !matchScalars.isEmpty, !sourceScalars.isEmpty else { return match }

        if sourceScalars.count == matchScalars.count {
            var out = String.UnicodeScalarView()
            out.reserveCapacity(matchScalars.count)
            for i in 0..<matchScalars.count {
                let mScalar = matchScalars[i]
                let sScalar = sourceScalars[i]
                if isASCIIUppercase(sScalar) && isASCIILowercase(mScalar) {
                    out.append(Unicode.Scalar(mScalar.value - 32)!)
                } else {
                    out.append(mScalar)
                }
            }
            return String(out)
        }

        // If first letter of source is uppercase, capitalize first letter of match.
        if let firstSrc = sourceScalars.first, isASCIIUppercase(firstSrc),
           let firstMatch = matchScalars.first, isASCIILowercase(firstMatch) {
            var out = String.UnicodeScalarView()
            out.append(Unicode.Scalar(firstMatch.value - 32)!)
            for s in matchScalars.dropFirst() {
                out.append(s)
            }
            return String(out)
        }

        return match
    }

    private static func stripLeadingOpenPunctuation(_ s: String) -> String {
        guard let first = s.unicodeScalars.first,
              TrieFilter.openPunctuationsOrQuotes.contains(first) else {
            return s
        }
        return String(String.UnicodeScalarView(s.unicodeScalars.dropFirst()))
    }

    @inline(__always)
    private static func isASCIIAlpha(_ s: Unicode.Scalar) -> Bool {
        (s.value >= 0x41 && s.value <= 0x5A) || (s.value >= 0x61 && s.value <= 0x7A)
    }

    @inline(__always)
    private static func isASCIIUppercase(_ s: Unicode.Scalar) -> Bool {
        s.value >= 0x41 && s.value <= 0x5A
    }

    @inline(__always)
    private static func isASCIILowercase(_ s: Unicode.Scalar) -> Bool {
        s.value >= 0x61 && s.value <= 0x7A
    }

    @inline(__always)
    private static func isASCIIDigit(_ s: Unicode.Scalar) -> Bool {
        s.value >= 0x30 && s.value <= 0x39
    }

    @inline(__always)
    private static func isHexDigit(_ s: Unicode.Scalar) -> Bool {
        isASCIIDigit(s) || (s.value >= 0x41 && s.value <= 0x46) || (s.value >= 0x61 && s.value <= 0x66)
    }
}
