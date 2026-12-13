import Foundation
import KeyPipeline

public enum HotkeyRecorderOutcome: Equatable, Sendable {
    case pending
    case captured(HotkeyBinding)
    case cancelled
    case ignored
}

public struct HotkeyRecorderSession: Sendable {
    private static let escapeKeyCode: UInt16 = 53
    public static let functionKeyCodes: Set<UInt16> = [
        122, // F1
        120, // F2
        99,  // F3
        118, // F4
        96,  // F5
        97,  // F6
        98,  // F7
        100, // F8
        101, // F9
        109, // F10
        103, // F11
        111, // F12
        105, // F13
        107, // F14
        113, // F15
        106, // F16
        64,  // F17
        79,  // F18
        80,  // F19
        90,  // F20
    ]

    public let allowsModifierOnly: Bool
    private var candidateModifier: (keyCode: UInt16, flag: HotkeyModifiers)?
    private var sawDisqualifyingEvent = false

    public init(allowsModifierOnly: Bool) {
        self.allowsModifierOnly = allowsModifierOnly
    }

    public mutating func reset() {
        candidateModifier = nil
        sawDisqualifyingEvent = false
    }

    public mutating func handleKeyDown(keyCode: UInt16, modifiers: HotkeyModifiers) -> HotkeyRecorderOutcome {
        reset()
        if keyCode == Self.escapeKeyCode && modifiers.isEmpty {
            return .cancelled
        }
        if modifiers.subtracting(.function).isEmpty && !Self.functionKeyCodes.contains(keyCode) {
            return .ignored
        }
        return .captured(HotkeyBinding(keyCode: keyCode, modifiers: modifiers, isModifierOnly: false))
    }

    public mutating func handleFlagsChanged(keyCode: UInt16, modifiers: HotkeyModifiers) -> HotkeyRecorderOutcome {
        guard allowsModifierOnly else {
            return .ignored
        }

        guard let keyFlag = HotkeyBinding.modifierFlag(forModifierKeyCode: keyCode) else {
            return .ignored
        }

        if modifiers.isEmpty {
            let result: HotkeyRecorderOutcome
            if !sawDisqualifyingEvent,
               let candidate = candidateModifier,
               candidate.keyCode == keyCode {
                result = .captured(
                    HotkeyBinding(
                        keyCode: candidate.keyCode,
                        modifiers: [candidate.flag],
                        isModifierOnly: true
                    )
                )
            } else {
                result = .ignored
            }
            reset()
            return result
        }

        if modifiers == [keyFlag] {
            if let existing = candidateModifier, existing.keyCode != keyCode {
                candidateModifier = nil
                sawDisqualifyingEvent = true
                return .ignored
            }
            if sawDisqualifyingEvent {
                return .ignored
            }
            candidateModifier = (keyCode: keyCode, flag: keyFlag)
            return .pending
        }

        candidateModifier = nil
        sawDisqualifyingEvent = true
        return .ignored
    }
}
