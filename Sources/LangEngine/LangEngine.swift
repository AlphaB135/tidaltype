import Foundation
import LayoutKit

public typealias KeyboardDistanceCosts = LayoutKit.KeyboardDistanceCosts

public struct EngineConfig: Codable, Equatable, Sendable {
    public var addDistance: Double
    public var deleteDistance: Double
    public var epsilon: Double
    public var quota: Double
    public var maxDepth: Int
    public var maxInsertDelete: Int
    public var suggestionSize: Int
    public var thresholdMin: Double
    public var thresholdMax: Double
    public var distanceCosts: KeyboardDistanceCosts

    public init(
        addDistance: Double = 1.0,
        deleteDistance: Double = 1.0,
        epsilon: Double = 1e-6,
        quota: Double = 0.12,
        maxDepth: Int = 3,
        maxInsertDelete: Int = 3,
        suggestionSize: Int = 1,
        thresholdMin: Double = 0.12,
        thresholdMax: Double = 0.0,
        distanceCosts: KeyboardDistanceCosts = .init()
    ) {
        self.addDistance = addDistance
        self.deleteDistance = deleteDistance
        self.epsilon = epsilon
        self.quota = quota
        self.maxDepth = maxDepth
        self.maxInsertDelete = maxInsertDelete
        self.suggestionSize = suggestionSize
        self.thresholdMin = thresholdMin
        self.thresholdMax = thresholdMax
        self.distanceCosts = distanceCosts
    }
}

public enum CorrectionDecision: Equatable, Sendable {
    case none
    case switchAndReplace(target: Language, original: String, replacement: String)
}

public struct WordlistLoader: Sendable {
    public static let wordlistsDirEnvKey = "TIDALTYPE_WORDLISTS_DIR"

    public static func defaultWordlistsDirectory() -> URL? {
        if let override = ProcessInfo.processInfo.environment[wordlistsDirEnvKey],
           !override.isEmpty {
            let overrideURL = URL(fileURLWithPath: override, isDirectory: true)
            if FileManager.default.fileExists(atPath: overrideURL.path) {
                return overrideURL
            }
        }
        if let bundleDir = Bundle.main.resourceURL?.appendingPathComponent("Wordlists", isDirectory: true),
           FileManager.default.fileExists(atPath: bundleDir.path) {
            return bundleDir
        }
        let repoRelative = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Wordlists", isDirectory: true)
        if FileManager.default.fileExists(atPath: repoRelative.path) {
            return repoRelative
        }
        let cwdRelative = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/Wordlists", isDirectory: true)
        return FileManager.default.fileExists(atPath: cwdRelative.path) ? cwdRelative : nil
    }

    public static func loadLines(from url: URL) throws -> [String] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    public static func loadDefaultThaiWords() throws -> [String] {
        guard let dir = defaultWordlistsDirectory() else { return [] }
        return try loadLines(from: dir.appendingPathComponent("words_th.txt"))
    }

    public static func loadDefaultEnglishWords() throws -> [String] {
        guard let dir = defaultWordlistsDirectory() else { return [] }
        return try loadLines(from: dir.appendingPathComponent("words_en.txt"))
    }

    public static func loadDefaultEnglishPrefixes() throws -> Set<String> {
        guard let dir = defaultWordlistsDirectory() else { return [] }
        let url = dir.appendingPathComponent("prefix.en.txt")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return Set(try loadLines(from: url).map { $0.lowercased() })
    }
}
