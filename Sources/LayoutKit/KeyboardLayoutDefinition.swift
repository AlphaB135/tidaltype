import Foundation

public struct KeySlot: Codable, Hashable, Sendable {
    public let row: Int
    public let column: Int
    public let keyCode: UInt16
    public let unshiftedValue: UInt32?
    public let shiftedValue: UInt32?

    public init(
        row: Int,
        column: Int,
        keyCode: UInt16,
        unshifted: Unicode.Scalar?,
        shifted: Unicode.Scalar?
    ) {
        self.row = row
        self.column = column
        self.keyCode = keyCode
        self.unshiftedValue = unshifted?.value
        self.shiftedValue = shifted?.value
    }

    public init(
        row: Int,
        column: Int,
        keyCode: UInt16,
        unshiftedValue: UInt32?,
        shiftedValue: UInt32?
    ) {
        self.row = row
        self.column = column
        self.keyCode = keyCode
        self.unshiftedValue = unshiftedValue
        self.shiftedValue = shiftedValue
    }

    public var unshifted: Unicode.Scalar? {
        unshiftedValue.flatMap(Unicode.Scalar.init)
    }

    public var shifted: Unicode.Scalar? {
        shiftedValue.flatMap(Unicode.Scalar.init)
    }

    public var unshiftedCoordinate: KeyCoordinate {
        KeyCoordinate(row: row, column: column, isShifted: false)
    }

    public var shiftedCoordinate: KeyCoordinate {
        KeyCoordinate(row: row, column: column, isShifted: true)
    }
}

public struct KeyboardLayoutDefinition: Codable, Hashable, Sendable {
    public static let defaultANSIStaggers: [Double] = [0.0, 1.5, 1.75, 2.25]

    public let id: KeyboardLayoutID
    public let language: Language
    public let hasAlphabeticCase: Bool
    public let rowStaggers: [Double]
    public let slots: [KeySlot]

    public init(
        id: KeyboardLayoutID,
        language: Language,
        hasAlphabeticCase: Bool,
        rowStaggers: [Double] = KeyboardLayoutDefinition.defaultANSIStaggers,
        slots: [KeySlot]
    ) {
        self.id = id
        self.language = language
        self.hasAlphabeticCase = hasAlphabeticCase
        self.rowStaggers = rowStaggers
        self.slots = slots
    }

    public static let allBuiltIn: [KeyboardLayoutDefinition] = [
        .usQwerty,
        .thaiKedmanee,
        .thaiPattachote,
        .dvorak,
    ]

    public static func builtIn(_ id: KeyboardLayoutID) -> KeyboardLayoutDefinition {
        switch id {
        case .usQwerty:
            return .usQwerty
        case .thaiKedmanee:
            return .thaiKedmanee
        case .thaiPattachote:
            return .thaiPattachote
        case .dvorak:
            return .dvorak
        }
    }

    private static func slot(
        _ row: Int,
        _ col: Int,
        _ keyCode: UInt16,
        _ unshifted: Unicode.Scalar?,
        _ shifted: Unicode.Scalar?
    ) -> KeySlot {
        KeySlot(row: row, column: col, keyCode: keyCode, unshifted: unshifted, shifted: shifted)
    }

    public static let usQwerty = KeyboardLayoutDefinition(
        id: .usQwerty,
        language: .english,
        hasAlphabeticCase: true,
        slots: [
            // Row 0: Number row
            slot(0, 0, 50, "`", "~"),
            slot(0, 1, 18, "1", "!"),
            slot(0, 2, 19, "2", "@"),
            slot(0, 3, 20, "3", "#"),
            slot(0, 4, 21, "4", "$"),
            slot(0, 5, 23, "5", "%"),
            slot(0, 6, 22, "6", "^"),
            slot(0, 7, 26, "7", "&"),
            slot(0, 8, 28, "8", "*"),
            slot(0, 9, 25, "9", "("),
            slot(0, 10, 29, "0", ")"),
            slot(0, 11, 27, "-", "_"),
            slot(0, 12, 24, "=", "+"),

            // Row 1: Top alpha row
            slot(1, 0, 12, "q", "Q"),
            slot(1, 1, 13, "w", "W"),
            slot(1, 2, 14, "e", "E"),
            slot(1, 3, 15, "r", "R"),
            slot(1, 4, 17, "t", "T"),
            slot(1, 5, 16, "y", "Y"),
            slot(1, 6, 32, "u", "U"),
            slot(1, 7, 34, "i", "I"),
            slot(1, 8, 31, "o", "O"),
            slot(1, 9, 35, "p", "P"),
            slot(1, 10, 33, "[", "{"),
            slot(1, 11, 30, "]", "}"),
            slot(1, 12, 42, "\\", "|"),

            // Row 2: Home row
            slot(2, 0, 0, "a", "A"),
            slot(2, 1, 1, "s", "S"),
            slot(2, 2, 2, "d", "D"),
            slot(2, 3, 3, "f", "F"),
            slot(2, 4, 5, "g", "G"),
            slot(2, 5, 4, "h", "H"),
            slot(2, 6, 38, "j", "J"),
            slot(2, 7, 40, "k", "K"),
            slot(2, 8, 37, "l", "L"),
            slot(2, 9, 41, ";", ":"),
            slot(2, 10, 39, "'", "\""),

            // Row 3: Bottom row
            slot(3, 0, 6, "z", "Z"),
            slot(3, 1, 7, "x", "X"),
            slot(3, 2, 8, "c", "C"),
            slot(3, 3, 9, "v", "V"),
            slot(3, 4, 11, "b", "B"),
            slot(3, 5, 45, "n", "N"),
            slot(3, 6, 46, "m", "M"),
            slot(3, 7, 43, ",", "<"),
            slot(3, 8, 47, ".", ">"),
            slot(3, 9, 44, "/", "?"),
        ]
    )

    public static let thaiKedmanee = KeyboardLayoutDefinition(
        id: .thaiKedmanee,
        language: .thai,
        hasAlphabeticCase: false,
        slots: [
            // Row 0: Number row
            slot(0, 0, 50, "-", "%"),
            slot(0, 1, 18, "\u{0E45}", "+"),
            slot(0, 2, 19, "/", "\u{0E51}"),
            slot(0, 3, 20, "_", "\u{0E52}"),
            slot(0, 4, 21, "\u{0E20}", "\u{0E53}"),
            slot(0, 5, 23, "\u{0E16}", "\u{0E54}"),
            slot(0, 6, 22, "\u{0E38}", "\u{0E39}"),
            slot(0, 7, 26, "\u{0E36}", "\u{0E3F}"),
            slot(0, 8, 28, "\u{0E04}", "\u{0E55}"),
            slot(0, 9, 25, "\u{0E15}", "\u{0E56}"),
            slot(0, 10, 29, "\u{0E08}", "\u{0E57}"),
            slot(0, 11, 27, "\u{0E02}", "\u{0E58}"),
            slot(0, 12, 24, "\u{0E0A}", "\u{0E59}"),

            // Row 1: Top row
            slot(1, 0, 12, "\u{0E46}", "\u{0E50}"),
            slot(1, 1, 13, "\u{0E44}", "\""),
            slot(1, 2, 14, "\u{0E33}", "\u{0E0E}"),
            slot(1, 3, 15, "\u{0E1E}", "\u{0E11}"),
            slot(1, 4, 17, "\u{0E30}", "\u{0E18}"),
            slot(1, 5, 16, "\u{0E31}", "\u{0E4D}"),
            slot(1, 6, 32, "\u{0E35}", "\u{0E4A}"),
            slot(1, 7, 34, "\u{0E23}", "\u{0E13}"),
            slot(1, 8, 31, "\u{0E19}", "\u{0E2F}"),
            slot(1, 9, 35, "\u{0E22}", "\u{0E0D}"),
            slot(1, 10, 33, "\u{0E1A}", "\u{0E10}"),
            slot(1, 11, 30, "\u{0E25}", ","),
            slot(1, 12, 42, "\u{0E03}", "\u{0E05}"),

            // Row 2: Home row
            slot(2, 0, 0, "\u{0E1F}", "\u{0E24}"),
            slot(2, 1, 1, "\u{0E2B}", "\u{0E06}"),
            slot(2, 2, 2, "\u{0E01}", "\u{0E0F}"),
            slot(2, 3, 3, "\u{0E14}", "\u{0E42}"),
            slot(2, 4, 5, "\u{0E40}", "\u{0E0C}"),
            slot(2, 5, 4, "\u{0E49}", "\u{0E47}"),
            slot(2, 6, 38, "\u{0E48}", "\u{0E4B}"),
            slot(2, 7, 40, "\u{0E32}", "\u{0E29}"),
            slot(2, 8, 37, "\u{0E2A}", "\u{0E28}"),
            slot(2, 9, 41, "\u{0E27}", "\u{0E0B}"),
            slot(2, 10, 39, "\u{0E07}", "."),

            // Row 3: Bottom row
            slot(3, 0, 6, "\u{0E1C}", "("),
            slot(3, 1, 7, "\u{0E1B}", ")"),
            slot(3, 2, 8, "\u{0E41}", "\u{0E09}"),
            slot(3, 3, 9, "\u{0E2D}", "\u{0E2E}"),
            slot(3, 4, 11, "\u{0E34}", "\u{0E3A}"),
            slot(3, 5, 45, "\u{0E37}", "\u{0E4C}"),
            slot(3, 6, 46, "\u{0E17}", "?"),
            slot(3, 7, 43, "\u{0E21}", "\u{0E12}"),
            slot(3, 8, 47, "\u{0E43}", "\u{0E2C}"),
            slot(3, 9, 44, "\u{0E1D}", "\u{0E26}"),
        ]
    )

    public static let thaiPattachote = KeyboardLayoutDefinition(
        id: .thaiPattachote,
        language: .thai,
        hasAlphabeticCase: false,
        slots: [
            // Row 0: Number row
            slot(0, 0, 50, "\u{0E3F}", nil),
            slot(0, 1, 18, nil, nil),
            slot(0, 2, 19, "\u{0E52}", "\""),
            slot(0, 3, 20, "\u{0E53}", "/"),
            slot(0, 4, 21, "\u{0E54}", ","),
            slot(0, 5, 23, "\u{0E55}", "?"),
            slot(0, 6, 22, "\u{0E39}", "\u{0E38}"),
            slot(0, 7, 26, "\u{0E57}", "_"),
            slot(0, 8, 28, "\u{0E58}", "."),
            slot(0, 9, 25, "\u{0E59}", "("),
            slot(0, 10, 29, "\u{0E50}", ")"),
            slot(0, 11, 27, "\u{0E51}", "-"),
            slot(0, 12, 24, "\u{0E56}", "%"),

            // Row 1: Top row
            slot(1, 0, 12, "\u{0E47}", "\u{0E4A}"),
            slot(1, 1, 13, "\u{0E15}", "\u{0E24}"),
            slot(1, 2, 14, "\u{0E22}", "\u{0E46}"),
            slot(1, 3, 15, "\u{0E2D}", "\u{0E0D}"),
            slot(1, 4, 17, "\u{0E23}", "\u{0E29}"),
            slot(1, 5, 16, "\u{0E48}", "\u{0E36}"),
            slot(1, 6, 32, "\u{0E14}", "\u{0E1D}"),
            slot(1, 7, 34, "\u{0E21}", "\u{0E0B}"),
            slot(1, 8, 31, "\u{0E27}", "\u{0E16}"),
            slot(1, 9, 35, "\u{0E41}", "\u{0E12}"),
            slot(1, 10, 33, "\u{0E43}", "\u{0E2F}"),
            slot(1, 11, 30, "\u{0E0C}", "\u{0E26}"),
            slot(1, 12, 42, "\u{0E03}", "\u{0E05}"),

            // Row 2: Home row
            slot(2, 0, 0, "\u{0E49}", "\u{0E4B}"),
            slot(2, 1, 1, "\u{0E17}", "\u{0E18}"),
            slot(2, 2, 2, "\u{0E07}", "\u{0E33}"),
            slot(2, 3, 3, "\u{0E01}", "\u{0E13}"),
            slot(2, 4, 5, "\u{0E31}", "\u{0E4C}"),
            slot(2, 5, 4, "\u{0E35}", "\u{0E37}"),
            slot(2, 6, 38, "\u{0E32}", "\u{0E1C}"),
            slot(2, 7, 40, "\u{0E19}", "\u{0E0A}"),
            slot(2, 8, 37, "\u{0E40}", "\u{0E42}"),
            slot(2, 9, 41, "\u{0E44}", "\u{0E06}"),
            slot(2, 10, 39, "\u{0E02}", "\u{0E11}"),

            // Row 3: Bottom row
            slot(3, 0, 6, "\u{0E1A}", "\u{0E0E}"),
            slot(3, 1, 7, "\u{0E1B}", "\u{0E0F}"),
            slot(3, 2, 8, "\u{0E25}", "\u{0E10}"),
            slot(3, 3, 9, "\u{0E2B}", "\u{0E20}"),
            slot(3, 4, 11, "\u{0E34}", "\u{0E31}"),
            slot(3, 5, 45, "\u{0E04}", "\u{0E28}"),
            slot(3, 6, 46, "\u{0E2A}", "\u{0E2E}"),
            slot(3, 7, 43, "\u{0E30}", "\u{0E1F}"),
            slot(3, 8, 47, "\u{0E08}", "\u{0E09}"),
            slot(3, 9, 44, "\u{0E1E}", "\u{0E2C}"),
        ]
    )

    public static let dvorak = KeyboardLayoutDefinition(
        id: .dvorak,
        language: .english,
        hasAlphabeticCase: true,
        slots: [
            // Row 0: Number row
            slot(0, 0, 50, "`", "~"),
            slot(0, 1, 18, "1", "!"),
            slot(0, 2, 19, "2", "@"),
            slot(0, 3, 20, "3", "#"),
            slot(0, 4, 21, "4", "$"),
            slot(0, 5, 23, "5", "%"),
            slot(0, 6, 22, "6", "^"),
            slot(0, 7, 26, "7", "&"),
            slot(0, 8, 28, "8", "*"),
            slot(0, 9, 25, "9", "("),
            slot(0, 10, 29, "0", ")"),
            slot(0, 11, 27, "[", "{"),
            slot(0, 12, 24, "]", "}"),

            // Row 1: Top row
            slot(1, 0, 12, "'", "\""),
            slot(1, 1, 13, ",", "<"),
            slot(1, 2, 14, ".", ">"),
            slot(1, 3, 15, "p", "P"),
            slot(1, 4, 17, "y", "Y"),
            slot(1, 5, 16, "f", "F"),
            slot(1, 6, 32, "g", "G"),
            slot(1, 7, 34, "c", "C"),
            slot(1, 8, 31, "r", "R"),
            slot(1, 9, 35, "l", "L"),
            slot(1, 10, 33, "/", "?"),
            slot(1, 11, 30, "=", "+"),
            slot(1, 12, 42, "\\", "|"),

            // Row 2: Home row
            slot(2, 0, 0, "a", "A"),
            slot(2, 1, 1, "o", "O"),
            slot(2, 2, 2, "e", "E"),
            slot(2, 3, 3, "u", "U"),
            slot(2, 4, 5, "i", "I"),
            slot(2, 5, 4, "d", "D"),
            slot(2, 6, 38, "h", "H"),
            slot(2, 7, 40, "t", "T"),
            slot(2, 8, 37, "n", "N"),
            slot(2, 9, 41, "s", "S"),
            slot(2, 10, 39, "-", "_"),

            // Row 3: Bottom row
            slot(3, 0, 6, ";", ":"),
            slot(3, 1, 7, "q", "Q"),
            slot(3, 2, 8, "j", "J"),
            slot(3, 3, 9, "k", "K"),
            slot(3, 4, 11, "x", "X"),
            slot(3, 5, 45, "b", "B"),
            slot(3, 6, 46, "m", "M"),
            slot(3, 7, 43, "w", "W"),
            slot(3, 8, 47, "v", "V"),
            slot(3, 9, 44, "z", "Z"),
        ]
    )
}
