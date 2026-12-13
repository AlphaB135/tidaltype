import Foundation

public enum Language: String, Codable, Sendable, CaseIterable {
    case english
    case thai
}

public enum KeyboardLayoutID: String, Codable, Sendable, CaseIterable {
    case usQwerty
    case thaiKedmanee
    case thaiPattachote
    case dvorak
}

public enum CorrectionMode: String, Codable, Sendable, CaseIterable {
    case automatic
    case manual
    case disabled
}

public enum DeletionGranularity: String, Codable, Equatable, Sendable {
    case unicodeScalar
    case graphemeCluster
}

public struct KeyCoordinate: Codable, Hashable, Sendable {
    public let row: Int
    public let column: Int
    public let isShifted: Bool

    public init(row: Int, column: Int, isShifted: Bool = false) {
        self.row = row
        self.column = column
        self.isShifted = isShifted
    }
}

public struct KeyboardDistanceCosts: Codable, Equatable, Sendable {
    public var substitution: Double
    public var adjacentRow: Double
    public var adjacentColumn: Double
    public var shifted: Double

    public init(
        substitution: Double = 1.0,
        adjacentRow: Double = 0.7,
        adjacentColumn: Double = 0.5,
        shifted: Double = 0.3
    ) {
        self.substitution = substitution
        self.adjacentRow = adjacentRow
        self.adjacentColumn = adjacentColumn
        self.shifted = shifted
    }
}

public protocol CharacterDistanceProviding: Sendable {
    func distance(from a: Unicode.Scalar, to b: Unicode.Scalar) -> Double
}

public protocol TextInjecting: Sendable {
    func replaceWord(backspaceCount: Int, text: String) throws
    func typeDiff(backspaceCount: Int, appendText: String) throws
    func pasteText(_ text: String) throws
}
