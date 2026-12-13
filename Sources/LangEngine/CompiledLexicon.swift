import Foundation

public struct FlatTrieNode: Sendable {
    public let scalar: UInt32
    public let childOrSuffixStart: UInt32
    public let childOrSuffixCount: UInt16
    public let depth: UInt16
    public let maxWordLength: UInt16
    public let flags: UInt8
    public let lutCol: UInt8

    @inlinable public var isTerminal: Bool { (flags & 1) != 0 }
    @inlinable public var hasSuffix: Bool { (flags & 2) != 0 }
    @inlinable public var childStart: UInt32 { hasSuffix ? 0 : childOrSuffixStart }
    @inlinable public var childCount: UInt16 { hasSuffix ? 0 : childOrSuffixCount }
    @inlinable public var suffixStart: UInt32 { hasSuffix ? childOrSuffixStart : 0 }
    @inlinable public var suffixCount: UInt16 { hasSuffix ? childOrSuffixCount : 0 }

    @inlinable
    public init(
        scalar: UInt32,
        childStart: UInt32,
        suffixStart: UInt32,
        childCount: UInt16,
        suffixCount: UInt16,
        depth: UInt16,
        maxWordLength: UInt16,
        isTerminal: Bool
    ) {
        self.scalar = scalar
        if suffixCount > 0 {
            self.childOrSuffixStart = suffixStart
            self.childOrSuffixCount = suffixCount
            self.flags = (isTerminal ? 1 : 0) | 2
        } else {
            self.childOrSuffixStart = childStart
            self.childOrSuffixCount = childCount
            self.flags = isTerminal ? 1 : 0
        }
        self.depth = depth
        self.maxWordLength = maxWordLength
        if scalar < 128 {
            self.lutCol = UInt8(scalar)
        } else if scalar >= 0x0E00 && scalar < 0x0E7F {
            self.lutCol = UInt8(128 + (scalar - 0x0E00))
        } else {
            self.lutCol = 255
        }
    }
}

public final class CompiledLexicon: @unchecked Sendable {
    public let nodes: ContiguousArray<FlatTrieNode>
    public let parentIndices: ContiguousArray<UInt32>
    public let suffixArena: ContiguousArray<UInt32>
    public let wordCount: Int
    public let maxWordLength: Int

    @usableFromInline
    let nodesPtr: UnsafePointer<FlatTrieNode>
    @usableFromInline
    let suffixPtr: UnsafePointer<UInt32>
    @usableFromInline
    let rootLUTPtr: UnsafePointer<Int32>
    private let ownedNodes: UnsafeMutableBufferPointer<FlatTrieNode>
    private let ownedSuffix: UnsafeMutableBufferPointer<UInt32>
    private let ownedRootLUT: UnsafeMutableBufferPointer<Int32>

    deinit {
        ownedNodes.deallocate()
        ownedSuffix.deallocate()
        ownedRootLUT.deallocate()
    }

    internal static func normalizeWord(_ word: String) -> String {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return normalizeInputString(trimmed)
    }

    internal static func normalizeInputString(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var isAllASCII = true
        var hasASCIIUpper = false
        for byte in text.utf8 {
            if byte >= 0x80 {
                isAllASCII = false
                break
            }
            if byte >= 0x41 && byte <= 0x5A {
                hasASCIIUpper = true
            }
        }
        if isAllASCII {
            return hasASCIIUpper ? text.lowercased() : text
        }
        let nfc1 = composeThaiSaraAm(text.precomposedStringWithCanonicalMapping)
        let lowered = nfc1.lowercased()
        return composeThaiSaraAm(lowered.precomposedStringWithCanonicalMapping)
    }

    private static func composeThaiSaraAm(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value == 0x0E4D }) else {
            return text
        }
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s.value == 0x0E4D, i + 1 < scalars.count {
                let next = scalars[i + 1]
                if next.value == 0x0E32 {
                    out.append(Unicode.Scalar(0x0E33)!)
                    i += 2
                    continue
                }
                if next.value >= 0x0E48 && next.value <= 0x0E4B,
                   i + 2 < scalars.count,
                   scalars[i + 2].value == 0x0E32 {
                    out.append(next)
                    out.append(Unicode.Scalar(0x0E33)!)
                    i += 3
                    continue
                }
            }
            out.append(s)
            i += 1
        }
        return String(out)
    }

    public convenience init(words: [String]) {
        var normalizedWords: [[UInt32]] = []
        normalizedWords.reserveCapacity(words.count)
        for raw in words {
            let trimmed = Self.normalizeWord(raw)
            guard !trimmed.isEmpty else { continue }
            var scalars: [UInt32] = []
            scalars.reserveCapacity(trimmed.unicodeScalars.count)
            for s in trimmed.unicodeScalars {
                scalars.append(s.value)
            }
            normalizedWords.append(scalars)
        }
        self.init(normalizedScalarWords: normalizedWords)
    }

    init(normalizedScalarWords rawWords: [[UInt32]]) {
        if rawWords.isEmpty {
            let emptyRoot = FlatTrieNode(
                scalar: 0,
                childStart: 0,
                suffixStart: 0,
                childCount: 0,
                suffixCount: 0,
                depth: 0,
                maxWordLength: 0,
                isTerminal: false
            )
            self.nodes = ContiguousArray([emptyRoot])
            self.parentIndices = ContiguousArray([0])
            self.suffixArena = ContiguousArray()
            self.wordCount = 0
            self.maxWordLength = 0
            let nBuf = UnsafeMutableBufferPointer<FlatTrieNode>.allocate(capacity: 1)
            nBuf[0] = emptyRoot
            self.ownedNodes = nBuf
            self.nodesPtr = UnsafePointer(nBuf.baseAddress!)
            let sBuf = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: 1)
            sBuf[0] = 0
            self.ownedSuffix = sBuf
            self.suffixPtr = UnsafePointer(sBuf.baseAddress!)
            let rBuf = UnsafeMutableBufferPointer<Int32>.allocate(capacity: 256)
            rBuf.initialize(repeating: -1)
            self.ownedRootLUT = rBuf
            self.rootLUTPtr = UnsafePointer(rBuf.baseAddress!)
            return
        }

        let sorted = rawWords.sorted { a, b in
            a.lexicographicallyPrecedes(b)
        }

        // Deduplicate sorted words.
        var uniqueWords: [[UInt32]] = []
        uniqueWords.reserveCapacity(sorted.count)
        for w in sorted {
            if let last = uniqueWords.last, last == w {
                continue
            }
            uniqueWords.append(w)
        }

        // Build temporary pointer-free builder trie in insertion order.
        // Because words are sorted lexicographically, children of every node are strictly increasing by scalar.
        var bScalar = ContiguousArray<UInt32>()
        var bChildren = ContiguousArray<[Int32]>()
        var bTerminal = ContiguousArray<Bool>()
        var bMaxLen = ContiguousArray<UInt16>()
        var bWordCount = ContiguousArray<Int32>()

        bScalar.reserveCapacity(uniqueWords.count * 2)
        bChildren.reserveCapacity(uniqueWords.count * 2)
        bTerminal.reserveCapacity(uniqueWords.count * 2)
        bMaxLen.reserveCapacity(uniqueWords.count * 2)
        bWordCount.reserveCapacity(uniqueWords.count * 2)

        // Root node at index 0.
        bScalar.append(0)
        bChildren.append([])
        bTerminal.append(false)
        bMaxLen.append(0)
        bWordCount.append(0)

        var pathStack: [Int32] = [0]
        var prevWord: [UInt32] = []
        var globalMaxLen = 0

        for word in uniqueWords {
            let wordLen = min(word.count, Int(UInt16.max))
            if wordLen > globalMaxLen { globalMaxLen = wordLen }

            var lcp = 0
            let limit = min(prevWord.count, word.count)
            while lcp < limit && prevWord[lcp] == word[lcp] {
                lcp += 1
            }

            // Pop nodes no longer on the active prefix path and propagate maxLen & wordCount upward.
            while pathStack.count - 1 > lcp {
                let child = pathStack.removeLast()
                let parent = pathStack[pathStack.count - 1]
                if bMaxLen[Int(child)] > bMaxLen[Int(parent)] {
                    bMaxLen[Int(parent)] = bMaxLen[Int(child)]
                }
                bWordCount[Int(parent)] &+= bWordCount[Int(child)]
            }

            var current = pathStack[pathStack.count - 1]
            for i in lcp..<word.count {
                let scalar = word[i]
                let newIdx = Int32(bScalar.count)
                bScalar.append(scalar)
                bChildren.append([])
                bTerminal.append(false)
                bMaxLen.append(0)
                bWordCount.append(0)
                bChildren[Int(current)].append(newIdx)
                pathStack.append(newIdx)
                current = newIdx
            }

            let len16 = UInt16(wordLen)
            if len16 > bMaxLen[Int(current)] {
                bMaxLen[Int(current)] = len16
            }
            if !bTerminal[Int(current)] {
                bTerminal[Int(current)] = true
                bWordCount[Int(current)] &+= 1
            }

            prevWord = word
        }

        while pathStack.count > 1 {
            let child = pathStack.removeLast()
            let parent = pathStack[pathStack.count - 1]
            if bMaxLen[Int(child)] > bMaxLen[Int(parent)] {
                bMaxLen[Int(parent)] = bMaxLen[Int(child)]
            }
            bWordCount[Int(parent)] &+= bWordCount[Int(child)]
        }

        // Convert builder trie into BFS-ordered FlatTrieNode array with leaf-tail suffix packing.
        var flatNodes = ContiguousArray<FlatTrieNode>()
        var flatParents = ContiguousArray<UInt32>()
        var suffixArena = ContiguousArray<UInt32>()
        flatNodes.reserveCapacity(bScalar.count / 2 + 1)
        flatParents.reserveCapacity(bScalar.count / 2 + 1)
        suffixArena.reserveCapacity(bScalar.count / 2)

        // Allocate root first, then BFS expand children contiguously.
        flatNodes.append(
            FlatTrieNode(
                scalar: 0,
                childStart: 0,
                suffixStart: 0,
                childCount: 0,
                suffixCount: 0,
                depth: 0,
                maxWordLength: bMaxLen[0],
                isTerminal: bTerminal[0]
            )
        )
        flatParents.append(0)

        var queue: [(flatIdx: Int, builderIdx: Int32, depth: UInt16)] = [(0, 0, 0)]
        queue.reserveCapacity(flatNodes.capacity)
        var head = 0

        while head < queue.count {
            let item = queue[head]
            head += 1

            let bIdx = Int(item.builderIdx)
            let children = bChildren[bIdx]
            if children.isEmpty {
                continue
            }

            let childStart = UInt32(flatNodes.count)
            let childCount = UInt16(children.count)
            let childDepth = item.depth &+ 1

            let old = flatNodes[item.flatIdx]
            flatNodes[item.flatIdx] = FlatTrieNode(
                scalar: old.scalar,
                childStart: childStart,
                suffixStart: 0,
                childCount: childCount,
                suffixCount: 0,
                depth: old.depth,
                maxWordLength: old.maxWordLength,
                isTerminal: old.isTerminal
            )

            for cBuilderIdx in children {
                let cInt = Int(cBuilderIdx)
                let newFlatIdx = flatNodes.count

                // Leaf-tail suffix packing: if this child has exactly 1 word in its subtree,
                // is NOT itself terminal, and has a single-child chain down to the leaf,
                // pack the remaining chain into suffixArena.
                if !bTerminal[cInt] && bWordCount[cInt] == 1 && !bChildren[cInt].isEmpty {
                    let sStart = UInt32(suffixArena.count)
                    var cursor = bChildren[cInt][0]
                    while true {
                        let curInt = Int(cursor)
                        suffixArena.append(bScalar[curInt])
                        if bTerminal[curInt] || bChildren[curInt].isEmpty {
                            break
                        }
                        cursor = bChildren[curInt][0]
                    }
                    let sCount = UInt16(UInt32(suffixArena.count) - sStart)
                    flatNodes.append(
                        FlatTrieNode(
                            scalar: bScalar[cInt],
                            childStart: 0,
                            suffixStart: sStart,
                            childCount: 0,
                            suffixCount: sCount,
                            depth: childDepth,
                            maxWordLength: bMaxLen[cInt],
                            isTerminal: false
                        )
                    )
                    flatParents.append(UInt32(item.flatIdx))
                } else {
                    flatNodes.append(
                        FlatTrieNode(
                            scalar: bScalar[cInt],
                            childStart: 0,
                            suffixStart: 0,
                            childCount: 0,
                            suffixCount: 0,
                            depth: childDepth,
                            maxWordLength: bMaxLen[cInt],
                            isTerminal: bTerminal[cInt]
                        )
                    )
                    flatParents.append(UInt32(item.flatIdx))
                    if !bChildren[cInt].isEmpty {
                        queue.append((newFlatIdx, cBuilderIdx, childDepth))
                    }
                }
            }
        }

        self.nodes = flatNodes
        self.parentIndices = flatParents
        self.suffixArena = suffixArena
        self.wordCount = uniqueWords.count
        self.maxWordLength = globalMaxLen

        let nBuf = UnsafeMutableBufferPointer<FlatTrieNode>.allocate(capacity: flatNodes.count)
        _ = nBuf.initialize(from: flatNodes)
        self.ownedNodes = nBuf
        self.nodesPtr = UnsafePointer(nBuf.baseAddress!)

        let sCap = max(1, suffixArena.count)
        let sBuf = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: sCap)
        if suffixArena.isEmpty {
            sBuf[0] = 0
        } else {
            _ = sBuf.initialize(from: suffixArena)
        }
        self.ownedSuffix = sBuf
        self.suffixPtr = UnsafePointer(sBuf.baseAddress!)

        let rBuf = UnsafeMutableBufferPointer<Int32>.allocate(capacity: 256)
        rBuf.initialize(repeating: -1)
        let rootNode = flatNodes[0]
        let rootStart = Int(rootNode.childStart)
        let rootCount = Int(rootNode.childCount)
        for offset in 0..<rootCount {
            let idx = rootStart + offset
            let s = flatNodes[idx].scalar
            if s < 128 {
                rBuf[Int(s)] = Int32(idx)
            } else if s >= 0x0E00 && s < 0x0E7F {
                rBuf[128 + Int(s - 0x0E00)] = Int32(idx)
            }
        }
        self.ownedRootLUT = rBuf
        self.rootLUTPtr = UnsafePointer(rBuf.baseAddress!)
    }

    @inlinable
    func childIndexPtr(of parentIdx: Int, scalar: UInt32) -> Int? {
        if parentIdx == 0 {
            if scalar < 128 {
                let hit = rootLUTPtr[Int(scalar)]
                return hit >= 0 ? Int(hit) : nil
            } else if scalar >= 0x0E00 && scalar < 0x0E7F {
                let hit = rootLUTPtr[128 + Int(scalar - 0x0E00)]
                return hit >= 0 ? Int(hit) : nil
            }
        }
        let parent = nodesPtr[parentIdx]
        let count = Int(parent.childCount)
        if count == 0 { return nil }
        let start = Int(parent.childStart)
        var lo = 0
        var hi = count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let midScalar = nodesPtr[start + mid].scalar
            if midScalar == scalar {
                return start + mid
            } else if midScalar < scalar {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return nil
    }

    @inlinable
    public func childIndex(of parentIdx: Int, scalar: UInt32) -> Int? {
        guard parentIdx >= 0 && parentIdx < nodes.count else {
            return nil
        }
        return childIndexPtr(of: parentIdx, scalar: scalar)
    }

    public func contains(_ normalizedWord: String) -> Bool {
        let normalized = Self.normalizeWord(normalizedWord)
        guard !normalized.isEmpty else { return false }
        var scalars: [UInt32] = []
        scalars.reserveCapacity(normalized.unicodeScalars.count)
        for s in normalized.unicodeScalars {
            scalars.append(s.value)
        }
        return containsScalars(scalars)
    }

    public func containsScalars(_ scalars: [UInt32]) -> Bool {
        matchScalars(scalars).isExact
    }

    func matchScalars(_ scalars: [UInt32]) -> (isExact: Bool, isPrefix: Bool, nodeIndex: Int, suffixLength: Int) {
        guard !scalars.isEmpty else { return (false, false, 0, 0) }
        var nodeIdx = 0
        var i = 0
        while i < scalars.count {
            guard let nextIdx = childIndex(of: nodeIdx, scalar: scalars[i]) else {
                return (false, false, 0, 0)
            }
            let node = nodes[nextIdx]
            i += 1
            if node.suffixCount > 0 {
                let sLen = Int(node.suffixCount)
                let remaining = scalars.count - i
                if remaining > sLen {
                    return (false, false, 0, 0)
                }
                let sStart = Int(node.suffixStart)
                for j in 0..<remaining {
                    if suffixArena[sStart + j] != scalars[i + j] {
                        return (false, false, 0, 0)
                    }
                }
                if remaining == sLen {
                    return (true, true, nextIdx, sLen)
                }
                return (false, true, nextIdx, remaining)
            }
            nodeIdx = nextIdx
        }
        let terminalNode = nodes[nodeIdx]
        if terminalNode.isTerminal {
            return (true, true, nodeIdx, 0)
        }
        if terminalNode.childCount > 0 {
            return (false, true, nodeIdx, 0)
        }
        return (false, false, 0, 0)
    }

    public func reconstructWord(nodeIndex: Int, suffixLength: Int) -> String {
        guard nodeIndex > 0 && nodeIndex < nodes.count else {
            return ""
        }
        var reversed: [UInt32] = []
        var cursor = nodeIndex
        var steps = 0
        while cursor > 0 && cursor < nodes.count && cursor < parentIndices.count && steps <= nodes.count {
            let node = nodes[cursor]
            reversed.append(node.scalar)
            cursor = Int(parentIndices[cursor])
            steps += 1
        }
        let node = nodes[nodeIndex]
        let clampedSuffix = (suffixLength > 0 && node.hasSuffix) ? min(suffixLength, Int(node.suffixCount)) : 0
        var view = String.UnicodeScalarView()
        view.reserveCapacity(reversed.count + clampedSuffix)
        for s in reversed.reversed() {
            if let scalar = Unicode.Scalar(s) {
                view.append(scalar)
            }
        }
        if clampedSuffix > 0 {
            let sStart = Int(node.suffixStart)
            if sStart >= 0 && sStart + clampedSuffix <= suffixArena.count {
                for j in 0..<clampedSuffix {
                    if let scalar = Unicode.Scalar(suffixArena[sStart + j]) {
                        view.append(scalar)
                    }
                }
            }
        }
        return String(view)
    }
}

final class CompiledLexiconCache: @unchecked Sendable {
    static let shared = CompiledLexiconCache()

    private let lock = NSLock()
    private var entries: [(words: [String], lexicon: CompiledLexicon)] = []

    func lexicon(for words: [String]) -> CompiledLexicon {
        if words.count < 10_000 {
            return CompiledLexicon(words: words)
        }
        lock.lock()
        for entry in entries {
            if entry.words.count == words.count && entry.words == words {
                let cached = entry.lexicon
                lock.unlock()
                return cached
            }
        }
        lock.unlock()

        let built = CompiledLexicon(words: words)

        lock.lock()
        if entries.count >= 4 {
            entries.removeFirst()
        }
        entries.append((words: words, lexicon: built))
        lock.unlock()
        return built
    }
}
