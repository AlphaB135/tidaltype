import Foundation

public final class UserDictionary: @unchecked Sendable {
    private let lock = NSLock()
    public let fileURL: URL?

    private var wordsOrder: [String] = []
    private var wordsSet: Set<String> = []
    private var stagedWords: [UUID: String] = [:]

    public init(fileURL: URL? = nil) throws {
        self.fileURL = fileURL
        if let fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let normalized = Self.normalize(String(rawLine))
                if !normalized.isEmpty && wordsSet.insert(normalized).inserted {
                    wordsOrder.append(normalized)
                }
            }
        }
    }

    @discardableResult
    public func learnWord(_ word: String) throws -> Bool {
        let normalized = Self.normalize(word)
        guard !normalized.isEmpty else { return false }

        lock.lock()
        defer { lock.unlock() }

        guard !wordsSet.contains(normalized) else {
            return false
        }
        var nextOrder = wordsOrder
        nextOrder.append(normalized)
        try persistLocked(words: nextOrder)
        wordsSet.insert(normalized)
        wordsOrder = nextOrder
        return true
    }

    @discardableResult
    public func learnWords(_ words: [String]) throws -> [String] {
        guard !words.isEmpty else { return [] }

        let normalizedCandidates = words.map(Self.normalize)

        lock.lock()
        defer { lock.unlock() }

        var nextSet = wordsSet
        var added: [String] = []
        added.reserveCapacity(normalizedCandidates.count)

        for normalized in normalizedCandidates {
            guard !normalized.isEmpty else { continue }
            if nextSet.insert(normalized).inserted {
                added.append(normalized)
            }
        }

        guard !added.isEmpty else {
            return []
        }

        var nextOrder = wordsOrder
        nextOrder.append(contentsOf: added)
        try persistLocked(words: nextOrder)
        wordsSet = nextSet
        wordsOrder = nextOrder
        return added
    }

    public func stageLearning(_ word: String) -> UUID {
        let normalized = Self.normalize(word)
        let token = UUID()
        lock.lock()
        if !normalized.isEmpty {
            stagedWords[token] = normalized
        }
        lock.unlock()
        return token
    }

    @discardableResult
    public func commitLearning(_ token: UUID) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let word = stagedWords[token] else {
            return false
        }
        if wordsSet.contains(word) {
            stagedWords.removeValue(forKey: token)
            return false
        }
        var nextOrder = wordsOrder
        nextOrder.append(word)
        try persistLocked(words: nextOrder)
        stagedWords.removeValue(forKey: token)
        wordsSet.insert(word)
        wordsOrder = nextOrder
        return true
    }

    public func discardStagedLearning(_ token: UUID) {
        lock.lock()
        stagedWords.removeValue(forKey: token)
        lock.unlock()
    }

    @discardableResult
    public func unlearnWord(_ word: String) throws -> Bool {
        let normalized = Self.normalize(word)
        guard !normalized.isEmpty else { return false }

        lock.lock()
        defer { lock.unlock() }

        guard wordsSet.contains(normalized) else {
            return false
        }
        let nextOrder = wordsOrder.filter { $0 != normalized }
        try persistLocked(words: nextOrder)
        wordsSet.remove(normalized)
        wordsOrder = nextOrder
        return true
    }

    @discardableResult
    public func unlearnLastWord() throws -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let last = wordsOrder.last else {
            return false
        }
        let nextOrder = Array(wordsOrder.dropLast())
        try persistLocked(words: nextOrder)
        wordsOrder = nextOrder
        wordsSet.remove(last)
        return true
    }

    public func allWords(limit: Int? = nil) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if let limit {
            guard limit > 0 else { return [] }
            return Array(wordsOrder.prefix(limit))
        }
        return wordsOrder
    }

    public func contains(_ word: String) -> Bool {
        let normalized = Self.normalize(word)
        lock.lock()
        defer { lock.unlock() }
        return wordsSet.contains(normalized)
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return wordsOrder.count
    }

    private func persistLocked(words: [String]) throws {
        guard let fileURL else { return }
        let parent = fileURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let body = words.isEmpty ? "" : (words.joined(separator: "\n") + "\n")
        try body.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    private static func normalize(_ word: String) -> String {
        CompiledLexicon.normalizeWord(word)
    }
}
