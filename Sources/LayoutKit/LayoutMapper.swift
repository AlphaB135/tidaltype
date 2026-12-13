import Foundation

public struct LayoutMapper: Sendable {
    private struct LayoutIndex: Sendable {
        let definition: KeyboardLayoutDefinition
        let scalarToCoordinate: [Unicode.Scalar: KeyCoordinate]
        let coordToScalar: [KeyCoordinate: Unicode.Scalar]
        let scalarToKeyCode: [Unicode.Scalar: (keyCode: UInt16, isShifted: Bool)]
        let keyCodeToSlot: [UInt16: KeySlot]

        init(definition: KeyboardLayoutDefinition) {
            self.definition = definition
            var s2c: [Unicode.Scalar: KeyCoordinate] = [:]
            var c2s: [KeyCoordinate: Unicode.Scalar] = [:]
            var s2kc: [Unicode.Scalar: (keyCode: UInt16, isShifted: Bool)] = [:]
            var kc2slot: [UInt16: KeySlot] = [:]

            // Pass 1: index all unshifted scalars first so duplicate scalars
            // (such as Thai Pattachote U+0E31) deterministically prefer unshifted slots.
            for slot in definition.slots {
                kc2slot[slot.keyCode] = slot
                if let unshifted = slot.unshifted {
                    let coord = slot.unshiftedCoordinate
                    c2s[coord] = unshifted
                    if s2c[unshifted] == nil {
                        s2c[unshifted] = coord
                        s2kc[unshifted] = (slot.keyCode, false)
                    }
                }
            }

            // Pass 2: index shifted scalars without overwriting unshifted mappings.
            for slot in definition.slots {
                if let shifted = slot.shifted {
                    let coord = slot.shiftedCoordinate
                    c2s[coord] = shifted
                    if s2c[shifted] == nil {
                        s2c[shifted] = coord
                        s2kc[shifted] = (slot.keyCode, true)
                    }
                }
            }

            self.scalarToCoordinate = s2c
            self.coordToScalar = c2s
            self.scalarToKeyCode = s2kc
            self.keyCodeToSlot = kc2slot
        }
    }

    private let indices: [KeyboardLayoutID: LayoutIndex]

    public init(definitions: [KeyboardLayoutDefinition] = KeyboardLayoutDefinition.allBuiltIn) {
        var map: [KeyboardLayoutID: LayoutIndex] = [:]
        for definition in definitions {
            map[definition.id] = LayoutIndex(definition: definition)
        }
        self.indices = map
    }

    public func map(
        _ scalar: Unicode.Scalar,
        from source: KeyboardLayoutID,
        to target: KeyboardLayoutID
    ) -> Unicode.Scalar? {
        map(scalar, from: source, to: target, invertAlphaShift: false)
    }

    public func map(
        _ scalar: Unicode.Scalar,
        from source: KeyboardLayoutID,
        to target: KeyboardLayoutID,
        invertAlphaShift: Bool
    ) -> Unicode.Scalar? {
        if scalar == " " {
            return " "
        }
        if source == target && !invertAlphaShift {
            return scalar
        }
        guard let sourceIndex = indices[source], let targetIndex = indices[target] else {
            return source == target ? scalar : nil
        }
        guard let coord = sourceIndex.scalarToCoordinate[scalar] else {
            return nil
        }
        let effectiveCoord: KeyCoordinate
        if invertAlphaShift && Self.isASCIIAlpha(scalar) {
            effectiveCoord = KeyCoordinate(row: coord.row, column: coord.column, isShifted: !coord.isShifted)
        } else {
            effectiveCoord = coord
        }
        return targetIndex.coordToScalar[effectiveCoord]
    }

    public func translateString(
        _ input: String,
        from source: KeyboardLayoutID,
        to target: KeyboardLayoutID
    ) -> String {
        translateString(input, from: source, to: target, invertAlphaShift: false)
    }

    public func translateString(
        _ input: String,
        from source: KeyboardLayoutID,
        to target: KeyboardLayoutID,
        invertAlphaShift: Bool
    ) -> String {
        if source == target && !invertAlphaShift {
            return input
        }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(input.unicodeScalars.count)
        for scalar in input.unicodeScalars {
            scalars.append(map(scalar, from: source, to: target, invertAlphaShift: invertAlphaShift) ?? scalar)
        }
        return String(scalars)
    }

    public func keyPosition(for scalar: Unicode.Scalar, in layout: KeyboardLayoutID) -> KeyCoordinate? {
        guard scalar != " " else { return nil }
        return indices[layout]?.scalarToCoordinate[scalar]
    }

    public func shiftPair(for scalar: Unicode.Scalar, in layout: KeyboardLayoutID) -> Unicode.Scalar? {
        guard let index = indices[layout],
              let coord = index.scalarToCoordinate[scalar] else {
            return nil
        }
        let flipped = KeyCoordinate(row: coord.row, column: coord.column, isShifted: !coord.isShifted)
        return index.coordToScalar[flipped]
    }

    public func unshiftedScalar(for scalar: Unicode.Scalar, in layout: KeyboardLayoutID) -> Unicode.Scalar? {
        guard let index = indices[layout],
              let coord = index.scalarToCoordinate[scalar] else {
            return nil
        }
        return index.coordToScalar[KeyCoordinate(row: coord.row, column: coord.column, isShifted: false)]
    }

    public func shiftedScalar(for scalar: Unicode.Scalar, in layout: KeyboardLayoutID) -> Unicode.Scalar? {
        guard let index = indices[layout],
              let coord = index.scalarToCoordinate[scalar] else {
            return nil
        }
        return index.coordToScalar[KeyCoordinate(row: coord.row, column: coord.column, isShifted: true)]
    }

    public func keyCode(
        for scalar: Unicode.Scalar,
        in layout: KeyboardLayoutID
    ) -> (keyCode: UInt16, isShifted: Bool)? {
        indices[layout]?.scalarToKeyCode[scalar]
    }

    public func scalar(
        forKeyCode keyCode: UInt16,
        isShifted: Bool,
        in layout: KeyboardLayoutID
    ) -> Unicode.Scalar? {
        guard let slot = indices[layout]?.keyCodeToSlot[keyCode] else {
            return nil
        }
        return isShifted ? slot.shifted : slot.unshifted
    }

    public func rowStaggers(for layout: KeyboardLayoutID) -> [Double] {
        indices[layout]?.definition.rowStaggers ?? KeyboardLayoutDefinition.defaultANSIStaggers
    }

    private static func isASCIIAlpha(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }
}
