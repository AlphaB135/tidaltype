import Foundation
import KeyPipeline
import Testing
@testable import TidalTypeAppCore

@Suite("Hotkey Formatting, Toggle, Recorder & Display Copy Tests")
struct HotkeyUITests {
    @Test("HotkeyFormatter formats all side-specific modifiers, fallbacks, and full ANSI keys without emojis")
    func formatterOutputsSideSpecificAndReadableNames() {
        #expect(HotkeyFormatter.format(.defaultPushToTalk) == "Right Option")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: 58, modifiers: [.option], isModifierOnly: true)) == "Left Option")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: 54, modifiers: [.command], isModifierOnly: true)) == "Right Command")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: 55, modifiers: [.command], isModifierOnly: true)) == "Left Command")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: 62, modifiers: [.control], isModifierOnly: true)) == "Right Control")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: 59, modifiers: [.control], isModifierOnly: true)) == "Left Control")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: 60, modifiers: [.shift], isModifierOnly: true)) == "Right Shift")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: 56, modifiers: [.shift], isModifierOnly: true)) == "Left Shift")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: 63, modifiers: [.function], isModifierOnly: true)) == "Fn")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: nil, modifiers: [.control, .option], isModifierOnly: true)) == "Control+Option")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: nil, modifiers: [], isModifierOnly: true)) == "None")
        #expect(HotkeyFormatter.format(.legacyDefaultPushToTalk) == "Opt+Space")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: 0, modifiers: [.command, .shift], isModifierOnly: false)) == "Shift+Cmd+A")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: 122, modifiers: [.control], isModifierOnly: false)) == "Ctrl+F1")
        #expect(HotkeyFormatter.format(HotkeyBinding(keyCode: 90, modifiers: [.option], isModifierOnly: false)) == "Opt+F20")
        #expect(HotkeyFormatter.format(.defaultCycleMode) == "Ctrl+Opt+\\")
        #expect(HotkeyFormatter.format(.defaultManualConvert) == "Shift+Delete")
    }

    @Test("HotkeyToggleHelper preserves side-specific keyCodes and avoids invalid modifier keyCodes in combo mode")
    func toggleHelperTransitionsCleanly() {
        let leftOpt = HotkeyBinding(keyCode: 58, modifiers: [.option], isModifierOnly: true)
        let leftOptCombo = HotkeyToggleHelper.applyModifierOnly(false, to: leftOpt)
        #expect(leftOptCombo == HotkeyBinding(keyCode: 49, modifiers: [.option], isModifierOnly: false))

        let backToMod = HotkeyToggleHelper.applyModifierOnly(true, to: leftOptCombo)
        #expect(backToMod == HotkeyBinding(keyCode: 61, modifiers: [.option], isModifierOnly: true))

        // Toggling ON when already holding a side-specific modifier keyCode keeps that side
        let rightCmdAsNonMod = HotkeyBinding(keyCode: 54, modifiers: [.command], isModifierOnly: false)
        #expect(HotkeyToggleHelper.applyModifierOnly(true, to: rightCmdAsNonMod) == HotkeyBinding(keyCode: 54, modifiers: [.command], isModifierOnly: true))

        // Toggling OFF from Fn cleanly resets keyCode to Space + [.option]
        let fnOnly = HotkeyBinding(keyCode: 63, modifiers: [.function], isModifierOnly: true)
        #expect(HotkeyToggleHelper.applyModifierOnly(false, to: fnOnly) == HotkeyBinding(keyCode: 49, modifiers: [.option], isModifierOnly: false))

        // Toggling ON with empty modifiers falls back to Right Option
        let empty = HotkeyBinding(keyCode: 49, modifiers: [], isModifierOnly: false)
        #expect(HotkeyToggleHelper.applyModifierOnly(true, to: empty) == .defaultPushToTalk)

        // Toggling ON with multi-modifier keeps modifiers with nil keyCode
        let multi = HotkeyBinding(keyCode: 49, modifiers: [.control, .option], isModifierOnly: false)
        #expect(HotkeyToggleHelper.applyModifierOnly(true, to: multi) == HotkeyBinding(keyCode: nil, modifiers: [.control, .option], isModifierOnly: true))
    }

    @Test("HotkeyRecorderSession captures press-and-release lone modifiers, key combos, Esc cancel, and rejects multi-modifier/CapsLock")
    func recorderSessionCapturesAllValidInputsAndRejectsInvalidOnes() {
        // 1. Capture lone Right Option even when previous binding was key-combo
        var session = HotkeyRecorderSession(allowsModifierOnly: true)
        #expect(session.handleFlagsChanged(keyCode: 61, modifiers: [.option]) == .pending)
        #expect(session.handleFlagsChanged(keyCode: 61, modifiers: []) == .captured(HotkeyBinding(keyCode: 61, modifiers: [.option], isModifierOnly: true)))

        // 2. Capture Left Option, Right Command, Fn
        session.reset()
        #expect(session.handleFlagsChanged(keyCode: 58, modifiers: [.option]) == .pending)
        #expect(session.handleFlagsChanged(keyCode: 58, modifiers: []) == .captured(HotkeyBinding(keyCode: 58, modifiers: [.option], isModifierOnly: true)))

        session.reset()
        #expect(session.handleFlagsChanged(keyCode: 54, modifiers: [.command]) == .pending)
        #expect(session.handleFlagsChanged(keyCode: 54, modifiers: []) == .captured(HotkeyBinding(keyCode: 54, modifiers: [.command], isModifierOnly: true)))

        session.reset()
        #expect(session.handleFlagsChanged(keyCode: 63, modifiers: [.function]) == .pending)
        #expect(session.handleFlagsChanged(keyCode: 63, modifiers: []) == .captured(HotkeyBinding(keyCode: 63, modifiers: [.function], isModifierOnly: true)))

        // 3. Modifier down followed by regular key captures key-combo (even when allowsModifierOnly == true)
        session.reset()
        #expect(session.handleFlagsChanged(keyCode: 58, modifiers: [.option]) == .pending)
        #expect(session.handleKeyDown(keyCode: 49, modifiers: [.option]) == .captured(HotkeyBinding(keyCode: 49, modifiers: [.option], isModifierOnly: false)))

        // 4. Multi-modifier chord (Ctrl + Right Option) is invalidated on release
        session.reset()
        #expect(session.handleFlagsChanged(keyCode: 61, modifiers: [.option]) == .pending)
        #expect(session.handleFlagsChanged(keyCode: 59, modifiers: [.option, .control]) == .ignored)
        #expect(session.handleFlagsChanged(keyCode: 59, modifiers: [.option]) == .ignored)
        #expect(session.handleFlagsChanged(keyCode: 61, modifiers: []) == .ignored)

        // 5. Two same-side/opposite-side Option keys together invalidate candidate
        session.reset()
        #expect(session.handleFlagsChanged(keyCode: 58, modifiers: [.option]) == .pending)
        #expect(session.handleFlagsChanged(keyCode: 61, modifiers: [.option]) == .ignored)
        #expect(session.handleFlagsChanged(keyCode: 61, modifiers: [.option]) == .ignored)
        #expect(session.handleFlagsChanged(keyCode: 58, modifiers: []) == .ignored)

        // 6. Release of an already-held modifier before recording started is ignored
        session.reset()
        #expect(session.handleFlagsChanged(keyCode: 61, modifiers: []) == .ignored)

        // 7. CapsLock (57) is ignored
        session.reset()
        #expect(session.handleFlagsChanged(keyCode: 57, modifiers: []) == .ignored)

        // 8. Esc cancels; Opt+Esc captures combo
        session.reset()
        #expect(session.handleKeyDown(keyCode: 53, modifiers: []) == .cancelled)
        session.reset()
        #expect(session.handleKeyDown(keyCode: 53, modifiers: [.option]) == .captured(HotkeyBinding(keyCode: 53, modifiers: [.option], isModifierOnly: false)))

        // 9. allowsModifierOnly == false ignores lone modifier and captures key combo
        var comboOnly = HotkeyRecorderSession(allowsModifierOnly: false)
        #expect(comboOnly.handleFlagsChanged(keyCode: 61, modifiers: [.option]) == .ignored)
        #expect(comboOnly.handleFlagsChanged(keyCode: 61, modifiers: []) == .ignored)
        #expect(comboOnly.handleKeyDown(keyCode: 42, modifiers: [.control, .option]) == .captured(.defaultCycleMode))
    }

    @Test("Audit #8: HotkeyRecorderSession rejects bare non-function keys and accepts F1-F20")
    func recorderRejectsBareKeysAndAllowsFunctionKeys() {
        for allowsModifierOnly in [false, true] {
            var session = HotkeyRecorderSession(allowsModifierOnly: allowsModifierOnly)

            // Bare non-function keys (Space, A, Return, Tab, Delete) must be ignored
            for bareKeyCode: UInt16 in [49, 0, 36, 48, 51] {
                #expect(session.handleKeyDown(keyCode: bareKeyCode, modifiers: []) == .ignored)
            }

            // Bare navigation/arrow keys carrying macOS .function flag must still be ignored
            for arrowKeyCode: UInt16 in [123, 124, 125, 126] {
                #expect(session.handleKeyDown(keyCode: arrowKeyCode, modifiers: [.function]) == .ignored)
            }

            // All F1-F20 function keys are accepted with empty or .function modifiers
            #expect(HotkeyRecorderSession.functionKeyCodes.count == 20)
            for fnKeyCode in HotkeyRecorderSession.functionKeyCodes {
                #expect(
                    session.handleKeyDown(keyCode: fnKeyCode, modifiers: [])
                        == .captured(HotkeyBinding(keyCode: fnKeyCode, modifiers: [], isModifierOnly: false))
                )
                #expect(
                    session.handleKeyDown(keyCode: fnKeyCode, modifiers: [.function])
                        == .captured(HotkeyBinding(keyCode: fnKeyCode, modifiers: [.function], isModifierOnly: false))
                )
            }

            // Regular keys with standard modifiers remain accepted
            #expect(
                session.handleKeyDown(keyCode: 0, modifiers: [.command])
                    == .captured(HotkeyBinding(keyCode: 0, modifiers: [.command], isModifierOnly: false))
            )
            #expect(
                session.handleKeyDown(keyCode: 49, modifiers: [.option])
                    == .captured(HotkeyBinding(keyCode: 49, modifiers: [.option], isModifierOnly: false))
            )
        }
    }

    @Test("HotkeyDisplayCopy updates onboarding, menu bar, and settings text dynamically without emojis or AI-slop")
    func displayCopyReflectsActiveBinding() {
        let defaultDetail = HotkeyDisplayCopy.onboardingMicrophoneDetail(pushToTalkBinding: .defaultPushToTalk)
        #expect(defaultDetail.contains("Right Option"))
        #expect(HotkeyDisplayCopy.menuVoiceReadyLabel(pushToTalkBinding: .defaultPushToTalk) == "Voice Typing: Ready (Hold Right Option)")

        let cmdBinding = HotkeyBinding(keyCode: 54, modifiers: [.command], isModifierOnly: true)
        #expect(HotkeyDisplayCopy.menuVoiceReadyLabel(pushToTalkBinding: cmdBinding) == "Voice Typing: Ready (Hold Right Command)")
        #expect(HotkeyDisplayCopy.onboardingMicrophoneDetail(pushToTalkBinding: .legacyDefaultPushToTalk).contains("Opt+Space"))

        let captionIdle = HotkeyDisplayCopy.pushToTalkSettingsCaption(pushToTalkBinding: .defaultPushToTalk, isRecording: false)
        let captionRec = HotkeyDisplayCopy.pushToTalkSettingsCaption(pushToTalkBinding: .defaultPushToTalk, isRecording: true)
        #expect(captionIdle.contains("Right Option"))
        #expect(captionRec.contains("Esc cancels"))
    }
}
