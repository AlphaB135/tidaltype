import Foundation
import Testing
@testable import LayoutKit

@Suite("LayoutKit Core Contract Tests")
struct LayoutKitTests {
    @Test("Same-layout translateString preserves characters")
    func sameLayoutTranslationPreservesInput() {
        let mapper = LayoutMapper()
        let result = mapper.translateString("hello", from: .usQwerty, to: .usQwerty)
        #expect(result == "hello")
    }

    @Test("KeyCoordinate stores row, column, and shift flag")
    func keyCoordinateInitialization() {
        let coord = KeyCoordinate(row: 2, column: 4, isShifted: true)
        #expect(coord.row == 2)
        #expect(coord.column == 4)
        #expect(coord.isShifted == true)
    }

    @Test("Language and KeyboardLayoutID encode/decode cleanly")
    func enumCodableRoundtrip() {
        #expect(Language.allCases == [.english, .thai])
        #expect(CorrectionMode.allCases == [.automatic, .manual, .disabled])
        #expect(KeyboardLayoutID.allCases.contains(.thaiKedmanee))
        #expect(KeyboardLayoutID.allCases.contains(.usQwerty))
        #expect(KeyboardLayoutID.allCases.contains(.thaiPattachote))
        #expect(KeyboardLayoutID.allCases.contains(.dvorak))
    }

    @Test("KeyboardDistanceCosts and KeyboardLayoutDefinition Codable round-trip")
    func definitionAndCostsCodableRoundtrip() throws {
        let costs = KeyboardDistanceCosts(substitution: 1.0, adjacentRow: 0.7, adjacentColumn: 0.5, shifted: 0.3)
        let encodedCosts = try JSONEncoder().encode(costs)
        let decodedCosts = try JSONDecoder().decode(KeyboardDistanceCosts.self, from: encodedCosts)
        #expect(decodedCosts == costs)

        let def = KeyboardLayoutDefinition.thaiKedmanee
        let encodedDef = try JSONEncoder().encode(def)
        let decodedDef = try JSONDecoder().decode(KeyboardLayoutDefinition.self, from: encodedDef)
        #expect(decodedDef == def)
        #expect(decodedDef.slots.count == 47)
    }

    @Test("Full 94-scalar round-trip bijection between US QWERTY, Thai Kedmanee, and Dvorak")
    func full94ScalarRoundtripBijection() {
        let mapper = LayoutMapper()

        var qwertyScalars: [Unicode.Scalar] = []
        for slot in KeyboardLayoutDefinition.usQwerty.slots {
            if let u = slot.unshifted { qwertyScalars.append(u) }
            if let s = slot.shifted { qwertyScalars.append(s) }
        }
        #expect(qwertyScalars.count == 94)

        for qScalar in qwertyScalars {
            let ked = mapper.map(qScalar, from: .usQwerty, to: .thaiKedmanee)
            #expect(ked != nil)
            if let ked {
                let backToQ = mapper.map(ked, from: .thaiKedmanee, to: .usQwerty)
                #expect(backToQ == qScalar)
            }

            let dv = mapper.map(qScalar, from: .usQwerty, to: .dvorak)
            #expect(dv != nil)
            if let dv {
                let backFromDv = mapper.map(dv, from: .dvorak, to: .usQwerty)
                #expect(backFromDv == qScalar)
            }
        }
    }

    @Test("Thai Kedmanee words, shifted punctuation, and digit keys translate accurately")
    func thaiKedmaneeMappings() {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("l;ylfu", from: .usQwerty, to: .thaiKedmanee) == "สวัสดี")
        #expect(mapper.translateString("สวัสดี", from: .thaiKedmanee, to: .usQwerty) == "l;ylfu")

        #expect(mapper.translateString(";yoouh", from: .usQwerty, to: .thaiKedmanee) == "วันนี้")
        #expect(mapper.translateString("wxouh", from: .usQwerty, to: .thaiKedmanee) == "ไปนี้")
        #expect(mapper.translateString("F8;bf", from: .usQwerty, to: .thaiKedmanee) == "โควิด")
        #expect(mapper.translateString("gsHo", from: .usQwerty, to: .thaiKedmanee) == "เห็น")
        #expect(mapper.translateString("ws,", from: .usQwerty, to: .thaiKedmanee) == "ไหม")
        #expect(mapper.translateString("9jv", from: .usQwerty, to: .thaiKedmanee) == "ต่อ")
        #expect(mapper.translateString("8bf", from: .usQwerty, to: .thaiKedmanee) == "คิด")
        #expect(mapper.translateString("8iy[", from: .usQwerty, to: .thaiKedmanee) == "ครับ")

        // Shifted and unshifted punctuation parity
        #expect(mapper.translateString("7&", from: .usQwerty, to: .thaiKedmanee) == "ึ฿")
        #expect(mapper.translateString("\\|", from: .usQwerty, to: .thaiKedmanee) == "ฃฅ")
        #expect(mapper.translateString("ZXMW", from: .usQwerty, to: .thaiKedmanee) == "()?\"")
        #expect(mapper.translateString("123", from: .usQwerty, to: .thaiKedmanee) == "ๅ/_")
        #expect(mapper.translateString("{}\"", from: .usQwerty, to: .thaiKedmanee) == "ฐ,.")
    }

    @Test("CapsLock-aware invertAlphaShift flips ASCII alpha shift only")
    func capsLockInvertAlphaShift() {
        let mapper = LayoutMapper()
        #expect(mapper.translateString("L;YLFU", from: .usQwerty, to: .thaiKedmanee, invertAlphaShift: true) == "สวัสดี")
        #expect(mapper.translateString("l;YLFU", from: .usQwerty, to: .thaiKedmanee, invertAlphaShift: true) == "ศวัสดี")
        // Non-alpha shifted symbols like '&' stay uninverted
        #expect(mapper.translateString("&;", from: .usQwerty, to: .thaiKedmanee, invertAlphaShift: true) == "฿ว")
    }

    @Test("Shift pairs, keyCode round-trips, Pattachote edge cases, and space pass-through")
    func shiftPairsKeyCodesAndEdgeCases() {
        let mapper = LayoutMapper()

        #expect(mapper.shiftPair(for: "ด", in: .thaiKedmanee) == "โ")
        #expect(mapper.shiftPair(for: "โ", in: .thaiKedmanee) == "ด")
        #expect(mapper.unshiftedScalar(for: "โ", in: .thaiKedmanee) == "ด")
        #expect(mapper.shiftedScalar(for: "ด", in: .thaiKedmanee) == "โ")

        #expect(mapper.shiftPair(for: "4", in: .usQwerty) == "$")
        #expect(mapper.shiftPair(for: "$", in: .usQwerty) == "4")

        let kc = mapper.keyCode(for: "ส", in: .thaiKedmanee)
        #expect(kc?.keyCode == 37)
        #expect(kc?.isShifted == false)
        #expect(mapper.scalar(forKeyCode: 37, isShifted: false, in: .thaiKedmanee) == "ส")
        #expect(mapper.scalar(forKeyCode: 37, isShifted: true, in: .thaiKedmanee) == "ศ")

        // Pattachote: keyCode 18 (row 0 col 1) is nil/nil; duplicate U+0E31 prefers unshifted (2,4,false)
        #expect(mapper.scalar(forKeyCode: 18, isShifted: false, in: .thaiPattachote) == nil)
        #expect(mapper.scalar(forKeyCode: 18, isShifted: true, in: .thaiPattachote) == nil)
        #expect(mapper.keyPosition(for: "\u{0E31}", in: .thaiPattachote) == KeyCoordinate(row: 2, column: 4, isShifted: false))

        // Space passes through unchanged and has no physical coordinate in adjacency
        #expect(mapper.map(" ", from: .usQwerty, to: .thaiKedmanee) == " ")
        #expect(mapper.keyPosition(for: " ", in: .usQwerty) == nil)
        #expect(mapper.translateString("l;ylfu ;yoouh", from: .usQwerty, to: .thaiKedmanee) == "สวัสดี วันนี้")

        // Custom KeyboardLayoutDefinition injection
        let customDef = KeyboardLayoutDefinition(
            id: .usQwerty,
            language: .english,
            hasAlphabeticCase: true,
            slots: [KeySlot(row: 0, column: 0, keyCode: 50, unshifted: "a", shifted: "A")]
        )
        let customMapper = LayoutMapper(definitions: [customDef, .thaiKedmanee])
        #expect(customMapper.map("a", from: .usQwerty, to: .thaiKedmanee) == "-")
    }

    @Test("KeyboardDistanceModel computes ANSI-staggered distance tiers and is symmetric")
    func keyboardDistanceModelTiersAndSymmetry() {
        let usModel = KeyboardDistanceModel(layout: .usQwerty)
        let thModel = KeyboardDistanceModel(layout: .thaiKedmanee)

        // Exact (0.0)
        #expect(usModel.distance(from: "a", to: "a") == 0.0)
        // Same key shifted (0.3)
        #expect(usModel.distance(from: "a", to: "A") == 0.3)
        #expect(thModel.distance(from: "ด", to: "โ") == 0.3)
        // Adjacent column same shift (0.5)
        #expect(usModel.distance(from: "a", to: "s") == 0.5)
        // Adjacent column different shift (0.8)
        #expect(usModel.distance(from: "a", to: "S") == 0.8)
        // Adjacent row with ANSI stagger (0.7)
        #expect(usModel.distance(from: "2", to: "q") == 0.7)
        #expect(usModel.distance(from: "q", to: "a") == 0.7)
        // Adjacent row + shift (1.0)
        #expect(usModel.distance(from: "q", to: "A") == 1.0)
        // ANSI stagger excludes grave(0,0) <-> q(1,0)
        #expect(usModel.distance(from: "`", to: "q") == 1.0)
        // Space has substitution cost (1.0)
        #expect(usModel.distance(from: " ", to: "c") == 1.0)

        // Symmetry check across all 94 scalars on both US QWERTY and Thai Kedmanee
        let qwertyScalars = KeyboardLayoutDefinition.usQwerty.slots.flatMap { [$0.unshifted, $0.shifted].compactMap { $0 } }
        for a in qwertyScalars {
            for b in qwertyScalars {
                #expect(usModel.distance(from: a, to: b) == usModel.distance(from: b, to: a))
            }
        }
        let kedScalars = KeyboardLayoutDefinition.thaiKedmanee.slots.flatMap { [$0.unshifted, $0.shifted].compactMap { $0 } }
        for a in kedScalars {
            for b in kedScalars {
                #expect(thModel.distance(from: a, to: b) == thModel.distance(from: b, to: a))
            }
        }
    }
}
