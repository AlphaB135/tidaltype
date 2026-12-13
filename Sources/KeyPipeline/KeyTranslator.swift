import Carbon
import Foundation
import LayoutKit

public struct KeyboardLayoutSnapshot: Equatable, Sendable {
    public let layoutID: KeyboardLayoutID
    public let language: Language
    public let keyboardType: UInt32
    public let unicodeLayoutData: Data?

    public init(
        layoutID: KeyboardLayoutID,
        language: Language,
        keyboardType: UInt32 = 40,
        unicodeLayoutData: Data? = nil
    ) {
        self.layoutID = layoutID
        self.language = language
        self.keyboardType = keyboardType
        self.unicodeLayoutData = unicodeLayoutData
    }
}

public struct TranslatedKey: Equatable, Sendable {
    public let rawScalar: Unicode.Scalar
    public let thaiScalar: Unicode.Scalar
    public let englishScalar: Unicode.Scalar

    public init(
        rawScalar: Unicode.Scalar,
        thaiScalar: Unicode.Scalar,
        englishScalar: Unicode.Scalar
    ) {
        self.rawScalar = rawScalar
        self.thaiScalar = thaiScalar
        self.englishScalar = englishScalar
    }
}

public protocol KeyTranslating: Sendable {
    func updateLayoutSnapshot(_ snapshot: KeyboardLayoutSnapshot)
    func currentSnapshot() -> KeyboardLayoutSnapshot
    func translate(keyCode: UInt16, modifiers: KeyModifiers, currentLanguage: Language) -> TranslatedKey?
    func updatePreferredLayouts(thai: KeyboardLayoutID?, english: KeyboardLayoutID?)
    func preferredLayouts() -> (thai: KeyboardLayoutID, english: KeyboardLayoutID)
}

public extension KeyTranslating {
    func updatePreferredLayouts(thai: KeyboardLayoutID?, english: KeyboardLayoutID?) {}

    func preferredLayouts() -> (thai: KeyboardLayoutID, english: KeyboardLayoutID) {
        switch currentSnapshot().layoutID {
        case .dvorak:
            return (.thaiKedmanee, .dvorak)
        case .thaiPattachote:
            return (.thaiPattachote, .usQwerty)
        case .usQwerty, .thaiKedmanee:
            return (.thaiKedmanee, .usQwerty)
        }
    }
}

public final class UCKeyTranslator: KeyTranslating, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: KeyboardLayoutSnapshot
    private var preferredThaiLayout: KeyboardLayoutID
    private var preferredEnglishLayout: KeyboardLayoutID
    private let mapper: LayoutMapper

    public init(
        initialSnapshot: KeyboardLayoutSnapshot = KeyboardLayoutSnapshot(
            layoutID: .usQwerty,
            language: .english,
            keyboardType: UInt32(LMGetKbdType()),
            unicodeLayoutData: nil
        ),
        mapper: LayoutMapper = LayoutMapper()
    ) {
        self.snapshot = initialSnapshot
        self.preferredThaiLayout = (initialSnapshot.layoutID == .thaiPattachote) ? .thaiPattachote : .thaiKedmanee
        self.preferredEnglishLayout = (initialSnapshot.layoutID == .dvorak) ? .dvorak : .usQwerty
        self.mapper = mapper
    }

    public func updateLayoutSnapshot(_ snapshot: KeyboardLayoutSnapshot) {
        lock.lock()
        self.snapshot = snapshot
        switch snapshot.layoutID {
        case .thaiKedmanee, .thaiPattachote:
            self.preferredThaiLayout = snapshot.layoutID
        case .usQwerty, .dvorak:
            self.preferredEnglishLayout = snapshot.layoutID
        }
        lock.unlock()
    }

    public func updatePreferredLayouts(thai: KeyboardLayoutID?, english: KeyboardLayoutID?) {
        lock.lock()
        if let thai, thai == .thaiKedmanee || thai == .thaiPattachote {
            self.preferredThaiLayout = thai
        }
        if let english, english == .usQwerty || english == .dvorak {
            self.preferredEnglishLayout = english
        }
        lock.unlock()
    }

    public func preferredLayouts() -> (thai: KeyboardLayoutID, english: KeyboardLayoutID) {
        lock.lock()
        defer { lock.unlock() }
        return (thai: preferredThaiLayout, english: preferredEnglishLayout)
    }

    public func currentSnapshot() -> KeyboardLayoutSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    public func translate(
        keyCode: UInt16,
        modifiers: KeyModifiers,
        currentLanguage: Language
    ) -> TranslatedKey? {
        lock.lock()
        let activeSnapshot = snapshot
        let thaiLayout = preferredThaiLayout
        let englishLayout = preferredEnglishLayout
        lock.unlock()

        let isShifted = modifiers.contains(.shift)
        let capsLockEnabled = modifiers.contains(.alphaShift)

        let activeLayout: KeyboardLayoutID = (currentLanguage == .thai) ? thaiLayout : englishLayout

        let rawScalar: Unicode.Scalar?
        if let layoutData = activeSnapshot.unicodeLayoutData,
           !layoutData.isEmpty,
           activeSnapshot.language == currentLanguage,
           let ucScalar = Self.ucKeyTranslateScalar(
               keyCode: keyCode,
               isShifted: isShifted,
               capsLockEnabled: capsLockEnabled,
               keyboardType: activeSnapshot.keyboardType,
               layoutData: layoutData
           ) {
            rawScalar = ucScalar
        } else {
            rawScalar = fallbackScalar(
                keyCode: keyCode,
                isShifted: isShifted,
                capsLockEnabled: capsLockEnabled,
                layout: activeLayout
            )
        }

        guard let raw = rawScalar else {
            return nil
        }

        switch currentLanguage {
        case .english:
            let thai = mapper.map(
                raw,
                from: englishLayout,
                to: thaiLayout,
                invertAlphaShift: capsLockEnabled
            ) ?? raw
            return TranslatedKey(rawScalar: raw, thaiScalar: thai, englishScalar: raw)

        case .thai:
            if capsLockEnabled
                && (Self.isASCIIAlpha(raw)
                    || (activeSnapshot.unicodeLayoutData != nil && activeSnapshot.language == .thai && raw.value < 0x80)) {
                return TranslatedKey(rawScalar: raw, thaiScalar: raw, englishScalar: raw)
            }
            let english = mapper.scalar(
                forKeyCode: keyCode,
                isShifted: isShifted,
                in: englishLayout
            ) ?? mapper.map(raw, from: thaiLayout, to: englishLayout) ?? raw
            return TranslatedKey(rawScalar: raw, thaiScalar: raw, englishScalar: english)
        }
    }

    private func fallbackScalar(
        keyCode: UInt16,
        isShifted: Bool,
        capsLockEnabled: Bool,
        layout: KeyboardLayoutID
    ) -> Unicode.Scalar? {
        guard let base = mapper.scalar(forKeyCode: keyCode, isShifted: isShifted, in: layout) else {
            return nil
        }
        if capsLockEnabled && Self.isASCIIAlpha(base) {
            if base.value >= 0x61 && base.value <= 0x7A {
                return Unicode.Scalar(base.value - 32)
            }
            if base.value >= 0x41 && base.value <= 0x5A {
                return Unicode.Scalar(base.value + 32)
            }
        }
        return base
    }

    public static func ucKeyTranslateScalar(
        keyCode: UInt16,
        isShifted: Bool,
        capsLockEnabled: Bool,
        keyboardType: UInt32,
        layoutData: Data
    ) -> Unicode.Scalar? {
        guard layoutData.count >= MemoryLayout<UCKeyboardLayout>.size else {
            return nil
        }

        var modifierKeyState: UInt32 = 0
        if isShifted {
            modifierKeyState |= UInt32(shiftKey >> 8)
        }
        if capsLockEnabled {
            modifierKeyState |= UInt32(alphaLock >> 8)
        }

        var deadKeyState: UInt32 = 0
        let maxStringLength = 4
        var actualStringLength = 0
        var unicodeChars = [UniChar](repeating: 0, count: maxStringLength)

        let status: OSStatus = layoutData.withUnsafeBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress else {
                return OSStatus(paramErr)
            }
            let layoutPtr = basePtr.assumingMemoryBound(to: UCKeyboardLayout.self)
            return UCKeyTranslate(
                layoutPtr,
                keyCode,
                UInt16(kUCKeyActionDown),
                modifierKeyState,
                keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                maxStringLength,
                &actualStringLength,
                &unicodeChars
            )
        }

        guard status == noErr, actualStringLength > 0 else {
            return nil
        }
        let str = String(utf16CodeUnits: unicodeChars, count: actualStringLength)
        return str.unicodeScalars.first
    }

    @inline(__always)
    private static func isASCIIAlpha(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }
}
