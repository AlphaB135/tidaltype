import Foundation

/// Pure transcript assembly, deduplication, and Thai word-spacing normalization helpers
/// used across both live `TranscriptDiffer` streaming and `pasteboardFallback` modes.
public enum VoiceTranscriptNormalizer {
    /// Result of stripping already-committed transcript overlap from an incoming live update.
    public struct OverlapStripResult: Equatable, Sendable {
        /// Delta text ready for live `TranscriptDiffer` injection (already Thai-space normalized).
        public let text: String
        /// True when a committed prefix or boundary suffix/prefix overlap was stripped.
        /// Callers must NOT synthesize an inter-utterance space when this is true because
        /// any boundary spacing is already encoded in `text`.
        public let strippedOverlap: Bool
        /// True when the match required ignoring trailing sentence punctuation on the
        /// previously committed text (e.g. `"Hello world."` matched against `"Hello world, ..."`).
        public let strippedTrailingPunctuation: Bool

        public init(text: String, strippedOverlap: Bool, strippedTrailingPunctuation: Bool) {
            self.text = text
            self.strippedOverlap = strippedOverlap
            self.strippedTrailingPunctuation = strippedTrailingPunctuation
        }
    }

    /// Minimum scalar length required before collapsing an exact duplicate or prefix overlap.
    /// Keeps short intentional spoken repetitions (e.g. `"ok"` / `"Hello"`) intact while
    /// suppressing mid-hold cumulative clause echoes from Gemini Live.
    public static let minimumDuplicateClauseScalars = 6

    /// Minimum consecutive short Thai tokens required before treating spaces between them as
    /// ASR word-segmentation artifacts rather than intentional Thai clause breaks.
    public static let minimumTokenizedThaiRunCount = 4

    /// Maximum Unicode scalar length of each token inside a word-segmented Thai run.
    public static let maximumShortThaiTokenScalars = 8

    private static let sentencePunctuation: Set<Character> = [".", ",", "?", "!", "。", "、"]

    /// Appends or merges a newly finalized (or trailing) segment into `segments` while
    /// preventing cumulative prefix duplication (e.g. `A` followed by `A B` -> `A B`),
    /// cross-format tokenized/merged Thai duplication, and exact clause echoes (`A` -> `A`).
    public static func mergeSegment(into segments: inout [String], incoming rawSegment: String) {
        let trimmed = rawSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalizedIncoming = normalizeThaiWordSpacing(trimmed)

        // 1. Check against the most recent finalized segment.
        if let last = segments.last,
           let action = matchAgainstExisting(
               existing: last,
               incoming: trimmed,
               normalizedIncoming: normalizedIncoming
           ) {
            switch action {
            case .ignoreDuplicate:
                return
            case .replaceWithIncoming:
                segments[segments.count - 1] = trimmed
                return
            }
        }

        // 2. Check against the full joined transcript so far when multiple segments exist.
        if segments.count > 1 {
            let joinedSoFar = joinSegments(segments)
            if !joinedSoFar.isEmpty,
               let action = matchAgainstExisting(
                   existing: joinedSoFar,
                   incoming: trimmed,
                   normalizedIncoming: normalizedIncoming
               ) {
                switch action {
                case .ignoreDuplicate:
                    return
                case .replaceWithIncoming:
                    segments = [trimmed]
                    return
                }
            }
        }

        // 3. Handle suffix/prefix overlap when Gemini re-emits the tail of the prior segment.
        if let last = segments.last {
            if let overlapSuffix = longestBoundaryOverlap(
                existing: last,
                incoming: trimmed,
                minScalars: minimumDuplicateClauseScalars
            ) {
                let rawRemainder = String(trimmed.dropFirst(overlapSuffix.count))
                let trimmedRemainder = rawRemainder.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedRemainder.isEmpty {
                    return
                }
                if rawRemainder.first?.isWhitespace == true {
                    segments.append(trimmedRemainder)
                } else {
                    segments[segments.count - 1] = last + trimmedRemainder
                }
                return
            }

            let normalizedLast = normalizeThaiWordSpacing(last)
            if (normalizedLast != last || normalizedIncoming != trimmed),
               let overlapSuffix = longestBoundaryOverlap(
                   existing: normalizedLast,
                   incoming: normalizedIncoming,
                   minScalars: minimumDuplicateClauseScalars
               ) {
                let rawRemainder = String(normalizedIncoming.dropFirst(overlapSuffix.count))
                let trimmedRemainder = rawRemainder.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedRemainder.isEmpty {
                    return
                }
                if rawRemainder.first?.isWhitespace == true {
                    segments[segments.count - 1] = normalizedLast
                    segments.append(trimmedRemainder)
                } else {
                    segments[segments.count - 1] = normalizedLast + trimmedRemainder
                }
                return
            }
        }

        segments.append(trimmed)
    }

    /// Normalizes Thai word-spacing on the full incoming live transcript and strips any
    /// already-committed prefix/overlap so cumulative `interim` or `final` updates after a
    /// mid-hold `finalTranscript` never re-type previously committed clauses and stay aligned
    /// with pasteboard-mode assembly.
    public static func stripCommittedOverlap(
        incoming rawText: String,
        committedFullText: String,
        lastFinalizedSegment: String?
    ) -> OverlapStripResult {
        let normalizedFull = normalizeThaiWordSpacing(rawText)
        let rawTrimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty else {
            return OverlapStripResult(
                text: "",
                strippedOverlap: false,
                strippedTrailingPunctuation: false
            )
        }
        let normalizedTrimmed = normalizeThaiWordSpacing(rawTrimmed)

        var uniqueCandidates: [String] = []
        for rawCandidate in [committedFullText, lastFinalizedSegment].compactMap({ $0 }) {
            let trimmedCandidate = rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCandidate.isEmpty && !uniqueCandidates.contains(trimmedCandidate) {
                uniqueCandidates.append(trimmedCandidate)
            }
        }

        // Pass 1: Compare Thai-normalized incoming against Thai-normalized candidates so
        // tokenized Thai runs continuing across utterances collapse seamlessly at the boundary
        // and cross-format emissions ("เอา จริง แทบ ไม่" -> "เอาจริงแทบไม่ต้องพิมพ์แล้ว") dedup.
        for candidate in uniqueCandidates {
            let normalizedCandidate = normalizeThaiWordSpacing(candidate)
            if let result = matchOverlapPrefix(
                incoming: normalizedTrimmed,
                candidate: normalizedCandidate,
                normalizeRemainder: false
            ) {
                return result
            }
        }

        // Pass 2: Fall back to raw incoming vs raw candidate (covers when the committed
        // utterance had < 4 short Thai tokens and was not yet collapsed on screen, or when
        // normalized scalar length fell below `minimumDuplicateClauseScalars` while raw length met it).
        for candidate in uniqueCandidates {
            if let result = matchOverlapPrefix(
                incoming: rawTrimmed,
                candidate: candidate,
                normalizeRemainder: true
            ) {
                let normalizedCandidate = normalizeThaiWordSpacing(candidate)
                if normalizedCandidate != candidate {
                    if !result.strippedTrailingPunctuation {
                        if normalizedTrimmed == normalizedCandidate {
                            return OverlapStripResult(
                                text: "",
                                strippedOverlap: true,
                                strippedTrailingPunctuation: false
                            )
                        }
                        if normalizedTrimmed.hasPrefix(normalizedCandidate) {
                            return OverlapStripResult(
                                text: String(normalizedTrimmed.dropFirst(normalizedCandidate.count)),
                                strippedOverlap: true,
                                strippedTrailingPunctuation: false
                            )
                        }
                    } else if let strippedNorm = stripTrailingSentencePunctuation(normalizedCandidate) {
                        if normalizedTrimmed == strippedNorm {
                            return OverlapStripResult(
                                text: "",
                                strippedOverlap: true,
                                strippedTrailingPunctuation: true
                            )
                        }
                        if normalizedTrimmed.hasPrefix(strippedNorm) {
                            let cleaned = stripLeadingSentencePunctuation(
                                String(normalizedTrimmed.dropFirst(strippedNorm.count))
                            )
                            return OverlapStripResult(
                                text: cleaned,
                                strippedOverlap: true,
                                strippedTrailingPunctuation: true
                            )
                        }
                    }
                }
                return result
            }
        }

        // Pass 3: Boundary suffix/prefix overlap against the last finalized segment.
        if let last = lastFinalizedSegment?.trimmingCharacters(in: .whitespacesAndNewlines),
           !last.isEmpty {
            let normalizedLast = normalizeThaiWordSpacing(last)
            if let overlap = longestBoundaryOverlap(
                existing: normalizedLast,
                incoming: normalizedTrimmed,
                minScalars: minimumDuplicateClauseScalars
            ) {
                let remainder = String(normalizedTrimmed.dropFirst(overlap.count))
                return OverlapStripResult(
                    text: remainder,
                    strippedOverlap: true,
                    strippedTrailingPunctuation: false
                )
            }
            if (normalizedLast != last || normalizedTrimmed != rawTrimmed),
               let overlap = longestBoundaryOverlap(
                   existing: last,
                   incoming: rawTrimmed,
                   minScalars: minimumDuplicateClauseScalars
               ) {
                let rawRemainder = String(rawTrimmed.dropFirst(overlap.count))
                let combinedNormalized = normalizeThaiWordSpacing(last + rawRemainder)
                let remainder: String
                if combinedNormalized.hasPrefix(normalizedLast) {
                    remainder = String(combinedNormalized.dropFirst(normalizedLast.count))
                } else {
                    remainder = normalizeThaiWordSpacing(rawRemainder)
                }
                return OverlapStripResult(
                    text: remainder,
                    strippedOverlap: true,
                    strippedTrailingPunctuation: false
                )
            }
        }

        return OverlapStripResult(
            text: normalizedFull,
            strippedOverlap: false,
            strippedTrailingPunctuation: false
        )
    }

    /// Joins finalized segments with `" "` and normalizes word-by-word Thai ASR spacing
    /// artifacts without disturbing intentional Thai clause breaks or Latin/numeric spacing.
    public static func assembleFinalText(segments: [String]) -> String {
        normalizeThaiWordSpacing(joinSegments(segments))
    }

    /// Joins non-empty trimmed segments consistently with `" "`.
    public static func joinSegments(_ segments: [String]) -> String {
        segments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Collapses spaces strictly inside runs of `>= 4` consecutive short Thai tokens
    /// (`<= 8` Unicode scalars each, e.g. `"เอา จริง แทบ ไม่ ต้อง พิมพ์"` -> `"เอาจริงแทบไม่ต้องพิมพ์"`),
    /// allowing optional trailing sentence punctuation on the last token of a run,
    /// while preserving normal Thai clause breaks (`"อันนี้เทสพิมพ์ผ่านด้วยเสียง ไม่รู้ว่าโอเคไหม"`),
    /// spaces around English/Latin words (`"ของ Google"`, `"ตัว TPM"`), and numbers (`"แค่ 500,000"`).
    public static func normalizeThaiWordSpacing(_ text: String) -> String {
        guard text.contains(" ") else { return text }

        // Preserve leading/trailing whitespace verbatim for live diff alignment.
        let leadingWhitespace = String(text.prefix(while: \.isWhitespace))
        if leadingWhitespace.count == text.count {
            return text
        }
        let trailingWhitespace = String(text.reversed().prefix(while: \.isWhitespace).reversed())

        let coreStart = text.index(text.startIndex, offsetBy: leadingWhitespace.count)
        let coreEnd = text.index(text.endIndex, offsetBy: -trailingWhitespace.count)
        let core = String(text[coreStart..<coreEnd])

        let tokens = core.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard tokens.count >= minimumTokenizedThaiRunCount else { return text }

        var outputParts: [String] = []
        var index = 0
        while index < tokens.count {
            let startMatch = matchShortThaiToken(tokens[index])
            if startMatch.matches {
                var runEnd = index + 1
                if !startMatch.hasTrailingPunctuation {
                    while runEnd < tokens.count {
                        let nextMatch = matchShortThaiToken(tokens[runEnd])
                        guard nextMatch.matches else { break }
                        runEnd += 1
                        if nextMatch.hasTrailingPunctuation {
                            // End the run immediately after trailing sentence punctuation so
                            // the following clause retains its space.
                            break
                        }
                    }
                }
                let runLength = runEnd - index
                if runLength >= minimumTokenizedThaiRunCount {
                    outputParts.append(tokens[index..<runEnd].joined())
                } else {
                    outputParts.append(contentsOf: tokens[index..<runEnd])
                }
                index = runEnd
            } else {
                outputParts.append(tokens[index])
                index += 1
            }
        }

        return leadingWhitespace + outputParts.joined(separator: " ") + trailingWhitespace
    }

    /// True when `token` is non-empty, consists exclusively of Thai script characters
    /// (excluding Thai digits), and is short enough (`<= 8` scalars) to be a single segmented word.
    public static func isShortThaiWordToken(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let scalars = token.unicodeScalars
        guard scalars.count <= maximumShortThaiTokenScalars else { return false }
        for scalar in scalars {
            let v = scalar.value
            let isThaiLetterOrMark = (0x0E01...0x0E3A).contains(v) || (0x0E40...0x0E4E).contains(v)
            if !isThaiLetterOrMark {
                return false
            }
        }
        return true
    }

    // MARK: - Private Matching Helpers

    private enum ExistingMatchAction {
        case ignoreDuplicate
        case replaceWithIncoming
    }

    private static func matchAgainstExisting(
        existing: String,
        incoming: String,
        normalizedIncoming: String
    ) -> ExistingMatchAction? {
        let normalizedExisting = normalizeThaiWordSpacing(existing)
        let pairs: [(existing: String, incoming: String)] =
            (normalizedExisting == existing && normalizedIncoming == incoming)
            ? [(existing, incoming)]
            : [(normalizedExisting, normalizedIncoming), (existing, incoming)]

        for pair in pairs {
            if pair.incoming == pair.existing
                && pair.existing.unicodeScalars.count >= minimumDuplicateClauseScalars {
                return .ignoreDuplicate
            }
            if strictPrefixRemainder(of: pair.incoming, prefix: pair.existing) != nil {
                return .replaceWithIncoming
            }
            if let strippedExisting = stripTrailingSentencePunctuation(pair.existing),
               strippedExisting.unicodeScalars.count >= minimumDuplicateClauseScalars {
                // Equal-length punctuationless echo preserves the punctuated segment.
                if pair.incoming == strippedExisting {
                    return .ignoreDuplicate
                }
                if strictPrefixRemainder(of: pair.incoming, prefix: strippedExisting) != nil {
                    return .replaceWithIncoming
                }
            }
        }

        return nil
    }

    private static func matchOverlapPrefix(
        incoming: String,
        candidate: String,
        normalizeRemainder: Bool
    ) -> OverlapStripResult? {
        if incoming == candidate && candidate.unicodeScalars.count >= minimumDuplicateClauseScalars {
            return OverlapStripResult(
                text: "",
                strippedOverlap: true,
                strippedTrailingPunctuation: false
            )
        }
        if let remainder = strictPrefixRemainder(of: incoming, prefix: candidate) {
            let processed = normalizeRemainder ? normalizeThaiWordSpacing(remainder) : remainder
            return OverlapStripResult(
                text: processed,
                strippedOverlap: true,
                strippedTrailingPunctuation: false
            )
        }
        if let strippedCandidate = stripTrailingSentencePunctuation(candidate),
           strippedCandidate.unicodeScalars.count >= minimumDuplicateClauseScalars {
            if incoming == strippedCandidate {
                return OverlapStripResult(
                    text: "",
                    strippedOverlap: true,
                    strippedTrailingPunctuation: true
                )
            }
            if let remainder = strictPrefixRemainder(of: incoming, prefix: strippedCandidate) {
                let cleaned = stripLeadingSentencePunctuation(remainder)
                let processed = normalizeRemainder ? normalizeThaiWordSpacing(cleaned) : cleaned
                return OverlapStripResult(
                    text: processed,
                    strippedOverlap: true,
                    strippedTrailingPunctuation: true
                )
            }
        }
        return nil
    }

    private static func strictPrefixRemainder(of text: String, prefix: String) -> String? {
        guard prefix.unicodeScalars.count >= minimumDuplicateClauseScalars,
              text.count > prefix.count,
              text.hasPrefix(prefix) else {
            return nil
        }
        let remainder = String(text.dropFirst(prefix.count))
        if let lastPrefixChar = prefix.last,
           let firstRemainderChar = remainder.first,
           isASCIIAlphanumeric(lastPrefixChar) && isASCIIAlphanumeric(firstRemainderChar) {
            return nil
        }
        return remainder
    }

    private static func matchShortThaiToken(_ token: String) -> (matches: Bool, hasTrailingPunctuation: Bool) {
        if isShortThaiWordToken(token) {
            return (true, false)
        }
        if let stripped = stripTrailingSentencePunctuation(token), isShortThaiWordToken(stripped) {
            return (true, true)
        }
        return (false, false)
    }

    private static func isASCIIAlphanumeric(_ ch: Character) -> Bool {
        guard ch.isASCII else { return false }
        return ch.isLetter || ch.isNumber
    }

    private static func stripTrailingSentencePunctuation(_ text: String) -> String? {
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if sentencePunctuation.contains(text[prev]) {
                end = prev
            } else {
                break
            }
        }
        guard end < text.endIndex else { return nil }
        let stripped = String(text[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? nil : stripped
    }

    private static func stripLeadingSentencePunctuation(_ text: String) -> String {
        let hadLeadingWhitespace = text.first?.isWhitespace == true
        var idx = text.startIndex
        while idx < text.endIndex && text[idx].isWhitespace {
            idx = text.index(after: idx)
        }
        var punctIdx = idx
        while punctIdx < text.endIndex && sentencePunctuation.contains(text[punctIdx]) {
            punctIdx = text.index(after: punctIdx)
        }
        guard punctIdx > idx else {
            if text.allSatisfy({ $0.isWhitespace || sentencePunctuation.contains($0) }) {
                return ""
            }
            return text
        }
        let remaining = String(text[punctIdx...])
        if remaining.allSatisfy({ $0.isWhitespace || sentencePunctuation.contains($0) }) {
            return ""
        }
        if hadLeadingWhitespace && remaining.first?.isWhitespace != true {
            return " " + remaining
        }
        return remaining
    }

    private static func longestBoundaryOverlap(
        existing: String,
        incoming: String,
        minScalars: Int
    ) -> String? {
        let existingChars = Array(existing)
        let incomingChars = Array(incoming)
        let maxLen = min(existingChars.count, incomingChars.count)
        guard maxLen > 0 else { return nil }

        for length in stride(from: maxLen, through: 1, by: -1) {
            let suffixStart = existingChars.count - length
            let suffixSlice = existingChars[suffixStart...]
            let prefixSlice = incomingChars[..<length]
            if suffixSlice.elementsEqual(prefixSlice) {
                let matched = String(prefixSlice)
                guard matched.unicodeScalars.count >= minScalars,
                      let firstChar = matched.first,
                      let lastChar = matched.last else {
                    break
                }
                let validStartBoundary = (suffixStart == 0)
                    || existingChars[suffixStart - 1].isWhitespace
                    || !isASCIIAlphanumeric(firstChar)
                    || !isASCIIAlphanumeric(existingChars[suffixStart - 1])
                let validEndBoundary = (length == incomingChars.count)
                    || incomingChars[length].isWhitespace
                    || !isASCIIAlphanumeric(lastChar)
                    || !isASCIIAlphanumeric(incomingChars[length])
                if validStartBoundary && validEndBoundary {
                    return matched
                }
            }
        }
        return nil
    }
}
