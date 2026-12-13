import Foundation
import LayoutKit

public final class TrieFilter: @unchecked Sendable {
    public static let openPunctuationsOrQuotes: Set<Unicode.Scalar> = [
        "(", "[", "{", "<", "\"", "'",
        "\u{00AB}",
        "\u{2018}",
        "\u{201C}",
        "\u{201A}",
        "\u{201E}",
        "\u{300C}",
        "\u{300E}",
        "\u{FF08}",
        "\u{3010}",
        "\u{300A}",
    ]

    private struct StepRecord {
        let scalar: Unicode.Scalar
        let allowError: Bool
        let composible: Bool
    }

    private final class DistanceLUT {
        static let size = 256
        private let lock = NSLock()
        let tablePtr: UnsafeMutablePointer<Double>
        private var populatedRows: ContiguousArray<Bool>
        let customProvider: (any CharacterDistanceProviding)?
        let thaiModel: KeyboardDistanceModel
        let englishModel: KeyboardDistanceModel
        let fallbackSubstitution: Double

        init(
            customProvider: (any CharacterDistanceProviding)?,
            costs: KeyboardDistanceCosts
        ) {
            let count = Self.size * Self.size
            self.tablePtr = UnsafeMutablePointer<Double>.allocate(capacity: count)
            self.tablePtr.initialize(repeating: costs.substitution, count: count)
            self.populatedRows = ContiguousArray(repeating: false, count: Self.size)
            self.customProvider = customProvider
            let mapper = LayoutMapper()
            self.thaiModel = KeyboardDistanceModel(layout: .thaiKedmanee, costs: costs, mapper: mapper)
            self.englishModel = KeyboardDistanceModel(layout: .usQwerty, costs: costs, mapper: mapper)
            self.fallbackSubstitution = costs.substitution
        }

        deinit {
            tablePtr.deallocate()
        }

        @inline(__always)
        static func index(for scalar: UInt32) -> Int {
            if scalar < 128 {
                return Int(scalar)
            }
            if scalar >= 0x0E00 && scalar < 0x0E7F {
                return 128 + Int(scalar - 0x0E00)
            }
            return -1
        }

        @inline(__always)
        static func scalar(forIndex idx: Int) -> Unicode.Scalar? {
            if idx < 128 {
                return Unicode.Scalar(idx)
            }
            return Unicode.Scalar(0x0E00 + (idx - 128))
        }

        func prepareRow(for scalarVal: UInt32) -> Int {
            let rowIdx = Self.index(for: scalarVal)
            guard rowIdx >= 0 else { return -1 }
            lock.lock()
            defer { lock.unlock() }
            if populatedRows[rowIdx] { return rowIdx }

            guard let sA = Unicode.Scalar(scalarVal) else { return -1 }
            let rowBase = rowIdx * Self.size
            for colIdx in 0..<Self.size {
                if rowIdx == colIdx {
                    tablePtr[rowBase + colIdx] = 0.0
                    continue
                }
                if colIdx == 255 {
                    tablePtr[rowBase + colIdx] = fallbackSubstitution
                    continue
                }
                guard let sB = Self.scalar(forIndex: colIdx) else {
                    tablePtr[rowBase + colIdx] = fallbackSubstitution
                    continue
                }
                if let customProvider {
                    tablePtr[rowBase + colIdx] = customProvider.distance(from: sA, to: sB)
                } else if scalarVal >= 0x0E00 && scalarVal < 0x0E7F && colIdx >= 128 {
                    tablePtr[rowBase + colIdx] = thaiModel.distance(from: sA, to: sB)
                } else if scalarVal < 128 && colIdx < 128 {
                    tablePtr[rowBase + colIdx] = englishModel.distance(from: sA, to: sB)
                } else {
                    tablePtr[rowBase + colIdx] = fallbackSubstitution
                }
            }
            populatedRows[rowIdx] = true
            return rowIdx
        }
    }

    private struct DPNodeState {
        var row0: Double
        var row1: Double
        var genStamp: UInt32
        var validGen: UInt32
    }

    private struct DPSuffixState {
        var row0: Double
        var row1: Double
        var genStamp: UInt32
    }

    private final class LexiconDPState {
        let nodeCapacity: Int
        let suffixCapacity: Int
        let nodeStatePtr: UnsafeMutablePointer<DPNodeState>
        let suffixStatePtr: UnsafeMutablePointer<DPSuffixState>

        init(nodeCount: Int, suffixCount: Int) {
            let nCap = max(1, nodeCount)
            let sCap = max(1, suffixCount)
            self.nodeCapacity = nCap
            self.suffixCapacity = sCap
            self.nodeStatePtr = UnsafeMutablePointer<DPNodeState>.allocate(capacity: nCap)
            self.suffixStatePtr = UnsafeMutablePointer<DPSuffixState>.allocate(capacity: sCap)

            self.nodeStatePtr.initialize(
                repeating: DPNodeState(row0: 0.0, row1: 0.0, genStamp: 0, validGen: 0),
                count: nCap
            )
            self.suffixStatePtr.initialize(
                repeating: DPSuffixState(row0: 0.0, row1: 0.0, genStamp: 0),
                count: sCap
            )
        }

        deinit {
            nodeStatePtr.deallocate()
            suffixStatePtr.deallocate()
        }

        func clearAllStamps() {
            for i in 0..<nodeCapacity {
                nodeStatePtr[i].genStamp = 0
                nodeStatePtr[i].validGen = 0
            }
            for i in 0..<suffixCapacity {
                suffixStatePtr[i].genStamp = 0
            }
        }
    }

    private let lock = NSLock()
    public let config: EngineConfig
    private let baseLexicon: CompiledLexicon
    private var baseState: LexiconDPState

    private var userWordsSet: Set<String> = []
    private var suppressedBaseWords: Set<String> = []
    private var suppressedComposedWords: Set<String> = []
    private var suppressedSubtreeNodes: Set<Int> = []
    private var userLexicon: CompiledLexicon?
    private var userState: LexiconDPState?

    private let distanceLUT: DistanceLUT
    private var history: [StepRecord] = []
    private var lowerScalars: [UInt32] = []
    private var bufferOffset: Int = 0
    private var dpSyncedLength: Int = 0
    private var baseGen: UInt32 = 1
    private var composeMemo: ContiguousArray<UInt8> = []
    private let boundTableCapacity = 128
    private let boundTablePtr: UnsafeMutablePointer<Double> = UnsafeMutablePointer<Double>.allocate(capacity: 128)
    private var dpStackCapacity = 256
    private var dpStackPtr: UnsafeMutablePointer<DPStackFrame> = {
        let ptr = UnsafeMutablePointer<DPStackFrame>.allocate(capacity: 256)
        ptr.initialize(
            repeating: DPStackFrame(
                nodeIdx: 0,
                parentFrameIdx: -1,
                cPrev: 0.0,
                cCur: 0.0,
                childStart: 0,
                childEnd: 0,
                childCursor: 0,
                valid: false
            ),
            count: 256
        )
        return ptr
    }()

    deinit {
        dpStackPtr.deallocate()
        boundTablePtr.deallocate()
    }

    private func ensureDPStackCapacity(_ needed: Int) {
        guard needed > dpStackCapacity else { return }
        var newCap = dpStackCapacity
        while newCap < needed {
            newCap *= 2
        }
        let newPtr = UnsafeMutablePointer<DPStackFrame>.allocate(capacity: newCap)
        newPtr.initialize(from: dpStackPtr, count: dpStackCapacity)
        newPtr.advanced(by: dpStackCapacity).initialize(
            repeating: DPStackFrame(
                nodeIdx: 0,
                parentFrameIdx: -1,
                cPrev: 0.0,
                cCur: 0.0,
                childStart: 0,
                childEnd: 0,
                childCursor: 0,
                valid: false
            ),
            count: newCap - dpStackCapacity
        )
        dpStackPtr.deallocate()
        dpStackPtr = newPtr
        dpStackCapacity = newCap
    }

    private struct DPStackFrame {
        var nodeIdx: Int32
        var parentFrameIdx: Int32
        var cPrev: Double
        var cCur: Double
        var childStart: Int32
        var childEnd: Int32
        var childCursor: Int32
        var valid: Bool
    }

    private var exactNodeIndex: Int = 0
    private var exactSuffixMatchLen: Int = 0
    private var exactPathBroken: Bool = false

    private var bestMatchIsUser: Bool = false
    private var bestMatchNodeIndex: Int32 = -1
    private var bestMatchSuffixLen: Int32 = 0
    private var bestComposedMatch: String?
    private var cachedBestMatch: String?

    private var bestPrefixIsUser: Bool = false
    private var bestPrefixNodeIndex: Int32 = -1
    private var bestPrefixSuffixLen: Int32 = 0
    private var bestComposedPrefixMatch: String?
    private var cachedBestPrefixMatch: String?

    private var _bestDistance: Double = .infinity
    private var _bestPrefixDistance: Double = .infinity
    private var _exactDistance: Double = .infinity
    private var _lastStepVisitedNodes: Int = 0
    public var lastStepVisitedNodes: Int {
        lock.lock()
        defer { lock.unlock() }
        return _lastStepVisitedNodes
    }
    private var _visitedNodesInStep: Int = 0
    private var _isCloseMatch: Bool = false
    private var _isExactMatch: Bool = false
    private var _isClosePrefixMatch: Bool = false
    private var _isExactPrefixMatch: Bool = false

    public init(
        words: [String] = [],
        userWords: [String] = [],
        config: EngineConfig = .init(),
        distanceProvider: (any CharacterDistanceProviding)? = nil
    ) {
        self.config = config
        let lexicon = CompiledLexiconCache.shared.lexicon(for: words)
        self.baseLexicon = lexicon
        self.baseState = LexiconDPState(
            nodeCount: lexicon.nodes.count,
            suffixCount: lexicon.suffixArena.count
        )
        self.distanceLUT = DistanceLUT(
            customProvider: distanceProvider,
            costs: config.distanceCosts
        )
        let maxIDDouble = Double(config.maxInsertDelete)
        let minBound = config.epsilon
        for i in 0..<boundTableCapacity {
            let b = config.quota * Double(i)
            let clamped = b < maxIDDouble ? b : maxIDDouble
            boundTablePtr[i] = clamped > minBound ? clamped : minBound
        }

        for raw in userWords {
            let norm = CompiledLexicon.normalizeWord(raw)
            if !norm.isEmpty && !lexicon.contains(norm) {
                userWordsSet.insert(norm)
            }
        }
        rebuildUserLexiconIfNeeded()
        resetInternal()
    }

    public init(
        lexicon: CompiledLexicon,
        userWords: [String] = [],
        config: EngineConfig = .init(),
        distanceProvider: (any CharacterDistanceProviding)? = nil
    ) {
        self.config = config
        self.baseLexicon = lexicon
        self.baseState = LexiconDPState(
            nodeCount: lexicon.nodes.count,
            suffixCount: lexicon.suffixArena.count
        )
        self.distanceLUT = DistanceLUT(
            customProvider: distanceProvider,
            costs: config.distanceCosts
        )
        let maxIDDouble = Double(config.maxInsertDelete)
        let minBound = config.epsilon
        for i in 0..<boundTableCapacity {
            let b = config.quota * Double(i)
            let clamped = b < maxIDDouble ? b : maxIDDouble
            boundTablePtr[i] = clamped > minBound ? clamped : minBound
        }

        for raw in userWords {
            let norm = CompiledLexicon.normalizeWord(raw)
            if !norm.isEmpty && !lexicon.contains(norm) {
                userWordsSet.insert(norm)
            }
        }
        rebuildUserLexiconIfNeeded()
        resetInternal()
    }

    public var wordCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return max(0, baseLexicon.wordCount - suppressedBaseWords.count + userWordsSet.count)
    }

    public func appendScalar(_ scalar: Unicode.Scalar, allowError: Bool = true, composible: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        appendScalarInternal(scalar, allowError: allowError, composible: composible)
    }

    public func removeLast() {
        removeLast(count: 1)
    }

    public func removeLast(count: Int) {
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !history.isEmpty else { return }
        let removeCount = min(count, history.count)
        if removeCount == history.count {
            resetInternal()
            return
        }
        var remaining = history
        remaining.removeLast(removeCount)
        resetInternal()
        for step in remaining {
            appendScalarInternal(step.scalar, allowError: step.allowError, composible: step.composible)
        }
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetInternal()
    }

    @discardableResult
    public func learnWord(_ word: String) -> Bool {
        let normalized = CompiledLexicon.normalizeWord(word)
        guard !normalized.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }

        let inBase = baseLexicon.contains(normalized)
        if inBase {
            if suppressedBaseWords.remove(normalized) != nil {
                recomputeSuppressedSubtreeNodes()
                replayCurrentHistory()
                return true
            }
            return false
        }
        let unsuppressedComposed = suppressedComposedWords.remove(normalized) != nil
        let inserted = userWordsSet.insert(normalized).inserted
        if inserted {
            rebuildUserLexiconIfNeeded()
            replayCurrentHistory()
        } else if unsuppressedComposed {
            replayCurrentHistory()
        }
        return inserted || unsuppressedComposed
    }

    @discardableResult
    public func learnWords(_ words: [String]) -> [String] {
        guard !words.isEmpty else { return [] }
        let normalizedCandidates = words.map(CompiledLexicon.normalizeWord)

        lock.lock()
        defer { lock.unlock() }

        var learned: [String] = []
        learned.reserveCapacity(normalizedCandidates.count)
        var didUnsuppressBase = false
        var didInsertUser = false
        var didUnsuppressComposed = false

        for normalized in normalizedCandidates {
            guard !normalized.isEmpty else { continue }
            if baseLexicon.contains(normalized) {
                if suppressedBaseWords.remove(normalized) != nil {
                    didUnsuppressBase = true
                    learned.append(normalized)
                }
                continue
            }
            let unsuppressedComposed = suppressedComposedWords.remove(normalized) != nil
            let inserted = userWordsSet.insert(normalized).inserted
            if inserted {
                didInsertUser = true
            }
            if unsuppressedComposed {
                didUnsuppressComposed = true
            }
            if inserted || unsuppressedComposed {
                learned.append(normalized)
            }
        }

        if didUnsuppressBase {
            recomputeSuppressedSubtreeNodes()
        }
        if didInsertUser {
            rebuildUserLexiconIfNeeded()
        }
        if didUnsuppressBase || didInsertUser || didUnsuppressComposed {
            replayCurrentHistory()
        }
        return learned
    }

    @discardableResult
    public func unlearnWord(_ word: String) -> Bool {
        let normalized = CompiledLexicon.normalizeWord(word)
        guard !normalized.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }

        var removed = false
        if userWordsSet.remove(normalized) != nil {
            rebuildUserLexiconIfNeeded()
            removed = true
        }
        if baseLexicon.contains(normalized) {
            if suppressedBaseWords.insert(normalized).inserted {
                recomputeSuppressedSubtreeNodes()
                removed = true
            }
        } else if !suppressedComposedWords.contains(normalized),
                  canComposeNormalizedWord(normalized) {
            if suppressedComposedWords.insert(normalized).inserted {
                removed = true
            }
        }
        if removed {
            replayCurrentHistory()
        }
        return removed
    }

    public func containsBaseWord(_ word: String) -> Bool {
        let normalized = CompiledLexicon.normalizeWord(word)
        guard !normalized.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return baseLexicon.contains(normalized) && !suppressedBaseWords.contains(normalized)
    }

    public func containsExactSingleWord(_ word: String) -> Bool {
        let normalized = CompiledLexicon.normalizeWord(word)
        guard !normalized.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return (baseLexicon.contains(normalized) && !suppressedBaseWords.contains(normalized))
            || userWordsSet.contains(normalized)
    }

    public var isExactMatch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isExactMatch
    }

    public var isCloseMatch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isCloseMatch
    }

    public var isExactPrefixMatch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isExactPrefixMatch
    }

    public var isClosePrefixMatch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isClosePrefixMatch
    }

    public var bestMatch: String? {
        lock.lock()
        defer { lock.unlock() }
        if let cachedBestMatch {
            return cachedBestMatch
        }
        if let bestComposedMatch {
            cachedBestMatch = bestComposedMatch
            return bestComposedMatch
        }
        guard bestMatchNodeIndex >= 0 else { return nil }
        let lex = bestMatchIsUser ? (userLexicon ?? baseLexicon) : baseLexicon
        let word = lex.reconstructWord(
            nodeIndex: Int(bestMatchNodeIndex),
            suffixLength: Int(bestMatchSuffixLen)
        )
        cachedBestMatch = word
        return word
    }

    public var bestDistance: Double {
        lock.lock()
        defer { lock.unlock() }
        return _bestDistance
    }

    public var bestPrefixMatch: String? {
        lock.lock()
        defer { lock.unlock() }
        if let cachedBestPrefixMatch {
            return cachedBestPrefixMatch
        }
        if let bestComposedPrefixMatch {
            cachedBestPrefixMatch = bestComposedPrefixMatch
            return bestComposedPrefixMatch
        }
        guard bestPrefixNodeIndex >= 0 else { return nil }
        let lex = bestPrefixIsUser ? (userLexicon ?? baseLexicon) : baseLexicon
        let word = lex.reconstructWord(
            nodeIndex: Int(bestPrefixNodeIndex),
            suffixLength: Int(bestPrefixSuffixLen)
        )
        cachedBestPrefixMatch = word
        return word
    }

    public var bestPrefixDistance: Double {
        lock.lock()
        defer { lock.unlock() }
        return _bestPrefixDistance
    }

    public var exactDistance: Double {
        lock.lock()
        defer { lock.unlock() }
        return _exactDistance
    }

    struct DecisionSnapshot {
        let isExactMatch: Bool
        let isCloseMatch: Bool
        let isExactPrefixMatch: Bool
        let isClosePrefixMatch: Bool
        let isComposedMatch: Bool
        let bestDistance: Double
        let bestMatch: String?
    }

    func decisionSnapshot(fetchMatchIfMatched: Bool) -> DecisionSnapshot {
        lock.lock()
        defer { lock.unlock() }
        var match: String?
        if fetchMatchIfMatched && (_isExactMatch || _isCloseMatch) {
            if let cachedBestMatch {
                match = cachedBestMatch
            } else if let bestComposedMatch {
                cachedBestMatch = bestComposedMatch
                match = bestComposedMatch
            } else if bestMatchNodeIndex >= 0 {
                let lex = bestMatchIsUser ? (userLexicon ?? baseLexicon) : baseLexicon
                let word = lex.reconstructWord(
                    nodeIndex: Int(bestMatchNodeIndex),
                    suffixLength: Int(bestMatchSuffixLen)
                )
                cachedBestMatch = word
                match = word
            }
        }
        return DecisionSnapshot(
            isExactMatch: _isExactMatch,
            isCloseMatch: _isCloseMatch,
            isExactPrefixMatch: _isExactPrefixMatch,
            isClosePrefixMatch: _isClosePrefixMatch,
            isComposedMatch: bestComposedMatch != nil,
            bestDistance: _bestDistance,
            bestMatch: match
        )
    }

    // MARK: - Internal Implementation

    private func rebuildUserLexiconIfNeeded() {
        if userWordsSet.isEmpty {
            userLexicon = nil
            userState = nil
        } else {
            let lex = CompiledLexicon(words: Array(userWordsSet))
            userLexicon = lex
            userState = LexiconDPState(
                nodeCount: lex.nodes.count,
                suffixCount: lex.suffixArena.count
            )
        }
    }

    private func replayCurrentHistory() {
        let saved = history
        resetInternal()
        for step in saved {
            appendScalarInternal(step.scalar, allowError: step.allowError, composible: step.composible)
        }
    }

    private func recomputeSuppressedSubtreeNodes() {
        suppressedSubtreeNodes.removeAll(keepingCapacity: true)
        guard !suppressedBaseWords.isEmpty else { return }

        var allAncestors: Set<Int> = []
        var suppressedLeafOrTerminalNodes: Set<Int> = []

        for word in suppressedBaseWords {
            let scalars = word.unicodeScalars.map(\.value)
            let match = baseLexicon.matchScalars(scalars)
            guard match.isExact else { continue }
            let nodeIdx = match.nodeIndex
            let node = baseLexicon.nodes[nodeIdx]
            if node.hasSuffix {
                suppressedSubtreeNodes.insert(nodeIdx)
                let p = Int(baseLexicon.parentIndices[nodeIdx])
                if p > 0 { allAncestors.insert(p) }
            } else {
                suppressedLeafOrTerminalNodes.insert(nodeIdx)
                if node.childCount == 0 {
                    suppressedSubtreeNodes.insert(nodeIdx)
                } else {
                    allAncestors.insert(nodeIdx)
                }
                let p = Int(baseLexicon.parentIndices[nodeIdx])
                if p > 0 { allAncestors.insert(p) }
            }
        }

        var frontier = Array(allAncestors)
        while let cur = frontier.popLast() {
            let p = Int(baseLexicon.parentIndices[cur])
            if p > 0 && allAncestors.insert(p).inserted {
                frontier.append(p)
            }
        }

        for idx in allAncestors.sorted(by: >) {
            let node = baseLexicon.nodes[idx]
            if node.isTerminal && !suppressedLeafOrTerminalNodes.contains(idx) {
                continue
            }
            let start = Int(node.childStart)
            let end = start + Int(node.childCount)
            var allChildrenSuppressed = true
            for c in start..<end {
                if !suppressedSubtreeNodes.contains(c) {
                    allChildrenSuppressed = false
                    break
                }
            }
            if allChildrenSuppressed {
                suppressedSubtreeNodes.insert(idx)
            }
        }
    }

    private func resetInternal() {
        history.removeAll(keepingCapacity: history.capacity <= 512)
        if dpStackCapacity > 512 {
            dpStackPtr.deallocate()
            dpStackCapacity = 256
            let newPtr = UnsafeMutablePointer<DPStackFrame>.allocate(capacity: 256)
            newPtr.initialize(
                repeating: DPStackFrame(
                    nodeIdx: 0,
                    parentFrameIdx: -1,
                    cPrev: 0.0,
                    cCur: 0.0,
                    childStart: 0,
                    childEnd: 0,
                    childCursor: 0,
                    valid: false
                ),
                count: 256
            )
            dpStackPtr = newPtr
        }
        if composeMemo.count > 512 {
            composeMemo = ContiguousArray(repeating: 0, count: 64)
        }
        resetDPStatePreservingHistory(keepLowerCapacity: lowerScalars.capacity <= 512)
    }

    private func resetDPStatePreservingHistory(keepLowerCapacity: Bool = true) {
        let prevLen = lowerScalars.count
        lowerScalars.removeAll(keepingCapacity: keepLowerCapacity)
        bufferOffset = 0
        dpSyncedLength = 0
        exactNodeIndex = 0
        exactSuffixMatchLen = 0
        exactPathBroken = false

        let advance = UInt32(max(256, prevLen + 16))
        if UInt64(baseGen) + UInt64(advance) + 1024 > UInt64(UInt32.max) {
            baseGen = 1
            baseState.clearAllStamps()
            userState?.clearAllStamps()
        } else {
            baseGen &+= advance
        }

        baseState.nodeStatePtr[0] = DPNodeState(row0: 0.0, row1: 0.0, genStamp: baseGen, validGen: baseGen)
        if let userState {
            userState.nodeStatePtr[0] = DPNodeState(row0: 0.0, row1: 0.0, genStamp: baseGen, validGen: baseGen)
        }

        clearMatchState()
    }

    private func clearMatchState() {
        bestMatchIsUser = false
        bestMatchNodeIndex = -1
        bestMatchSuffixLen = 0
        bestComposedMatch = nil
        cachedBestMatch = nil

        bestPrefixIsUser = false
        bestPrefixNodeIndex = -1
        bestPrefixSuffixLen = 0
        bestComposedPrefixMatch = nil
        cachedBestPrefixMatch = nil

        _bestDistance = .infinity
        _bestPrefixDistance = .infinity
        _exactDistance = .infinity
        _isCloseMatch = false
        _isExactMatch = false
        _isClosePrefixMatch = false
        _isExactPrefixMatch = false
    }

    private func appendScalarInternal(_ scalar: Unicode.Scalar, allowError: Bool, composible: Bool) {
        history.append(StepRecord(scalar: scalar, allowError: allowError, composible: composible))

        let v = scalar.value
        let isThaiFast = v >= 0x0E00 && v < 0x0E7F && !isThaiSaraAmCollapse(v)
        if v < 0x80 || isThaiFast {
            let lowerVal: UInt32 = (v >= 0x41 && v <= 0x5A) ? (v &+ 32) : v
            feedNormalizedScalar(lowerVal, allowError: allowError, composible: composible)
            return
        }

        replayNormalizedHistory()
    }

    private func isThaiSaraAmCollapse(_ v: UInt32) -> Bool {
        guard v == 0x0E32 else { return false }
        let cnt = lowerScalars.count
        if cnt >= 1 && lowerScalars[cnt - 1] == 0x0E4D {
            return true
        }
        if cnt >= 2 && lowerScalars[cnt - 2] == 0x0E4D && lowerScalars[cnt - 1] >= 0x0E48 && lowerScalars[cnt - 1] <= 0x0E4B {
            return true
        }
        return false
    }

    private func replayNormalizedHistory() {
        var rawView = String.UnicodeScalarView()
        rawView.reserveCapacity(history.count)
        for step in history {
            rawView.append(step.scalar)
        }
        let normalized = CompiledLexicon.normalizeInputString(String(rawView))
        let normScalars = Array(normalized.unicodeScalars)
        resetDPStatePreservingHistory()
        guard !normScalars.isEmpty, let lastStep = history.last else {
            return
        }
        let k = normScalars.count
        for (idx, s) in normScalars.enumerated() {
            let stepRecord = (idx == k - 1) ? lastStep : history[min(idx, history.count - 1)]
            feedNormalizedScalar(s.value, allowError: stepRecord.allowError, composible: stepRecord.composible)
        }
    }

    private func feedNormalizedScalar(_ lowerVal: UInt32, allowError: Bool, composible: Bool) {
        lowerScalars.append(lowerVal)

        let m = lowerScalars.count
        if m == 1, let scalar = Unicode.Scalar(lowerVal), Self.openPunctuationsOrQuotes.contains(scalar) {
            bufferOffset = 1
        }

        // Advance exact path cursor incrementally for fast exact/prefix lookups.
        advanceExactPath(scalarVal: lowerVal, stepIndex: m)

        if !allowError {
            clearMatchState()
            updateExactMatchOnly(composible: composible)
            return
        }

        let effectiveM = m - bufferOffset
        if effectiveM <= 0 {
            _lastStepVisitedNodes = 0
            clearMatchState()
            return
        }

        // Ensure baseGen has headroom for long tokens without overflow.
        if baseGen > 1 && (m > Int(UInt32.max - 2) || UInt64(baseGen) + UInt64(m) + 2 >= UInt64(UInt32.max)) {
            baseGen = 1
            baseState.clearAllStamps()
            userState?.clearAllStamps()
            replayNormalizedHistory()
            return
        }

        if dpSyncedLength < effectiveM - 1 {
            for stepM in (dpSyncedLength + 1)..<effectiveM {
                let stepScalarVal = lowerScalars[bufferOffset + stepM - 1]
                runDPStep(effectiveM: stepM, lowerVal: stepScalarVal)
            }
            dpSyncedLength = effectiveM - 1
        }

        runDPStep(effectiveM: effectiveM, lowerVal: lowerVal)
        dpSyncedLength = effectiveM

        let maxBound = Double(config.maxInsertDelete)
        let rawThreshold = config.quota * Double(effectiveM)
        let cappedThreshold = rawThreshold < maxBound ? rawThreshold : maxBound
        let threshold = max(cappedThreshold, config.epsilon)
        let hasMatch = (bestMatchNodeIndex >= 0)
        let hasPrefix = (bestPrefixNodeIndex >= 0)

        _isCloseMatch = hasMatch && (_bestDistance < threshold)
        _isExactMatch = hasMatch && (_bestDistance < config.epsilon)
        _isClosePrefixMatch = hasPrefix && (_bestPrefixDistance < threshold)
        _isExactPrefixMatch = hasPrefix && (_bestPrefixDistance < config.epsilon)

        // Iterative compound composition for unspaced Thai words when no single-word exact match was found.
        if composible && !_isExactMatch && effectiveM >= 2 {
            let (matched, exact) = tryCompose(at: bufferOffset)
            if exact {
                let composed = String(String.UnicodeScalarView(lowerScalars[bufferOffset...].compactMap(Unicode.Scalar.init)))
                if !isComposedWordSuppressed(composed) {
                    bestComposedMatch = composed
                    cachedBestMatch = composed
                    bestComposedPrefixMatch = composed
                    cachedBestPrefixMatch = composed
                    bestPrefixNodeIndex = -1
                    bestPrefixSuffixLen = 0
                    _bestDistance = 0.0
                    _bestPrefixDistance = 0.0
                    _exactDistance = 0.0
                    _isExactMatch = true
                    _isCloseMatch = true
                    _isExactPrefixMatch = true
                    _isClosePrefixMatch = true
                }
            } else if matched {
                let composedPrefix = String(String.UnicodeScalarView(lowerScalars[bufferOffset...].compactMap(Unicode.Scalar.init)))
                if !isComposedWordSuppressed(composedPrefix) {
                    bestComposedPrefixMatch = composedPrefix
                    cachedBestPrefixMatch = composedPrefix
                    bestPrefixNodeIndex = -1
                    bestPrefixSuffixLen = 0
                    _bestPrefixDistance = 0.0
                    _isExactPrefixMatch = true
                    _isClosePrefixMatch = true
                }
            }
        }
    }

    private func runDPStep(effectiveM: Int, lowerVal: UInt32) {
        clearMatchState()
        _visitedNodesInStep = 0
        let prevGen = baseGen &+ UInt32(effectiveM - 1)
        let curGen = baseGen &+ UInt32(effectiveM)
        let curIsOdd = (effectiveM & 1) == 1
        let distRowIdx = distanceLUT.prepareRow(for: lowerVal)

        if effectiveM == 1 && config.maxInsertDelete == 3 && config.addDistance == 1.0 && config.deleteDistance == 1.0 {
            updateDPStepOne(
                lexicon: baseLexicon,
                state: baseState,
                isUserLexicon: false,
                lowerVal: lowerVal,
                distRowIdx: distRowIdx,
                curGen: curGen
            )
            if let userLexicon, let userState {
                updateDPStepOne(
                    lexicon: userLexicon,
                    state: userState,
                    isUserLexicon: true,
                    lowerVal: lowerVal,
                    distRowIdx: distRowIdx,
                    curGen: curGen
                )
            }
        } else if effectiveM == 2 && config.maxInsertDelete == 3 && config.addDistance == 1.0 && config.deleteDistance == 1.0 {
            updateDPStepTwo(
                lexicon: baseLexicon,
                state: baseState,
                isUserLexicon: false,
                lowerVal: lowerVal,
                distRowIdx: distRowIdx,
                prevGen: prevGen,
                curGen: curGen
            )
            if let userLexicon, let userState {
                updateDPStepTwo(
                    lexicon: userLexicon,
                    state: userState,
                    isUserLexicon: true,
                    lowerVal: lowerVal,
                    distRowIdx: distRowIdx,
                    prevGen: prevGen,
                    curGen: curGen
                )
            }
        } else {
            updateDP(
                lexicon: baseLexicon,
                state: baseState,
                isUserLexicon: false,
                m: effectiveM,
                lowerVal: lowerVal,
                distRowIdx: distRowIdx,
                prevGen: prevGen,
                curGen: curGen,
                curIsOdd: curIsOdd
            )

            if let userLexicon, let userState {
                updateDP(
                    lexicon: userLexicon,
                    state: userState,
                    isUserLexicon: true,
                    m: effectiveM,
                    lowerVal: lowerVal,
                    distRowIdx: distRowIdx,
                    prevGen: prevGen,
                    curGen: curGen,
                    curIsOdd: curIsOdd
                )
            }
        }

        _lastStepVisitedNodes = _visitedNodesInStep
    }

    private func advanceExactPath(scalarVal: UInt32, stepIndex: Int) {
        if stepIndex == 1 && bufferOffset == 1 {
            exactNodeIndex = 0
            exactSuffixMatchLen = 0
            exactPathBroken = false
            return
        }
        guard !exactPathBroken else { return }

        let nodesPtr = baseLexicon.nodesPtr
        let suffixPtr = baseLexicon.suffixPtr

        if exactSuffixMatchLen > 0 {
            let node = nodesPtr[exactNodeIndex]
            let sCount = Int(node.suffixCount)
            if exactSuffixMatchLen < sCount {
                let expected = suffixPtr[Int(node.suffixStart) + exactSuffixMatchLen]
                if expected == scalarVal {
                    exactSuffixMatchLen += 1
                    return
                }
            }
            exactPathBroken = true
            return
        }

        let curNode = nodesPtr[exactNodeIndex]
        if curNode.suffixCount > 0 {
            let expected = suffixPtr[Int(curNode.suffixStart)]
            if expected == scalarVal {
                exactSuffixMatchLen = 1
                return
            }
            exactPathBroken = true
            return
        }

        if let nextIdx = baseLexicon.childIndexPtr(of: exactNodeIndex, scalar: scalarVal) {
            exactNodeIndex = nextIdx
            exactSuffixMatchLen = 0
        } else {
            exactPathBroken = true
        }
    }

    private func updateExactMatchOnly(composible: Bool) {
        let effectiveLen = lowerScalars.count - bufferOffset
        if effectiveLen <= 0 {
            return
        }

        if composible {
            let (matched, exact) = tryCompose(at: bufferOffset)
            if exact {
                let composed = String(String.UnicodeScalarView(lowerScalars[bufferOffset...].compactMap(Unicode.Scalar.init)))
                if !isComposedWordSuppressed(composed) {
                    bestComposedMatch = composed
                    cachedBestMatch = composed
                    bestComposedPrefixMatch = composed
                    cachedBestPrefixMatch = composed
                    bestPrefixNodeIndex = -1
                    bestPrefixSuffixLen = 0
                    _bestDistance = 0.0
                    _bestPrefixDistance = 0.0
                    _exactDistance = 0.0
                    _isExactMatch = true
                    _isCloseMatch = true
                    _isExactPrefixMatch = true
                    _isClosePrefixMatch = true
                    return
                }
            } else if matched {
                let composedPrefix = String(String.UnicodeScalarView(lowerScalars[bufferOffset...].compactMap(Unicode.Scalar.init)))
                if !isComposedWordSuppressed(composedPrefix) {
                    bestComposedPrefixMatch = composedPrefix
                    cachedBestPrefixMatch = composedPrefix
                    bestPrefixNodeIndex = -1
                    bestPrefixSuffixLen = 0
                    _bestPrefixDistance = 0.0
                    _isExactPrefixMatch = true
                    _isClosePrefixMatch = true
                    return
                }
            }
        }

        // Check exact single-word match in baseLexicon + userLexicon
        var exactHit = false
        var prefixHit = false

        if !exactPathBroken {
            let node = baseLexicon.nodes[exactNodeIndex]
            if node.suffixCount > 0 {
                let sCount = Int(node.suffixCount)
                let suppressed = !suppressedBaseWords.isEmpty && isBaseWordSuppressed(nodeIndex: exactNodeIndex, suffixLength: sCount)
                if !suppressed {
                    if exactSuffixMatchLen == sCount {
                        exactHit = true
                        bestMatchIsUser = false
                        bestMatchNodeIndex = Int32(exactNodeIndex)
                        bestMatchSuffixLen = Int32(sCount)
                    } else {
                        prefixHit = true
                        bestPrefixIsUser = false
                        bestPrefixNodeIndex = Int32(exactNodeIndex)
                        bestPrefixSuffixLen = Int32(exactSuffixMatchLen)
                    }
                }
            } else {
                if node.isTerminal {
                    if suppressedBaseWords.isEmpty || !isBaseWordSuppressed(nodeIndex: exactNodeIndex, suffixLength: 0) {
                        exactHit = true
                        bestMatchIsUser = false
                        bestMatchNodeIndex = Int32(exactNodeIndex)
                        bestMatchSuffixLen = 0
                    }
                }
                let subtreeSuppressed = !suppressedSubtreeNodes.isEmpty && suppressedSubtreeNodes.contains(exactNodeIndex)
                if !exactHit && node.childCount > 0 && !subtreeSuppressed {
                    prefixHit = true
                    bestPrefixIsUser = false
                    bestPrefixNodeIndex = Int32(exactNodeIndex)
                    bestPrefixSuffixLen = 0
                }
            }
        }

        if !exactHit, let userLexicon {
            let slice = Array(lowerScalars[bufferOffset...])
            let match = userLexicon.matchScalars(slice)
            if match.isExact {
                exactHit = true
                bestMatchIsUser = true
                bestMatchNodeIndex = Int32(match.nodeIndex)
                bestMatchSuffixLen = Int32(match.suffixLength)
            } else if !prefixHit && match.isPrefix {
                prefixHit = true
                bestPrefixIsUser = true
                bestPrefixNodeIndex = Int32(match.nodeIndex)
                bestPrefixSuffixLen = Int32(match.suffixLength)
            }
        }

        if exactHit {
            bestPrefixIsUser = bestMatchIsUser
            bestPrefixNodeIndex = bestMatchNodeIndex
            bestPrefixSuffixLen = bestMatchSuffixLen
            bestComposedPrefixMatch = nil
            cachedBestPrefixMatch = nil
            _bestDistance = 0.0
            _bestPrefixDistance = 0.0
            _exactDistance = 0.0
            _isExactMatch = true
            _isCloseMatch = true
            _isExactPrefixMatch = true
            _isClosePrefixMatch = true
        } else if prefixHit {
            _bestPrefixDistance = 0.0
            _isExactPrefixMatch = true
            _isClosePrefixMatch = true
        }
    }

    private func updateDPStepOne(
        lexicon: CompiledLexicon,
        state: LexiconDPState,
        isUserLexicon: Bool,
        lowerVal: UInt32,
        distRowIdx: Int,
        curGen: UInt32
    ) {
        guard !lexicon.nodes.isEmpty else { return }
        let hasSuppressed = !isUserLexicon && !suppressedBaseWords.isEmpty
        let quota = config.quota
        let epsilon = config.epsilon
        let fallbackSub = config.distanceCosts.substitution
        let lutRowBase = distRowIdx >= 0 ? distRowIdx * DistanceLUT.size : -1
        let maxDepthLimit = 4 + config.maxDepth
        let bTablePtr = UnsafePointer(boundTablePtr)
        let bTableCap = boundTableCapacity

        var visited = 0
        var outBestDist = _bestDistance
        var outBestNode = bestMatchNodeIndex
        var outBestSuffix = bestMatchSuffixLen
        var outBestIsUser = bestMatchIsUser
        var outBestPrefixDist = _bestPrefixDistance
        var outBestPrefixNode = bestPrefixNodeIndex
        var outBestPrefixSuffix = bestPrefixSuffixLen
        var outBestPrefixIsUser = bestPrefixIsUser
        var outExactDist = _exactDistance
        var outMatchUpdated = false

        let nodesPtr = lexicon.nodesPtr
        let suffixPtr = lexicon.suffixPtr
        let lutPtr = UnsafePointer(distanceLUT.tablePtr)
        let statePtr = state.nodeStatePtr
        let sStatePtr = state.suffixStatePtr

        statePtr[0] = DPNodeState(row0: 0.0, row1: 1.0, genStamp: curGen, validGen: curGen)

        let root = nodesPtr[0]
        var d1Cursor = Int(root.childOrSuffixStart)
        let d1End = d1Cursor + Int(root.childOrSuffixCount)

        while d1Cursor < d1End {
            let d1Idx = d1Cursor
            d1Cursor &+= 1
            let n1 = nodesPtr[d1Idx]
            let mwl1 = Int(n1.maxWordLength)
            let eff1 = mwl1 > 1 ? mwl1 : 1
            let bound1 = eff1 < bTableCap ? bTablePtr[eff1] : max(epsilon, min(quota * Double(eff1), 3.0))
            visited &+= 1

            let cCur1: Double
            if n1.scalar == lowerVal {
                cCur1 = 0.0
            } else {
                let lutCol = n1.lutCol
                let sub = (lutRowBase >= 0 && lutCol < 255) ? lutPtr[lutRowBase &+ Int(lutCol)] : fallbackSub
                cCur1 = sub < 2.0 ? sub : 2.0
            }

            let valid1 = cCur1 < bound1
            let flags1 = n1.flags
            var nodeSuppressed1 = false
            if (flags1 & 1) != 0 {
                if hasSuppressed && isBaseWordSuppressed(nodeIndex: d1Idx, suffixLength: 0) {
                    nodeSuppressed1 = true
                } else {
                    if cCur1 < bound1 && cCur1 < outBestDist {
                        outBestDist = cCur1
                        outBestIsUser = isUserLexicon
                        outBestNode = Int32(d1Idx)
                        outBestSuffix = 0
                        outMatchUpdated = true
                    }
                    if cCur1 < epsilon && cCur1 < outExactDist {
                        outExactDist = cCur1
                    }
                }
            }

            let isSuppressedSubtree1 = hasSuppressed && suppressedSubtreeNodes.contains(d1Idx)
            let isSuppressedLeaf1 = (nodeSuppressed1 && (flags1 & 2) == 0 && n1.childOrSuffixCount == 0) || isSuppressedSubtree1
            let effectiveValid1 = valid1 && !isSuppressedLeaf1
            let canExpand1 = !isSuppressedSubtree1 && (1.0 < bound1 || (cCur1 + 1.0) < bound1)
            let isSuppressedSuffix1 = isSuppressedSubtree1 || ((flags1 & 2) != 0 && hasSuppressed && (effectiveValid1 || canExpand1) && isBaseWordSuppressed(nodeIndex: d1Idx, suffixLength: Int(n1.childOrSuffixCount)))

            if effectiveValid1 && !isSuppressedSuffix1 && cCur1 < outBestPrefixDist {
                outBestPrefixDist = cCur1
                outBestPrefixIsUser = isUserLexicon
                outBestPrefixNode = Int32(d1Idx)
                outBestPrefixSuffix = 0
                outMatchUpdated = true
            }

            if !effectiveValid1 {
                continue
            }

            if (flags1 & 2) != 0 {
                if canExpand1 && !isSuppressedSuffix1 {
                    let sStart = Int(n1.childOrSuffixStart)
                    let sCount = Int(n1.childOrSuffixCount)
                    var prevCellPrev = 1.0
                    var prevCellCur = cCur1
                    var j = 0
                    while j < sCount {
                        let sIdx = sStart &+ j
                        if prevCellCur >= bound1 && prevCellPrev >= bound1 {
                            break
                        }
                        let sDepth = 2 &+ j
                        if sDepth > maxDepthLimit {
                            break
                        }
                        let sCur: Double
                        if sDepth <= 4 {
                            let sScalar = suffixPtr[sIdx]
                            if sScalar == lowerVal {
                                sCur = prevCellPrev
                            } else {
                                let sub: Double
                                if lutRowBase >= 0 {
                                    if sScalar < 128 {
                                        sub = lutPtr[lutRowBase &+ Int(sScalar)]
                                    } else if sScalar >= 0x0E00 && sScalar < 0x0E7F {
                                        sub = lutPtr[lutRowBase &+ 128 &+ Int(sScalar &- 0x0E00)]
                                    } else {
                                        sub = fallbackSub
                                    }
                                } else {
                                    sub = fallbackSub
                                }
                                let addCost = prevCellCur + 1.0
                                let subCost = prevCellPrev + sub
                                let delCost = Double(sDepth &+ 1)
                                let m1 = addCost < subCost ? addCost : subCost
                                sCur = m1 < delCost ? m1 : delCost
                            }
                        } else {
                            sCur = prevCellCur + 1.0
                        }
                        sStatePtr[sIdx] = DPSuffixState(row0: 0.0, row1: sCur, genStamp: curGen)
                        if sCur < bound1 && sCur < outBestPrefixDist {
                            outBestPrefixDist = sCur
                            outBestPrefixIsUser = isUserLexicon
                            outBestPrefixNode = Int32(d1Idx)
                            outBestPrefixSuffix = Int32(j &+ 1)
                            outMatchUpdated = true
                        }
                        if j == sCount &- 1 {
                            if !hasSuppressed || !isBaseWordSuppressed(nodeIndex: d1Idx, suffixLength: sCount) {
                                if sCur < bound1 && sCur < outBestDist {
                                    outBestDist = sCur
                                    outBestIsUser = isUserLexicon
                                    outBestNode = Int32(d1Idx)
                                    outBestSuffix = Int32(sCount)
                                    outMatchUpdated = true
                                }
                                if sCur < epsilon && sCur < outExactDist {
                                    outExactDist = sCur
                                }
                            }
                        }
                        prevCellPrev = Double(sDepth)
                        prevCellCur = sCur
                        j &+= 1
                    }
                }
            } else if n1.childOrSuffixCount > 0 && 1 < maxDepthLimit && (1.0 < bound1 || (cCur1 + 1.0) < bound1) {
                let pCurPlusAdd2 = cCur1 + 1.0
                var d2Cursor = Int(n1.childOrSuffixStart)
                let d2End = d2Cursor &+ Int(n1.childOrSuffixCount)

                while d2Cursor < d2End {
                    let d2Idx = d2Cursor
                    d2Cursor &+= 1
                    let n2 = nodesPtr[d2Idx]
                    let mwl2 = Int(n2.maxWordLength)
                    if quota <= 0.12 && mwl2 <= 8 {
                        continue
                    }
                    let eff2 = mwl2 > 1 ? mwl2 : 1
                    let bound2 = eff2 < bTableCap ? bTablePtr[eff2] : max(epsilon, min(quota * Double(eff2), 3.0))
                    if 1.0 >= bound2 && pCurPlusAdd2 >= bound2 {
                        continue
                    }
                    visited &+= 1

                    let cCur2: Double
                    if n2.scalar == lowerVal {
                        cCur2 = 1.0
                    } else {
                        let lutCol = n2.lutCol
                        let sub = (lutRowBase >= 0 && lutCol < 255) ? lutPtr[lutRowBase &+ Int(lutCol)] : fallbackSub
                        let subCost = 1.0 + sub
                        cCur2 = pCurPlusAdd2 < subCost ? pCurPlusAdd2 : subCost
                    }

                    let valid2 = cCur2 < bound2
                    let flags2 = n2.flags
                    var nodeSuppressed2 = false
                    if (flags2 & 1) != 0 {
                        if hasSuppressed && isBaseWordSuppressed(nodeIndex: d2Idx, suffixLength: 0) {
                            nodeSuppressed2 = true
                        } else {
                            if cCur2 < bound2 && cCur2 < outBestDist {
                                outBestDist = cCur2
                                outBestIsUser = isUserLexicon
                                outBestNode = Int32(d2Idx)
                                outBestSuffix = 0
                                outMatchUpdated = true
                            }
                            if cCur2 < epsilon && cCur2 < outExactDist {
                                outExactDist = cCur2
                            }
                        }
                    }

                    let isSuppressedSubtree2 = hasSuppressed && suppressedSubtreeNodes.contains(d2Idx)
                    let isSuppressedLeaf2 = (nodeSuppressed2 && (flags2 & 2) == 0 && n2.childOrSuffixCount == 0) || isSuppressedSubtree2
                    let effectiveValid2 = valid2 && !isSuppressedLeaf2
                    let canExpand2 = !isSuppressedSubtree2 && (2.0 < bound2 || (cCur2 + 1.0) < bound2)
                    let isSuppressedSuffix2 = isSuppressedSubtree2 || ((flags2 & 2) != 0 && hasSuppressed && (effectiveValid2 || canExpand2) && isBaseWordSuppressed(nodeIndex: d2Idx, suffixLength: Int(n2.childOrSuffixCount)))

                    if effectiveValid2 && !isSuppressedSuffix2 && cCur2 < outBestPrefixDist {
                        outBestPrefixDist = cCur2
                        outBestPrefixIsUser = isUserLexicon
                        outBestPrefixNode = Int32(d2Idx)
                        outBestPrefixSuffix = 0
                        outMatchUpdated = true
                    }

                    if !effectiveValid2 {
                        continue
                    }

                    if (flags2 & 2) != 0 {
                        if canExpand2 && !isSuppressedSuffix2 {
                            let sStart = Int(n2.childOrSuffixStart)
                            let sCount = Int(n2.childOrSuffixCount)
                            var prevCellPrev = 2.0
                            var prevCellCur = cCur2
                            var j = 0
                            while j < sCount {
                                let sIdx = sStart &+ j
                                if prevCellCur >= bound2 && prevCellPrev >= bound2 {
                                    break
                                }
                                let sDepth = 3 &+ j
                                if sDepth > maxDepthLimit {
                                    break
                                }
                                let sCur: Double
                                if sDepth <= 4 {
                                    let sScalar = suffixPtr[sIdx]
                                    if sScalar == lowerVal {
                                        sCur = prevCellPrev
                                    } else {
                                        let sub: Double
                                        if lutRowBase >= 0 {
                                            if sScalar < 128 {
                                                sub = lutPtr[lutRowBase &+ Int(sScalar)]
                                            } else if sScalar >= 0x0E00 && sScalar < 0x0E7F {
                                                sub = lutPtr[lutRowBase &+ 128 &+ Int(sScalar &- 0x0E00)]
                                            } else {
                                                sub = fallbackSub
                                            }
                                        } else {
                                            sub = fallbackSub
                                        }
                                        let addCost = prevCellCur + 1.0
                                        let subCost = prevCellPrev + sub
                                        let delCost = Double(sDepth &+ 1)
                                        let m1 = addCost < subCost ? addCost : subCost
                                        sCur = m1 < delCost ? m1 : delCost
                                    }
                                } else {
                                    sCur = prevCellCur + 1.0
                                }
                                sStatePtr[sIdx] = DPSuffixState(row0: 0.0, row1: sCur, genStamp: curGen)
                                if sCur < bound2 && sCur < outBestPrefixDist {
                                    outBestPrefixDist = sCur
                                    outBestPrefixIsUser = isUserLexicon
                                    outBestPrefixNode = Int32(d2Idx)
                                    outBestPrefixSuffix = Int32(j &+ 1)
                                    outMatchUpdated = true
                                }
                                if j == sCount &- 1 {
                                    if !hasSuppressed || !isBaseWordSuppressed(nodeIndex: d2Idx, suffixLength: sCount) {
                                        if sCur < bound2 && sCur < outBestDist {
                                            outBestDist = sCur
                                            outBestIsUser = isUserLexicon
                                            outBestNode = Int32(d2Idx)
                                            outBestSuffix = Int32(sCount)
                                            outMatchUpdated = true
                                        }
                                        if sCur < epsilon && sCur < outExactDist {
                                            outExactDist = sCur
                                        }
                                    }
                                }
                                prevCellPrev = Double(sDepth)
                                prevCellCur = sCur
                                j &+= 1
                            }
                        }
                    } else if n2.childOrSuffixCount > 0 && 2 < maxDepthLimit && (2.0 < bound2 || (cCur2 + 1.0) < bound2) {
                        let pCurPlusAdd3 = cCur2 + 1.0
                        var d3Cursor = Int(n2.childOrSuffixStart)
                        let d3End = d3Cursor &+ Int(n2.childOrSuffixCount)

                        while d3Cursor < d3End {
                            let d3Idx = d3Cursor
                            d3Cursor &+= 1
                            let n3 = nodesPtr[d3Idx]
                            let mwl3 = Int(n3.maxWordLength)
                            if quota <= 0.12 && mwl3 <= 16 {
                                continue
                            }
                            let bound3 = mwl3 < bTableCap ? bTablePtr[mwl3] : max(epsilon, min(quota * Double(mwl3), 3.0))
                            if 2.0 >= bound3 && pCurPlusAdd3 >= bound3 {
                                continue
                            }
                            visited &+= 1

                            let cCur3: Double
                            if n3.scalar == lowerVal {
                                cCur3 = 2.0
                            } else {
                                let lutCol = n3.lutCol
                                let sub = (lutRowBase >= 0 && lutCol < 255) ? lutPtr[lutRowBase &+ Int(lutCol)] : fallbackSub
                                let subCost = 2.0 + sub
                                cCur3 = pCurPlusAdd3 < subCost ? pCurPlusAdd3 : subCost
                            }

                            let valid3 = cCur3 < bound3
                            let flags3 = n3.flags
                            var nodeSuppressed3 = false
                            if (flags3 & 1) != 0 {
                                if hasSuppressed && isBaseWordSuppressed(nodeIndex: d3Idx, suffixLength: 0) {
                                    nodeSuppressed3 = true
                                } else {
                                    if cCur3 < bound3 && cCur3 < outBestDist {
                                        outBestDist = cCur3
                                        outBestIsUser = isUserLexicon
                                        outBestNode = Int32(d3Idx)
                                        outBestSuffix = 0
                                        outMatchUpdated = true
                                    }
                                    if cCur3 < epsilon && cCur3 < outExactDist {
                                        outExactDist = cCur3
                                    }
                                }
                            }

                            let isSuppressedSubtree3 = hasSuppressed && suppressedSubtreeNodes.contains(d3Idx)
                            let isSuppressedLeaf3 = (nodeSuppressed3 && (flags3 & 2) == 0 && n3.childOrSuffixCount == 0) || isSuppressedSubtree3
                            let effectiveValid3 = valid3 && !isSuppressedLeaf3
                            let isSuppressedSuffix3 = isSuppressedSubtree3 || ((flags3 & 2) != 0 && hasSuppressed && effectiveValid3 && isBaseWordSuppressed(nodeIndex: d3Idx, suffixLength: Int(n3.childOrSuffixCount)))

                            if effectiveValid3 && !isSuppressedSuffix3 && cCur3 < outBestPrefixDist {
                                outBestPrefixDist = cCur3
                                outBestPrefixIsUser = isUserLexicon
                                outBestPrefixNode = Int32(d3Idx)
                                outBestPrefixSuffix = 0
                                outMatchUpdated = true
                            }

                            if effectiveValid3 && !isSuppressedSuffix3 {
                                statePtr[d3Idx] = DPNodeState(row0: 0.0, row1: cCur3, genStamp: curGen, validGen: curGen)
                            }
                        }
                    }

                    statePtr[d2Idx] = DPNodeState(row0: 0.0, row1: cCur2, genStamp: curGen, validGen: curGen)
                }
            }

            statePtr[d1Idx] = DPNodeState(row0: 0.0, row1: cCur1, genStamp: curGen, validGen: curGen)
        }

        _visitedNodesInStep &+= visited
        _bestDistance = outBestDist
        bestMatchNodeIndex = outBestNode
        bestMatchSuffixLen = outBestSuffix
        bestMatchIsUser = outBestIsUser
        _bestPrefixDistance = outBestPrefixDist
        bestPrefixNodeIndex = outBestPrefixNode
        bestPrefixSuffixLen = outBestPrefixSuffix
        bestPrefixIsUser = outBestPrefixIsUser
        _exactDistance = outExactDist
        if outMatchUpdated {
            bestComposedMatch = nil
            cachedBestMatch = nil
            cachedBestPrefixMatch = nil
        }
    }

    private func updateDPStepTwo(
        lexicon: CompiledLexicon,
        state: LexiconDPState,
        isUserLexicon: Bool,
        lowerVal: UInt32,
        distRowIdx: Int,
        prevGen: UInt32,
        curGen: UInt32
    ) {
        guard !lexicon.nodes.isEmpty else { return }
        let hasSuppressed = !isUserLexicon && !suppressedBaseWords.isEmpty
        let quota = config.quota
        let epsilon = config.epsilon
        let fallbackSub = config.distanceCosts.substitution
        let lutRowBase = distRowIdx >= 0 ? distRowIdx * DistanceLUT.size : -1
        let maxDepthLimit = 5 + config.maxDepth
        let bTablePtr = UnsafePointer(boundTablePtr)
        let bTableCap = boundTableCapacity
        let inf = Double.infinity

        var visited = 0
        var outBestDist = _bestDistance
        var outBestNode = bestMatchNodeIndex
        var outBestSuffix = bestMatchSuffixLen
        var outBestIsUser = bestMatchIsUser
        var outBestPrefixDist = _bestPrefixDistance
        var outBestPrefixNode = bestPrefixNodeIndex
        var outBestPrefixSuffix = bestPrefixSuffixLen
        var outBestPrefixIsUser = bestPrefixIsUser
        var outExactDist = _exactDistance
        var outMatchUpdated = false

        let nodesPtr = lexicon.nodesPtr
        let suffixPtr = lexicon.suffixPtr
        let lutPtr = UnsafePointer(distanceLUT.tablePtr)
        let statePtr = state.nodeStatePtr
        let sStatePtr = state.suffixStatePtr

        var rootSt = statePtr[0]
        let rootWasValid = (rootSt.validGen == prevGen)
        rootSt.row0 = 2.0
        rootSt.genStamp = curGen

        var anyRootChildValid = false
        if rootWasValid || 2.0 < 3.0 + epsilon {
            let root = nodesPtr[0]
            var d1Cursor = Int(root.childOrSuffixStart)
            let d1End = d1Cursor &+ Int(root.childOrSuffixCount)

            while d1Cursor < d1End {
                let d1Idx = d1Cursor
                d1Cursor &+= 1
                let n1 = nodesPtr[d1Idx]
                let mwl1 = Int(n1.maxWordLength)
                let eff1 = mwl1 > 2 ? mwl1 : 2
                let bound1 = eff1 < bTableCap ? bTablePtr[eff1] : max(epsilon, min(quota * Double(eff1), 3.0))

                var st1 = statePtr[d1Idx]
                let wasValid1 = (st1.validGen == prevGen)
                if !wasValid1 && 1.0 >= bound1 && 3.0 >= bound1 {
                    if st1.genStamp != prevGen || st1.row1 + 1.0 >= bound1 {
                        continue
                    }
                }
                visited &+= 1
                let cPrev1 = (st1.genStamp == prevGen) ? st1.row1 : inf

                let cCur1: Double
                if n1.scalar == lowerVal {
                    cCur1 = 1.0
                } else {
                    let lutCol = n1.lutCol
                    let sub = (lutRowBase >= 0 && lutCol < 255) ? lutPtr[lutRowBase &+ Int(lutCol)] : fallbackSub
                    let subCost = 1.0 + sub
                    let delCost = cPrev1 + 1.0
                    let m1 = 3.0 < subCost ? 3.0 : subCost
                    cCur1 = m1 < delCost ? m1 : delCost
                }

                let selfValid1 = cCur1 < bound1
                let flags1 = n1.flags
                var nodeSuppressed1 = false
                if (flags1 & 1) != 0 {
                    if hasSuppressed && isBaseWordSuppressed(nodeIndex: d1Idx, suffixLength: 0) {
                        nodeSuppressed1 = true
                    } else {
                        if cCur1 < bound1 && cCur1 < outBestDist {
                            outBestDist = cCur1
                            outBestIsUser = isUserLexicon
                            outBestNode = Int32(d1Idx)
                            outBestSuffix = 0
                            outMatchUpdated = true
                        }
                        if cCur1 < epsilon && cCur1 < outExactDist {
                            outExactDist = cCur1
                        }
                    }
                }

                let isSuppressedSubtree1 = hasSuppressed && suppressedSubtreeNodes.contains(d1Idx)
                let isSuppressedLeaf1 = (nodeSuppressed1 && (flags1 & 2) == 0 && n1.childOrSuffixCount == 0) || isSuppressedSubtree1
                let effectiveSelfValid1 = selfValid1 && !isSuppressedLeaf1
                let canExpand1 = !isSuppressedSubtree1 && (wasValid1 || cPrev1 < bound1 || (cCur1 + 1.0) < bound1)
                let isSuppressedSuffix1 = isSuppressedSubtree1 || ((flags1 & 2) != 0 && hasSuppressed && (effectiveSelfValid1 || canExpand1) && isBaseWordSuppressed(nodeIndex: d1Idx, suffixLength: Int(n1.childOrSuffixCount)))

                if effectiveSelfValid1 && !isSuppressedSuffix1 && cCur1 < outBestPrefixDist {
                    outBestPrefixDist = cCur1
                    outBestPrefixIsUser = isUserLexicon
                    outBestPrefixNode = Int32(d1Idx)
                    outBestPrefixSuffix = 0
                    outMatchUpdated = true
                }

                if !effectiveSelfValid1 && !wasValid1 {
                    continue
                }

                st1.row0 = cCur1
                st1.genStamp = curGen
                var nodeValid1 = effectiveSelfValid1 && !isSuppressedSuffix1

                if (flags1 & 2) != 0 {
                    if canExpand1 && !isSuppressedSuffix1 {
                        nodeValid1 = runStepTwoSuffix(
                            nodeIdx: d1Idx,
                            start: Int(n1.childOrSuffixStart),
                            count: Int(n1.childOrSuffixCount),
                            depth: 1,
                            maxDepthLimit: maxDepthLimit,
                            bound: bound1,
                            cPrev: cPrev1,
                            cCur: cCur1,
                            lowerVal: lowerVal,
                            lutRowBase: lutRowBase,
                            fallbackSub: fallbackSub,
                            hasSuppressed: hasSuppressed,
                            isUserLexicon: isUserLexicon,
                            prevGen: prevGen,
                            curGen: curGen,
                            epsilon: epsilon,
                            suffixPtr: suffixPtr,
                            lutPtr: lutPtr,
                            sStatePtr: sStatePtr,
                            nodeValid: nodeValid1,
                            outBestDist: &outBestDist,
                            outBestNode: &outBestNode,
                            outBestSuffix: &outBestSuffix,
                            outBestIsUser: &outBestIsUser,
                            outBestPrefixDist: &outBestPrefixDist,
                            outBestPrefixNode: &outBestPrefixNode,
                            outBestPrefixSuffix: &outBestPrefixSuffix,
                            outBestPrefixIsUser: &outBestPrefixIsUser,
                            outExactDist: &outExactDist,
                            outMatchUpdated: &outMatchUpdated
                        )
                    }
                } else if canExpand1 && n1.childOrSuffixCount > 0 && 1 < maxDepthLimit {
                    let pCurPlusAdd2 = cCur1 + 1.0
                    var d2Cursor = Int(n1.childOrSuffixStart)
                    let d2End = d2Cursor &+ Int(n1.childOrSuffixCount)

                    while d2Cursor < d2End {
                        let d2Idx = d2Cursor
                        d2Cursor &+= 1
                        let n2 = nodesPtr[d2Idx]
                        let mwl2 = Int(n2.maxWordLength)
                        let eff2 = mwl2 > 2 ? mwl2 : 2
                        let bound2 = eff2 < bTableCap ? bTablePtr[eff2] : max(epsilon, min(quota * Double(eff2), 3.0))

                        var st2 = statePtr[d2Idx]
                        let wasValid2 = (st2.validGen == prevGen)
                        if !wasValid2 && cPrev1 >= bound2 && pCurPlusAdd2 >= bound2 {
                            if st2.genStamp != prevGen || st2.row1 + 1.0 >= bound2 {
                                continue
                            }
                        }
                        visited &+= 1
                        let cPrev2 = (st2.genStamp == prevGen) ? st2.row1 : inf

                        let cCur2: Double
                        if n2.scalar == lowerVal {
                            cCur2 = cPrev1
                        } else {
                            let lutCol = n2.lutCol
                            let sub = (lutRowBase >= 0 && lutCol < 255) ? lutPtr[lutRowBase &+ Int(lutCol)] : fallbackSub
                            let subCost = cPrev1 + sub
                            let delCost = cPrev2 + 1.0
                            let m1 = pCurPlusAdd2 < subCost ? pCurPlusAdd2 : subCost
                            cCur2 = m1 < delCost ? m1 : delCost
                        }

                        let selfValid2 = cCur2 < bound2
                        let flags2 = n2.flags
                        var nodeSuppressed2 = false
                        if (flags2 & 1) != 0 {
                            if hasSuppressed && isBaseWordSuppressed(nodeIndex: d2Idx, suffixLength: 0) {
                                nodeSuppressed2 = true
                            } else {
                                if cCur2 < bound2 && cCur2 < outBestDist {
                                    outBestDist = cCur2
                                    outBestIsUser = isUserLexicon
                                    outBestNode = Int32(d2Idx)
                                    outBestSuffix = 0
                                    outMatchUpdated = true
                                }
                                if cCur2 < epsilon && cCur2 < outExactDist {
                                    outExactDist = cCur2
                                }
                            }
                        }

                        let isSuppressedSubtree2 = hasSuppressed && suppressedSubtreeNodes.contains(d2Idx)
                        let isSuppressedLeaf2 = (nodeSuppressed2 && (flags2 & 2) == 0 && n2.childOrSuffixCount == 0) || isSuppressedSubtree2
                        let effectiveSelfValid2 = selfValid2 && !isSuppressedLeaf2
                        let canExpand2 = !isSuppressedSubtree2 && (wasValid2 || cPrev2 < bound2 || (cCur2 + 1.0) < bound2)
                        let isSuppressedSuffix2 = isSuppressedSubtree2 || ((flags2 & 2) != 0 && hasSuppressed && (effectiveSelfValid2 || canExpand2) && isBaseWordSuppressed(nodeIndex: d2Idx, suffixLength: Int(n2.childOrSuffixCount)))

                        if effectiveSelfValid2 && !isSuppressedSuffix2 && cCur2 < outBestPrefixDist {
                            outBestPrefixDist = cCur2
                            outBestPrefixIsUser = isUserLexicon
                            outBestPrefixNode = Int32(d2Idx)
                            outBestPrefixSuffix = 0
                            outMatchUpdated = true
                        }

                        if !effectiveSelfValid2 && !wasValid2 {
                            continue
                        }

                        st2.row0 = cCur2
                        st2.genStamp = curGen
                        var nodeValid2 = effectiveSelfValid2 && !isSuppressedSuffix2

                        if (flags2 & 2) != 0 {
                            if canExpand2 && !isSuppressedSuffix2 {
                                nodeValid2 = runStepTwoSuffix(
                                    nodeIdx: d2Idx,
                                    start: Int(n2.childOrSuffixStart),
                                    count: Int(n2.childOrSuffixCount),
                                    depth: 2,
                                    maxDepthLimit: maxDepthLimit,
                                    bound: bound2,
                                    cPrev: cPrev2,
                                    cCur: cCur2,
                                    lowerVal: lowerVal,
                                    lutRowBase: lutRowBase,
                                    fallbackSub: fallbackSub,
                                    hasSuppressed: hasSuppressed,
                                    isUserLexicon: isUserLexicon,
                                    prevGen: prevGen,
                                    curGen: curGen,
                                    epsilon: epsilon,
                                    suffixPtr: suffixPtr,
                                    lutPtr: lutPtr,
                                    sStatePtr: sStatePtr,
                                    nodeValid: nodeValid2,
                                    outBestDist: &outBestDist,
                                    outBestNode: &outBestNode,
                                    outBestSuffix: &outBestSuffix,
                                    outBestIsUser: &outBestIsUser,
                                    outBestPrefixDist: &outBestPrefixDist,
                                    outBestPrefixNode: &outBestPrefixNode,
                                    outBestPrefixSuffix: &outBestPrefixSuffix,
                                    outBestPrefixIsUser: &outBestPrefixIsUser,
                                    outExactDist: &outExactDist,
                                    outMatchUpdated: &outMatchUpdated
                                )
                            }
                        } else if canExpand2 && n2.childOrSuffixCount > 0 && 2 < maxDepthLimit {
                            let pCurPlusAdd3 = cCur2 + 1.0
                            var d3Cursor = Int(n2.childOrSuffixStart)
                            let d3End = d3Cursor &+ Int(n2.childOrSuffixCount)

                            while d3Cursor < d3End {
                                let d3Idx = d3Cursor
                                d3Cursor &+= 1
                                let n3 = nodesPtr[d3Idx]
                                let mwl3 = Int(n3.maxWordLength)
                                let bound3 = mwl3 < bTableCap ? bTablePtr[mwl3] : max(epsilon, min(quota * Double(mwl3), 3.0))

                                var st3 = statePtr[d3Idx]
                                let wasValid3 = (st3.validGen == prevGen)
                                if !wasValid3 && cPrev2 >= bound3 && pCurPlusAdd3 >= bound3 {
                                    if st3.genStamp != prevGen || st3.row1 + 1.0 >= bound3 {
                                        continue
                                    }
                                }
                                visited &+= 1
                                let cPrev3 = (st3.genStamp == prevGen) ? st3.row1 : inf

                                let cCur3: Double
                                if n3.scalar == lowerVal {
                                    cCur3 = cPrev2
                                } else {
                                    let lutCol = n3.lutCol
                                    let sub = (lutRowBase >= 0 && lutCol < 255) ? lutPtr[lutRowBase &+ Int(lutCol)] : fallbackSub
                                    let subCost = cPrev2 + sub
                                    let delCost = cPrev3 + 1.0
                                    let m1 = pCurPlusAdd3 < subCost ? pCurPlusAdd3 : subCost
                                    cCur3 = m1 < delCost ? m1 : delCost
                                }

                                let selfValid3 = cCur3 < bound3
                                let flags3 = n3.flags
                                var nodeSuppressed3 = false
                                if (flags3 & 1) != 0 {
                                    if hasSuppressed && isBaseWordSuppressed(nodeIndex: d3Idx, suffixLength: 0) {
                                        nodeSuppressed3 = true
                                    } else {
                                        if cCur3 < bound3 && cCur3 < outBestDist {
                                            outBestDist = cCur3
                                            outBestIsUser = isUserLexicon
                                            outBestNode = Int32(d3Idx)
                                            outBestSuffix = 0
                                            outMatchUpdated = true
                                        }
                                        if cCur3 < epsilon && cCur3 < outExactDist {
                                            outExactDist = cCur3
                                        }
                                    }
                                }

                                let isSuppressedSubtree3 = hasSuppressed && suppressedSubtreeNodes.contains(d3Idx)
                                let isSuppressedLeaf3 = (nodeSuppressed3 && (flags3 & 2) == 0 && n3.childOrSuffixCount == 0) || isSuppressedSubtree3
                                let effectiveSelfValid3 = selfValid3 && !isSuppressedLeaf3
                                let canExpand3 = !isSuppressedSubtree3 && (wasValid3 || cPrev3 < bound3 || (cCur3 + 1.0) < bound3)
                                let isSuppressedSuffix3 = isSuppressedSubtree3 || ((flags3 & 2) != 0 && hasSuppressed && (effectiveSelfValid3 || canExpand3) && isBaseWordSuppressed(nodeIndex: d3Idx, suffixLength: Int(n3.childOrSuffixCount)))

                                if effectiveSelfValid3 && !isSuppressedSuffix3 && cCur3 < outBestPrefixDist {
                                    outBestPrefixDist = cCur3
                                    outBestPrefixIsUser = isUserLexicon
                                    outBestPrefixNode = Int32(d3Idx)
                                    outBestPrefixSuffix = 0
                                    outMatchUpdated = true
                                }

                                if !effectiveSelfValid3 && !wasValid3 {
                                    continue
                                }

                                st3.row0 = cCur3
                                st3.genStamp = curGen
                                var nodeValid3 = effectiveSelfValid3 && !isSuppressedSuffix3

                                if (flags3 & 2) != 0 {
                                    if canExpand3 && !isSuppressedSuffix3 {
                                        nodeValid3 = runStepTwoSuffix(
                                            nodeIdx: d3Idx,
                                            start: Int(n3.childOrSuffixStart),
                                            count: Int(n3.childOrSuffixCount),
                                            depth: 3,
                                            maxDepthLimit: maxDepthLimit,
                                            bound: bound3,
                                            cPrev: cPrev3,
                                            cCur: cCur3,
                                            lowerVal: lowerVal,
                                            lutRowBase: lutRowBase,
                                            fallbackSub: fallbackSub,
                                            hasSuppressed: hasSuppressed,
                                            isUserLexicon: isUserLexicon,
                                            prevGen: prevGen,
                                            curGen: curGen,
                                            epsilon: epsilon,
                                            suffixPtr: suffixPtr,
                                            lutPtr: lutPtr,
                                            sStatePtr: sStatePtr,
                                            nodeValid: nodeValid3,
                                            outBestDist: &outBestDist,
                                            outBestNode: &outBestNode,
                                            outBestSuffix: &outBestSuffix,
                                            outBestIsUser: &outBestIsUser,
                                            outBestPrefixDist: &outBestPrefixDist,
                                            outBestPrefixNode: &outBestPrefixNode,
                                            outBestPrefixSuffix: &outBestPrefixSuffix,
                                            outBestPrefixIsUser: &outBestPrefixIsUser,
                                            outExactDist: &outExactDist,
                                            outMatchUpdated: &outMatchUpdated
                                        )
                                    }
                                } else if canExpand3 && n3.childOrSuffixCount > 0 && 3 < maxDepthLimit {
                                    let pCurPlusAdd4 = cCur3 + 1.0
                                    var d4Cursor = Int(n3.childOrSuffixStart)
                                    let d4End = d4Cursor &+ Int(n3.childOrSuffixCount)

                                    while d4Cursor < d4End {
                                        let d4Idx = d4Cursor
                                        d4Cursor &+= 1
                                        let n4 = nodesPtr[d4Idx]
                                        let mwl4 = Int(n4.maxWordLength)
                                        if quota <= 0.12 && mwl4 <= 16 {
                                            continue
                                        }
                                        let bound4 = mwl4 < bTableCap ? bTablePtr[mwl4] : max(epsilon, min(quota * Double(mwl4), 3.0))
                                        if cPrev3 >= bound4 && pCurPlusAdd4 >= bound4 {
                                            continue
                                        }
                                        visited &+= 1

                                        let cCur4: Double
                                        if n4.scalar == lowerVal {
                                            cCur4 = cPrev3
                                        } else {
                                            let lutCol = n4.lutCol
                                            let sub = (lutRowBase >= 0 && lutCol < 255) ? lutPtr[lutRowBase &+ Int(lutCol)] : fallbackSub
                                            let subCost = cPrev3 + sub
                                            cCur4 = pCurPlusAdd4 < subCost ? pCurPlusAdd4 : subCost
                                        }

                                        let selfValid4 = cCur4 < bound4
                                        let flags4 = n4.flags
                                        var nodeSuppressed4 = false
                                        if (flags4 & 1) != 0 {
                                            if hasSuppressed && isBaseWordSuppressed(nodeIndex: d4Idx, suffixLength: 0) {
                                                nodeSuppressed4 = true
                                            } else {
                                                if cCur4 < bound4 && cCur4 < outBestDist {
                                                    outBestDist = cCur4
                                                    outBestIsUser = isUserLexicon
                                                    outBestNode = Int32(d4Idx)
                                                    outBestSuffix = 0
                                                    outMatchUpdated = true
                                                }
                                                if cCur4 < epsilon && cCur4 < outExactDist {
                                                    outExactDist = cCur4
                                                }
                                            }
                                        }

                                        let isSuppressedSubtree4 = hasSuppressed && suppressedSubtreeNodes.contains(d4Idx)
                                        let isSuppressedLeaf4 = (nodeSuppressed4 && (flags4 & 2) == 0 && n4.childOrSuffixCount == 0) || isSuppressedSubtree4
                                        let effectiveSelfValid4 = selfValid4 && !isSuppressedLeaf4
                                        let isSuppressedSuffix4 = isSuppressedSubtree4 || ((flags4 & 2) != 0 && hasSuppressed && effectiveSelfValid4 && isBaseWordSuppressed(nodeIndex: d4Idx, suffixLength: Int(n4.childOrSuffixCount)))

                                        if effectiveSelfValid4 && !isSuppressedSuffix4 && cCur4 < outBestPrefixDist {
                                            outBestPrefixDist = cCur4
                                            outBestPrefixIsUser = isUserLexicon
                                            outBestPrefixNode = Int32(d4Idx)
                                            outBestPrefixSuffix = 0
                                            outMatchUpdated = true
                                        }

                                        if effectiveSelfValid4 && !isSuppressedSuffix4 {
                                            statePtr[d4Idx] = DPNodeState(row0: cCur4, row1: 0.0, genStamp: curGen, validGen: curGen)
                                            nodeValid3 = true
                                        }
                                    }
                                }

                                if nodeValid3 {
                                    st3.validGen = curGen
                                    nodeValid2 = true
                                }
                                statePtr[d3Idx] = st3
                            }
                        }

                        if nodeValid2 {
                            st2.validGen = curGen
                            nodeValid1 = true
                        }
                        statePtr[d2Idx] = st2
                    }
                }

                if nodeValid1 {
                    st1.validGen = curGen
                    anyRootChildValid = true
                }
                statePtr[d1Idx] = st1
            }
        }

        if 2.0 <= 3.0 || anyRootChildValid {
            rootSt.validGen = curGen
        }
        statePtr[0] = rootSt

        _visitedNodesInStep &+= visited
        _bestDistance = outBestDist
        bestMatchNodeIndex = outBestNode
        bestMatchSuffixLen = outBestSuffix
        bestMatchIsUser = outBestIsUser
        _bestPrefixDistance = outBestPrefixDist
        bestPrefixNodeIndex = outBestPrefixNode
        bestPrefixSuffixLen = outBestPrefixSuffix
        bestPrefixIsUser = outBestPrefixIsUser
        _exactDistance = outExactDist
        if outMatchUpdated {
            bestComposedMatch = nil
            cachedBestMatch = nil
            cachedBestPrefixMatch = nil
        }
    }

    private func runStepTwoSuffix(
        nodeIdx: Int,
        start: Int,
        count: Int,
        depth: Int,
        maxDepthLimit: Int,
        bound: Double,
        cPrev: Double,
        cCur: Double,
        lowerVal: UInt32,
        lutRowBase: Int,
        fallbackSub: Double,
        hasSuppressed: Bool,
        isUserLexicon: Bool,
        prevGen: UInt32,
        curGen: UInt32,
        epsilon: Double,
        suffixPtr: UnsafePointer<UInt32>,
        lutPtr: UnsafePointer<Double>,
        sStatePtr: UnsafeMutablePointer<DPSuffixState>,
        nodeValid initialValid: Bool,
        outBestDist: inout Double,
        outBestNode: inout Int32,
        outBestSuffix: inout Int32,
        outBestIsUser: inout Bool,
        outBestPrefixDist: inout Double,
        outBestPrefixNode: inout Int32,
        outBestPrefixSuffix: inout Int32,
        outBestPrefixIsUser: inout Bool,
        outExactDist: inout Double,
        outMatchUpdated: inout Bool
    ) -> Bool {
        var nodeValid = initialValid
        var prevCellPrev = cPrev
        var prevCellCur = cCur
        var j = 0
        while j < count {
            let sIdx = start &+ j
            var sSt = sStatePtr[sIdx]
            if prevCellCur >= bound && prevCellPrev >= bound && sSt.genStamp != prevGen {
                break
            }
            let sDepth = depth &+ 1 &+ j
            if sDepth > maxDepthLimit {
                break
            }
            let sPrev = (sSt.genStamp == prevGen) ? sSt.row1 : Double.infinity
            let sCur: Double
            if sDepth <= 5 {
                let sScalar = suffixPtr[sIdx]
                if sScalar == lowerVal {
                    sCur = prevCellPrev
                } else {
                    let sub: Double
                    if lutRowBase >= 0 {
                        if sScalar < 128 {
                            sub = lutPtr[lutRowBase &+ Int(sScalar)]
                        } else if sScalar >= 0x0E00 && sScalar < 0x0E7F {
                            sub = lutPtr[lutRowBase &+ 128 &+ Int(sScalar &- 0x0E00)]
                        } else {
                            sub = fallbackSub
                        }
                    } else {
                        sub = fallbackSub
                    }
                    let addCost = prevCellCur + 1.0
                    let subCost = prevCellPrev + sub
                    let delCost = sPrev + 1.0
                    let m1 = addCost < subCost ? addCost : subCost
                    sCur = m1 < delCost ? m1 : delCost
                }
            } else {
                sCur = prevCellCur + 1.0
            }
            sSt.row0 = sCur
            sSt.genStamp = curGen
            sStatePtr[sIdx] = sSt

            if sCur < bound {
                nodeValid = true
                if sCur < outBestPrefixDist {
                    outBestPrefixDist = sCur
                    outBestPrefixIsUser = isUserLexicon
                    outBestPrefixNode = Int32(nodeIdx)
                    outBestPrefixSuffix = Int32(j &+ 1)
                    outMatchUpdated = true
                }
            }
            if j == count &- 1 {
                if !hasSuppressed || !isBaseWordSuppressed(nodeIndex: nodeIdx, suffixLength: count) {
                    if sCur < bound && sCur < outBestDist {
                        outBestDist = sCur
                        outBestIsUser = isUserLexicon
                        outBestNode = Int32(nodeIdx)
                        outBestSuffix = Int32(count)
                        outMatchUpdated = true
                    }
                    if sCur < epsilon && sCur < outExactDist {
                        outExactDist = sCur
                    }
                }
            }
            prevCellPrev = sPrev
            prevCellCur = sCur
            j &+= 1
        }
        return nodeValid
    }

    private func updateDP(
        lexicon: CompiledLexicon,
        state: LexiconDPState,
        isUserLexicon: Bool,
        m: Int,
        lowerVal: UInt32,
        distRowIdx: Int,
        prevGen: UInt32,
        curGen: UInt32,
        curIsOdd: Bool
    ) {
        guard !lexicon.nodes.isEmpty else { return }
        let hasSuppressed = !isUserLexicon && !suppressedBaseWords.isEmpty
        let addDist = config.addDistance
        let delDist = config.deleteDistance
        let maxID = config.maxInsertDelete
        let maxIDDouble = Double(maxID)
        let maxDepthLimit = m + maxID + config.maxDepth
        let quota = config.quota
        let epsilon = config.epsilon
        let fallbackSub = config.distanceCosts.substitution
        let lutRowBase = distRowIdx >= 0 ? distRowIdx * DistanceLUT.size : -1

        let inf = Double.infinity
        let m1Add1 = addDist
        let m1Add2 = 2.0 * addDist
        let m1Add3 = 3.0 * addDist
        let m1Add4 = 4.0 * addDist
        let isStepOne = (m == 1)
        let bTablePtr = UnsafePointer(boundTablePtr)
        let bTableCap = boundTableCapacity

        var visited = 0
        var outBestDist = _bestDistance
        var outBestNode = bestMatchNodeIndex
        var outBestSuffix = bestMatchSuffixLen
        var outBestIsUser = bestMatchIsUser
        var outBestPrefixDist = _bestPrefixDistance
        var outBestPrefixNode = bestPrefixNodeIndex
        var outBestPrefixSuffix = bestPrefixSuffixLen
        var outBestPrefixIsUser = bestPrefixIsUser
        var outExactDist = _exactDistance
        var outMatchUpdated = false

        let nodesPtr = lexicon.nodesPtr
        let suffixPtr = lexicon.suffixPtr
        let lutPtr = UnsafePointer(distanceLUT.tablePtr)
        ensureDPStackCapacity(maxDepthLimit + 2)
        let stackPtr = dpStackPtr
        let statePtr = state.nodeStatePtr
        let sStatePtr = state.suffixStatePtr

        var rootSt = statePtr[0]
        let rootPrev = curIsOdd ? rootSt.row0 : rootSt.row1
        let rootCur = rootPrev + delDist
        if curIsOdd {
            rootSt.row1 = rootCur
        } else {
            rootSt.row0 = rootCur
        }
        rootSt.genStamp = curGen
        let rootWasValid = (rootSt.validGen == prevGen)
        let rootBound = maxIDDouble + epsilon
        var anyRootChildValid = false
        var sp = 0

        if rootWasValid || rootCur < rootBound {
            let root = nodesPtr[0]
            let rootCStart = Int32(root.childOrSuffixStart)
            let rootCEnd = rootCStart + Int32(root.childOrSuffixCount)
            if rootCStart < rootCEnd {
                stackPtr[0] = DPStackFrame(
                    nodeIdx: 0,
                    parentFrameIdx: -1,
                    cPrev: rootPrev,
                    cCur: rootCur,
                    childStart: rootCStart,
                    childEnd: rootCEnd,
                    childCursor: rootCStart,
                    valid: false
                )
                sp = 1
            }
        }

        // Cache active frame in local variables to avoid stackPtr writes on every child.
        while sp > 0 {
            let topIdx = sp - 1
            var frame = stackPtr[topIdx]
            var cursor = frame.childCursor
            let endCursor = frame.childEnd
            let pPrev = frame.cPrev
            let pCur = frame.cCur
            let pCurPlusAdd = pCur + addDist
            var frameValid = frame.valid
            var pushedChild = false

            while cursor < endCursor {
                let nodeIdx = Int(cursor)
                cursor += 1

                let node = nodesPtr[nodeIdx]
                let maxWordLen = Int(node.maxWordLength)
                let effLen = m > maxWordLen ? m : maxWordLen
                let bound = effLen < bTableCap ? bTablePtr[effLen] : max(epsilon, min(quota * Double(effLen), maxIDDouble))

                let wasValid: Bool
                let cPrev: Double
                var nodeSt: DPNodeState

                if isStepOne {
                    if pPrev >= bound && pCurPlusAdd >= bound {
                        continue
                    }
                    wasValid = false
                    visited &+= 1
                    let depth = Int(node.depth)
                    switch depth {
                    case 1: cPrev = m1Add1
                    case 2: cPrev = m1Add2
                    case 3: cPrev = m1Add3
                    case 4: cPrev = m1Add4
                    default: cPrev = Double(depth) * addDist
                    }
                    nodeSt = DPNodeState(row0: 0.0, row1: 0.0, genStamp: 0, validGen: 0)
                } else {
                    nodeSt = statePtr[nodeIdx]
                    wasValid = (nodeSt.validGen == prevGen)
                    if !wasValid && pPrev >= bound && pCurPlusAdd >= bound {
                        if nodeSt.genStamp != prevGen {
                            continue
                        }
                        let prevVal = curIsOdd ? nodeSt.row0 : nodeSt.row1
                        if prevVal + delDist >= bound {
                            continue
                        }
                    }
                    visited &+= 1
                    if nodeSt.genStamp == prevGen {
                        cPrev = curIsOdd ? nodeSt.row0 : nodeSt.row1
                    } else {
                        cPrev = inf
                    }
                }

                let depth = Int(node.depth)
                let cCur: Double
                if depth <= m + maxID {
                    if node.scalar == lowerVal {
                        cCur = pPrev
                    } else {
                        let sub: Double
                        let lutCol = node.lutCol
                        if lutRowBase >= 0 && lutCol < 255 {
                            sub = lutPtr[lutRowBase + Int(lutCol)]
                        } else {
                            sub = fallbackSub
                        }
                        let subCost = pPrev + sub
                        let delCost = cPrev + delDist
                        let m1 = pCurPlusAdd < subCost ? pCurPlusAdd : subCost
                        cCur = m1 < delCost ? m1 : delCost
                    }
                } else {
                    cCur = pCurPlusAdd
                }

                let selfValid = cCur < bound
                let flags = node.flags
                var nodeSuppressed = false
                if (flags & 1) != 0 {
                    if hasSuppressed && isBaseWordSuppressed(nodeIndex: nodeIdx, suffixLength: 0) {
                        nodeSuppressed = true
                    } else {
                        if cCur < bound && cCur < outBestDist {
                            outBestDist = cCur
                            outBestIsUser = isUserLexicon
                            outBestNode = Int32(nodeIdx)
                            outBestSuffix = 0
                            outMatchUpdated = true
                        }
                        if cCur < epsilon && cCur < outExactDist {
                            outExactDist = cCur
                        }
                    }
                }

                let isSuppressedSubtree = hasSuppressed && suppressedSubtreeNodes.contains(nodeIdx)
                let isSuppressedLeaf = (nodeSuppressed && (flags & 2) == 0 && node.childOrSuffixCount == 0) || isSuppressedSubtree
                let effectiveSelfValid = selfValid && !isSuppressedLeaf
                let canExpandChildren = !isSuppressedSubtree && (wasValid || cPrev < bound || (cCur + addDist) < bound)
                let isSuppressedSuffix = isSuppressedSubtree || ((flags & 2) != 0 && hasSuppressed && (effectiveSelfValid || canExpandChildren) && isBaseWordSuppressed(nodeIndex: nodeIdx, suffixLength: Int(node.childOrSuffixCount)))

                if effectiveSelfValid && !isSuppressedSuffix && cCur < outBestPrefixDist {
                    outBestPrefixDist = cCur
                    outBestPrefixIsUser = isUserLexicon
                    outBestPrefixNode = Int32(nodeIdx)
                    outBestPrefixSuffix = 0
                    outMatchUpdated = true
                }

                if !effectiveSelfValid && !wasValid {
                    continue
                }

                if curIsOdd {
                    nodeSt.row1 = cCur
                } else {
                    nodeSt.row0 = cCur
                }
                nodeSt.genStamp = curGen

                var nodeValid = effectiveSelfValid && !isSuppressedSuffix

                if (flags & 2) != 0 {
                    if canExpandChildren && !isSuppressedSuffix {
                        let sStart = Int(node.childOrSuffixStart)
                        let sCount = Int(node.childOrSuffixCount)
                        var prevCellPrev = cPrev
                        var prevCellCur = cCur
                        var j = 0

                        while j < sCount {
                            let sIdx = sStart + j
                            var sSt = sStatePtr[sIdx]
                            if prevCellCur >= bound && prevCellPrev >= bound && sSt.genStamp != prevGen {
                                break
                            }
                            let sDepth = depth + 1 + j
                            if sDepth > maxDepthLimit {
                                break
                            }
                            let sScalar = suffixPtr[sIdx]

                            let sPrev: Double
                            if sSt.genStamp == prevGen {
                                sPrev = curIsOdd ? sSt.row0 : sSt.row1
                            } else if isStepOne {
                                switch sDepth {
                                case 2: sPrev = m1Add2
                                case 3: sPrev = m1Add3
                                case 4: sPrev = m1Add4
                                default: sPrev = Double(sDepth) * addDist
                                }
                            } else {
                                sPrev = inf
                            }

                            let sCur: Double
                            if sDepth <= m + maxID {
                                if sScalar == lowerVal {
                                    sCur = prevCellPrev
                                } else {
                                    let sub: Double
                                    if lutRowBase >= 0 {
                                        if sScalar < 128 {
                                            sub = lutPtr[lutRowBase + Int(sScalar)]
                                        } else if sScalar >= 0x0E00 && sScalar < 0x0E7F {
                                            sub = lutPtr[lutRowBase + 128 + Int(sScalar - 0x0E00)]
                                        } else {
                                            sub = fallbackSub
                                        }
                                    } else {
                                        sub = fallbackSub
                                    }
                                    let addCost = prevCellCur + addDist
                                    let subCost = prevCellPrev + sub
                                    let delCost = sPrev + delDist
                                    let m1 = addCost < subCost ? addCost : subCost
                                    sCur = m1 < delCost ? m1 : delCost
                                }
                            } else {
                                sCur = prevCellCur + addDist
                            }

                            if curIsOdd {
                                sSt.row1 = sCur
                            } else {
                                sSt.row0 = sCur
                            }
                            sSt.genStamp = curGen
                            sStatePtr[sIdx] = sSt

                            if sCur < bound {
                                nodeValid = true
                                if sCur < outBestPrefixDist {
                                    outBestPrefixDist = sCur
                                    outBestPrefixIsUser = isUserLexicon
                                    outBestPrefixNode = Int32(nodeIdx)
                                    outBestPrefixSuffix = Int32(j + 1)
                                    outMatchUpdated = true
                                }
                            }

                            if j == sCount - 1 {
                                if !hasSuppressed || !isBaseWordSuppressed(nodeIndex: nodeIdx, suffixLength: sCount) {
                                    if sCur < bound && sCur < outBestDist {
                                        outBestDist = sCur
                                        outBestIsUser = isUserLexicon
                                        outBestNode = Int32(nodeIdx)
                                        outBestSuffix = Int32(sCount)
                                        outMatchUpdated = true
                                    }
                                    if sCur < epsilon && sCur < outExactDist {
                                        outExactDist = sCur
                                    }
                                }
                            }

                            prevCellPrev = sPrev
                            prevCellCur = sCur
                            j += 1
                        }
                    }

                    if nodeValid {
                        nodeSt.validGen = curGen
                        frameValid = true
                    }
                    statePtr[nodeIdx] = nodeSt
                } else if canExpandChildren && node.childOrSuffixCount > 0 && depth < maxDepthLimit {
                    statePtr[nodeIdx] = nodeSt
                    frame.childCursor = cursor
                    frame.valid = frameValid
                    stackPtr[topIdx] = frame

                    let cStart = Int32(node.childOrSuffixStart)
                    let cEnd = cStart + Int32(node.childOrSuffixCount)
                    stackPtr[sp] = DPStackFrame(
                        nodeIdx: Int32(nodeIdx),
                        parentFrameIdx: Int32(topIdx),
                        cPrev: cPrev,
                        cCur: cCur,
                        childStart: cStart,
                        childEnd: cEnd,
                        childCursor: cStart,
                        valid: nodeValid
                    )
                    sp += 1
                    pushedChild = true
                    break
                } else {
                    if nodeValid {
                        nodeSt.validGen = curGen
                        frameValid = true
                    }
                    statePtr[nodeIdx] = nodeSt
                }
            }

            if !pushedChild {
                sp -= 1
                if frame.nodeIdx == 0 {
                    anyRootChildValid = frameValid
                } else if frameValid {
                    statePtr[Int(frame.nodeIdx)].validGen = curGen
                    if frame.parentFrameIdx >= 0 {
                        stackPtr[Int(frame.parentFrameIdx)].valid = true
                    }
                }
            }
        }

        if rootCur <= maxIDDouble || anyRootChildValid {
            rootSt.validGen = curGen
        }
        statePtr[0] = rootSt

        _visitedNodesInStep += visited
        _bestDistance = outBestDist
        bestMatchNodeIndex = outBestNode
        bestMatchSuffixLen = outBestSuffix
        bestMatchIsUser = outBestIsUser
        _bestPrefixDistance = outBestPrefixDist
        bestPrefixNodeIndex = outBestPrefixNode
        bestPrefixSuffixLen = outBestPrefixSuffix
        bestPrefixIsUser = outBestPrefixIsUser
        _exactDistance = outExactDist
        if outMatchUpdated {
            bestComposedMatch = nil
            cachedBestMatch = nil
            cachedBestPrefixMatch = nil
        }
    }

    private func isBaseWordSuppressed(nodeIndex: Int, suffixLength: Int) -> Bool {
        let word = baseLexicon.reconstructWord(nodeIndex: nodeIndex, suffixLength: suffixLength)
        return suppressedBaseWords.contains(word)
    }

    @inline(__always)
    private func isComposedWordSuppressed(_ word: String) -> Bool {
        if suppressedBaseWords.isEmpty && suppressedComposedWords.isEmpty {
            return false
        }
        return suppressedBaseWords.contains(word) || suppressedComposedWords.contains(word)
    }

    private func canComposeNormalizedWord(_ normalized: String) -> Bool {
        let scalars = normalized.unicodeScalars.map(\.value)
        let n = scalars.count
        guard n >= 2 && n <= Self.maxComposibleLength else {
            return false
        }
        var memo = ContiguousArray<UInt8>(repeating: 0, count: n + 1)
        memo[n] = 3
        let (_, exact) = scalars.withUnsafeBufferPointer { scalarsBuf in
            guard let scalarsPtr = scalarsBuf.baseAddress else {
                return (false, false)
            }
            return memo.withUnsafeMutableBufferPointer { memoBuf in
                guard let memoPtr = memoBuf.baseAddress else {
                    return (false, false)
                }
                return solveComposeIterative(
                    startOffset: 0,
                    n: n,
                    scalarsPtr: scalarsPtr,
                    memoPtr: memoPtr
                )
            }
        }
        return exact
    }

    private static let maxComposibleLength = 256

    private func tryCompose(at startOffset: Int) -> (matched: Bool, exact: Bool) {
        let n = lowerScalars.count
        if startOffset >= n || (n - startOffset) > Self.maxComposibleLength {
            return (false, false)
        }
        let needed = n + 1
        if composeMemo.count < needed {
            composeMemo = ContiguousArray(repeating: 0, count: max(needed, 64))
        }
        composeMemo[n] = 3
        return lowerScalars.withUnsafeBufferPointer { scalarsBuf in
            guard let scalarsPtr = scalarsBuf.baseAddress else {
                return (false, false)
            }
            return composeMemo.withUnsafeMutableBufferPointer { memoBuf in
                guard let memoPtr = memoBuf.baseAddress else {
                    return (false, false)
                }
                return solveComposeIterative(
                    startOffset: startOffset,
                    n: n,
                    scalarsPtr: scalarsPtr,
                    memoPtr: memoPtr
                )
            }
        }
    }

    private func solveComposeIterative(
        startOffset: Int,
        n: Int,
        scalarsPtr: UnsafePointer<UInt32>,
        memoPtr: UnsafeMutablePointer<UInt8>
    ) -> (matched: Bool, exact: Bool) {
        let baseNodesPtr = baseLexicon.nodesPtr
        let baseSuffixPtr = baseLexicon.suffixPtr
        let baseRootLUTPtr = baseLexicon.rootLUTPtr
        let hasSuppressed = !suppressedBaseWords.isEmpty

        for index in stride(from: n - 1, through: startOffset, by: -1) {
            var anyPartial = false
            var anyExact = false
            var reachedValidPrefixEnd = false

            // Step base lexicon from root along lowerScalars[index..<n]
            var baseNodeIdx = 0
            var i = index

            while i < n {
                let scalar = scalarsPtr[i]
                let nextIdxOpt: Int?
                if baseNodeIdx == 0 {
                    if scalar < 128 {
                        let hit = baseRootLUTPtr[Int(scalar)]
                        nextIdxOpt = hit >= 0 ? Int(hit) : nil
                    } else if scalar >= 0x0E00 && scalar < 0x0E7F {
                        let hit = baseRootLUTPtr[128 &+ Int(scalar &- 0x0E00)]
                        nextIdxOpt = hit >= 0 ? Int(hit) : nil
                    } else {
                        nextIdxOpt = baseLexicon.childIndexPtr(of: 0, scalar: scalar)
                    }
                } else {
                    let parent = baseNodesPtr[baseNodeIdx]
                    let count = Int(parent.childCount)
                    if count == 0 {
                        nextIdxOpt = nil
                    } else {
                        let start = Int(parent.childStart)
                        var lo = 0
                        var hi = count &- 1
                        var found: Int? = nil
                        while lo <= hi {
                            let mid = (lo &+ hi) >> 1
                            let midScalar = baseNodesPtr[start &+ mid].scalar
                            if midScalar == scalar {
                                found = start &+ mid
                                break
                            } else if midScalar < scalar {
                                lo = mid &+ 1
                            } else {
                                hi = mid &- 1
                            }
                        }
                        nextIdxOpt = found
                    }
                }
                guard let nextIdx = nextIdxOpt else {
                    break
                }
                let node = baseNodesPtr[nextIdx]
                i &+= 1

                if node.suffixCount > 0 {
                    let sStart = Int(node.suffixStart)
                    let sLen = Int(node.suffixCount)
                    let remaining = n - i
                    if remaining < sLen {
                        var prefixOk = true
                        var j = 0
                        while j < remaining {
                            if baseSuffixPtr[sStart + j] != scalarsPtr[i + j] {
                                prefixOk = false
                                break
                            }
                            j += 1
                        }
                        if prefixOk {
                            if !hasSuppressed || !isBaseWordSuppressed(nodeIndex: nextIdx, suffixLength: sLen) {
                                reachedValidPrefixEnd = true
                            }
                        }
                        break
                    } else {
                        var fullOk = true
                        var j = 0
                        while j < sLen {
                            if baseSuffixPtr[sStart + j] != scalarsPtr[i + j] {
                                fullOk = false
                                break
                            }
                            j += 1
                        }
                        if fullOk {
                            let wordEnd = i + sLen
                            let suppressed = hasSuppressed && isBaseWordSuppressed(nodeIndex: nextIdx, suffixLength: sLen)
                            if !suppressed {
                                let subVal = memoPtr[wordEnd]
                                if subVal >= 2 { anyPartial = true }
                                if subVal == 3 {
                                    anyExact = true
                                    break
                                }
                            }
                        }
                        break
                    }
                }

                let subtreeSuppressed = hasSuppressed && suppressedSubtreeNodes.contains(nextIdx)
                if subtreeSuppressed {
                    break
                }

                let terminalSuppressed = node.isTerminal && hasSuppressed && isBaseWordSuppressed(nodeIndex: nextIdx, suffixLength: 0)
                if i == n {
                    if node.childCount > 0 || (node.isTerminal && !terminalSuppressed) {
                        reachedValidPrefixEnd = true
                    }
                }

                if node.isTerminal && !terminalSuppressed {
                    let subVal = memoPtr[i]
                    if subVal >= 2 { anyPartial = true }
                    if subVal == 3 {
                        anyExact = true
                        break
                    }
                }

                baseNodeIdx = nextIdx
            }

            // Also step userLexicon if present and not yet exact
            if !anyExact, let userLexicon {
                let userNodesPtr = userLexicon.nodesPtr
                let userSuffixPtr = userLexicon.suffixPtr
                var userNodeIdx = 0
                var ui = index
                while ui < n {
                    guard let nextIdx = userLexicon.childIndexPtr(of: userNodeIdx, scalar: scalarsPtr[ui]) else {
                        break
                    }
                    let node = userNodesPtr[nextIdx]
                    ui += 1

                    if node.suffixCount > 0 {
                        let sStart = Int(node.suffixStart)
                        let sLen = Int(node.suffixCount)
                        let remaining = n - ui
                        if remaining < sLen {
                            var prefixOk = true
                            var j = 0
                            while j < remaining {
                                if userSuffixPtr[sStart + j] != scalarsPtr[ui + j] {
                                    prefixOk = false
                                    break
                                }
                                j += 1
                            }
                            if prefixOk {
                                reachedValidPrefixEnd = true
                            }
                            break
                        } else {
                            var fullOk = true
                            var j = 0
                            while j < sLen {
                                if userSuffixPtr[sStart + j] != scalarsPtr[ui + j] {
                                    fullOk = false
                                    break
                                }
                                j += 1
                            }
                            if fullOk {
                                let subVal = memoPtr[ui + sLen]
                                if subVal >= 2 { anyPartial = true }
                                if subVal == 3 {
                                    anyExact = true
                                    break
                                }
                            }
                            break
                        }
                    }

                    if ui == n && (node.childCount > 0 || node.isTerminal) {
                        reachedValidPrefixEnd = true
                    }

                    if node.isTerminal {
                        let subVal = memoPtr[ui]
                        if subVal >= 2 { anyPartial = true }
                        if subVal == 3 {
                            anyExact = true
                            break
                        }
                    }

                    userNodeIdx = nextIdx
                }
            }

            let matched = anyPartial || reachedValidPrefixEnd
            memoPtr[index] = anyExact ? 3 : (matched ? 2 : 1)
        }

        let startVal = memoPtr[startOffset]
        return (startVal >= 2, startVal == 3)
    }
}
