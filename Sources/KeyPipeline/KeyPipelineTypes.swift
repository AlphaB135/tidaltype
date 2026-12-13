@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation

public enum SyntheticEventTag {
    public static let tidalType: Int64 = 0x544944414C545950
    public static let keyReplacement: Int64 = 0x544944414C545950
    public static let recoveryReplay: Int64 = 0x544944414C52504C
    public static let voiceInjection: Int64 = 0x544944414C564F49
    public static let selectionClipboard: Int64 = 0x544944414C53454C

    public static func isTidalTypeEvent(_ userData: Int64) -> Bool {
        userData == keyReplacement
            || userData == recoveryReplay
            || userData == voiceInjection
            || userData == selectionClipboard
    }
}

public protocol SecureInputChecking: Sendable {
    func isSecureInputActive() -> Bool
    func isFastInProcessSecureInputActive() -> Bool?
}

public extension SecureInputChecking {
    func isFastInProcessSecureInputActive() -> Bool? {
        isSecureInputActive()
    }
}

public final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _isCancelled = false

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isCancelled
    }

    public func cancel() {
        lock.lock()
        _isCancelled = true
        lock.unlock()
    }
}

public enum KeyEventKind: String, Codable, Equatable, Sendable {
    case keyDown
    case keyUp
    case flagsChanged
    case leftMouseDown
    case rightMouseDown
    case tapDisabled
    case tapReset
}

public struct KeyModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let shift      = KeyModifiers(rawValue: 1 << 0)
    public static let control    = KeyModifiers(rawValue: 1 << 1)
    public static let option     = KeyModifiers(rawValue: 1 << 2)
    public static let command    = KeyModifiers(rawValue: 1 << 3)
    public static let alphaShift = KeyModifiers(rawValue: 1 << 4)

    public init(cgEventFlags: CGEventFlags) {
        var result: KeyModifiers = []
        if cgEventFlags.contains(.maskShift) {
            result.insert(.shift)
        }
        if cgEventFlags.contains(.maskControl) {
            result.insert(.control)
        }
        if cgEventFlags.contains(.maskAlternate) {
            result.insert(.option)
        }
        if cgEventFlags.contains(.maskCommand) {
            result.insert(.command)
        }
        if cgEventFlags.contains(.maskAlphaShift) {
            result.insert(.alphaShift)
        }
        self = result
    }

    public var cgEventFlags: CGEventFlags {
        var flags: CGEventFlags = []
        if contains(.shift) {
            flags.insert(.maskShift)
        }
        if contains(.control) {
            flags.insert(.maskControl)
        }
        if contains(.option) {
            flags.insert(.maskAlternate)
        }
        if contains(.command) {
            flags.insert(.maskCommand)
        }
        if contains(.alphaShift) {
            flags.insert(.maskAlphaShift)
        }
        return flags
    }
}

public struct RawKeyEvent: Equatable, Sendable {
    public let kind: KeyEventKind
    public let keyCode: UInt16
    public let modifiers: KeyModifiers
    public let isRepeat: Bool
    public let timestampNanos: UInt64

    public init(
        kind: KeyEventKind,
        keyCode: UInt16 = 0,
        modifiers: KeyModifiers = [],
        isRepeat: Bool = false,
        timestampNanos: UInt64 = 0
    ) {
        self.kind = kind
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.isRepeat = isRepeat
        self.timestampNanos = timestampNanos
    }
}

public enum KeyClassification: Equatable, Sendable {
    case text
    case space
    case otherWhitespace
    case backspace
    case editingControl
    case otherControl
    case shortcutSuppressed
}

public protocol AccessibilityTrustChecking: Sendable {
    func isProcessTrusted(prompt: Bool) -> Bool
}

public struct SystemAccessibilityTrustChecker: AccessibilityTrustChecking {
    public init() {}

    public func isProcessTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }
}

public protocol EventTapInstalling: Sendable {
    func isTapAvailable() -> Bool
}
