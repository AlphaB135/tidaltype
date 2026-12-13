import Foundation
import KeyPipeline

public enum HotkeyFormatter {
    public static func format(_ binding: HotkeyBinding) -> String {
        if binding.isModifierOnly {
            if let keyCode = binding.keyCode,
               let sideName = HotkeyBinding.modifierKeyDisplayName(for: keyCode) {
                let primaryFlag = HotkeyBinding.modifierFlag(forModifierKeyCode: keyCode)
                let extraMods = primaryFlag.map { binding.modifiers.subtracting($0) } ?? binding.modifiers
                if extraMods.isEmpty {
                    return sideName
                }
                var parts = shortModifierNames(for: extraMods)
                parts.append(sideName)
                return parts.joined(separator: "+")
            }

            let names = fullModifierNames(for: binding.modifiers)
            return names.isEmpty ? "None" : names.joined(separator: "+")
        }

        var parts = shortModifierNames(for: binding.modifiers)
        if let keyCode = binding.keyCode {
            parts.append(keyName(for: keyCode))
        }
        return parts.isEmpty ? "None" : parts.joined(separator: "+")
    }

    public static func keyName(for keyCode: UInt16) -> String {
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 36: return "Return"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return "Tab"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "Delete"
        case 53: return "Esc"
        case 64: return "F17"
        case 65: return "Keypad ."
        case 67: return "Keypad *"
        case 69: return "Keypad +"
        case 71: return "Clear"
        case 75: return "Keypad /"
        case 76: return "Enter"
        case 78: return "Keypad -"
        case 79: return "F18"
        case 80: return "F19"
        case 81: return "Keypad ="
        case 82: return "Keypad 0"
        case 83: return "Keypad 1"
        case 84: return "Keypad 2"
        case 85: return "Keypad 3"
        case 86: return "Keypad 4"
        case 87: return "Keypad 5"
        case 88: return "Keypad 6"
        case 89: return "Keypad 7"
        case 90: return "F20"
        case 91: return "Keypad 8"
        case 92: return "Keypad 9"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 105: return "F13"
        case 106: return "F16"
        case 107: return "F14"
        case 109: return "F10"
        case 111: return "F12"
        case 113: return "F15"
        case 115: return "Home"
        case 116: return "Page Up"
        case 117: return "Fwd Delete"
        case 118: return "F4"
        case 119: return "End"
        case 120: return "F2"
        case 121: return "Page Down"
        case 122: return "F1"
        case 123: return "Left"
        case 124: return "Right"
        case 125: return "Down"
        case 126: return "Up"
        default: return "Key(\(keyCode))"
        }
    }

    private static func shortModifierNames(for modifiers: HotkeyModifiers) -> [String] {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("Ctrl") }
        if modifiers.contains(.option) { parts.append("Opt") }
        if modifiers.contains(.shift) { parts.append("Shift") }
        if modifiers.contains(.command) { parts.append("Cmd") }
        if modifiers.contains(.function) { parts.append("Fn") }
        return parts
    }

    private static func fullModifierNames(for modifiers: HotkeyModifiers) -> [String] {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("Control") }
        if modifiers.contains(.option) { parts.append("Option") }
        if modifiers.contains(.shift) { parts.append("Shift") }
        if modifiers.contains(.command) { parts.append("Command") }
        if modifiers.contains(.function) { parts.append("Fn") }
        return parts
    }
}

public enum HotkeyToggleHelper {
    public static func applyModifierOnly(_ isModifierOnly: Bool, to current: HotkeyBinding) -> HotkeyBinding {
        if isModifierOnly {
            if let existingKeyCode = current.keyCode,
               let flag = HotkeyBinding.modifierFlag(forModifierKeyCode: existingKeyCode) {
                return HotkeyBinding(
                    keyCode: existingKeyCode,
                    modifiers: [flag],
                    isModifierOnly: true
                )
            }
            if current.modifiers.isEmpty {
                return HotkeyBinding.defaultPushToTalk
            }
            if let defaultKeyCode = HotkeyBinding.defaultModifierKeyCode(for: current.modifiers) {
                return HotkeyBinding(
                    keyCode: defaultKeyCode,
                    modifiers: current.modifiers,
                    isModifierOnly: true
                )
            }
            return HotkeyBinding(
                keyCode: nil,
                modifiers: current.modifiers,
                isModifierOnly: true
            )
        } else {
            let needsNonModifierKeyCode = current.keyCode.map(HotkeyBinding.isModifierKeyCode) ?? true
            let nextKeyCode: UInt16 = needsNonModifierKeyCode ? 49 : (current.keyCode ?? 49)
            let strippedFunction = current.modifiers.subtracting(.function)
            let nextModifiers: HotkeyModifiers
            if strippedFunction.isEmpty {
                nextModifiers = [.option]
            } else {
                nextModifiers = strippedFunction
            }
            return HotkeyBinding(
                keyCode: nextKeyCode,
                modifiers: nextModifiers,
                isModifierOnly: false
            )
        }
    }
}

public enum HotkeyDisplayCopy {
    public static func onboardingMicrophoneDetail(pushToTalkBinding: HotkeyBinding) -> String {
        "Required for push-to-talk voice transcription (hold \(HotkeyFormatter.format(pushToTalkBinding)), Esc cancels)."
    }

    public static func menuVoiceReadyLabel(pushToTalkBinding: HotkeyBinding) -> String {
        "Voice Typing: Ready (Hold \(HotkeyFormatter.format(pushToTalkBinding)))"
    }

    public static func pushToTalkSettingsCaption(pushToTalkBinding: HotkeyBinding, isRecording: Bool) -> String {
        if isRecording {
            return "Press a shortcut combination, or press and release a single modifier key (Esc cancels)."
        }
        return "Hold \(HotkeyFormatter.format(pushToTalkBinding)) to speak, release to finish, Esc cancels."
    }
}
