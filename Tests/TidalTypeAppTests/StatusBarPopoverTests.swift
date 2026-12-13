import AppKit
import AVFoundation
import Foundation
import KeyPipeline
import LayoutKit
import Testing
@testable import TidalTypeAppCore
import VoiceKit

@Suite("StatusBarPresentation and MenuBar Icon Loader")
struct StatusBarPopoverTests {
    @Test("Idle automatic Thai state maps to custom idle icon and Ready voice card")
    func idleAutomaticThaiPresentation() {
        let state = StatusBarPresentation.make(
            effectiveMode: .automatic,
            currentLanguage: .thai,
            accessibilityGranted: true,
            isEventTapActive: true,
            microphoneStatus: .authorized,
            hasStoredAPIKey: true,
            voiceState: .idle,
            pushToTalkBinding: .defaultPushToTalk,
            manualConvertBinding: .defaultManualConvert,
            lastCorrectionSummary: "เนนเสำ -> google",
            autoLearnEnabled: true,
            userWordCount: 86,
            targetAppBundleID: "com.googlecode.iterm2",
            targetAppDisplayName: "iTerm2",
            targetAppRuleMode: nil
        )

        #expect(state.iconKind == .idle)
        #expect(state.statusBarTitle == " TH")
        #expect(state.languageTag == "TH")
        #expect(state.headerStatusTone == .active)
        #expect(state.warningActionTitle == nil)
        #expect(state.voiceCardState == .ready(hotkeyDisplay: "Right Option"))
        #expect(state.manualConvertShortcut == "Shift+Delete")
        #expect(state.lastCorrectionSummary == "เนนเสำ -> google")
        #expect(state.autoLearnEnabled == true)
        #expect(state.userWordCount == 86)
        #expect(state.targetAppDisplayName == "iTerm2")
        #expect(state.targetAppSelection == .followGlobal)
        #expect(state.needsPermissionAttention == false)
    }

    @Test("Listening state switches status bar icon to listening and reflects remapped PTT hotkey")
    func listeningStateWithRemappedHotkey() {
        let customPTT = HotkeyBinding(keyCode: 54, modifiers: .command, isModifierOnly: true)
        let state = StatusBarPresentation.make(
            effectiveMode: .automatic,
            currentLanguage: .english,
            accessibilityGranted: true,
            isEventTapActive: true,
            microphoneStatus: .authorized,
            hasStoredAPIKey: true,
            voiceState: .listening,
            pushToTalkBinding: customPTT,
            manualConvertBinding: .defaultManualConvert,
            lastCorrectionSummary: nil,
            autoLearnEnabled: false,
            userWordCount: 0,
            targetAppBundleID: "com.mitchellh.ghostty",
            targetAppDisplayName: nil,
            targetAppRuleMode: .manual
        )

        #expect(state.iconKind == .listening)
        #expect(state.statusBarTitle == " EN (Rec)")
        #expect(state.headerStatusTone == .listening)
        #expect(state.voiceCardState == .listening(hotkeyDisplay: "Right Command"))
        #expect(state.targetAppDisplayName == "Ghostty")
        #expect(state.targetAppSelection == .manual)
    }

    @Test("Disabled mode and missing permissions surface exact icon kinds and warning actions")
    func disabledAndMissingPermissions() {
        let disabledState = StatusBarPresentation.make(
            effectiveMode: .disabled,
            currentLanguage: .english,
            accessibilityGranted: true,
            isEventTapActive: true,
            microphoneStatus: .denied,
            hasStoredAPIKey: false,
            voiceState: .idle,
            pushToTalkBinding: .defaultPushToTalk,
            manualConvertBinding: .defaultManualConvert,
            lastCorrectionSummary: nil,
            autoLearnEnabled: true,
            userWordCount: 5,
            targetAppBundleID: nil,
            targetAppDisplayName: nil,
            targetAppRuleMode: nil
        )

        #expect(disabledState.iconKind == .disabled)
        #expect(disabledState.headerStatusTone == .inactive)
        #expect(disabledState.voiceCardState == .missingAPIKey)
        #expect(disabledState.needsPermissionAttention == true)
        #expect(disabledState.targetAppBundleID == nil)

        let warningState = StatusBarPresentation.make(
            effectiveMode: .automatic,
            currentLanguage: .thai,
            accessibilityGranted: false,
            isEventTapActive: false,
            microphoneStatus: .authorized,
            hasStoredAPIKey: true,
            voiceState: .idle,
            pushToTalkBinding: .defaultPushToTalk,
            manualConvertBinding: .defaultManualConvert,
            lastCorrectionSummary: nil,
            autoLearnEnabled: true,
            userWordCount: 0,
            targetAppBundleID: nil,
            targetAppDisplayName: nil,
            targetAppRuleMode: nil
        )

        #expect(warningState.iconKind == .warning)
        #expect(warningState.headerStatusTone == .warning)
        #expect(warningState.warningBannerTitle == "Accessibility Permission Needed")
        #expect(warningState.warningActionTitle == "Grant Accessibility Permission...")
        #expect(warningState.needsPermissionAttention == true)
    }

    @Test("Self bundle ID is excluded from per-app target and warning banner stays independent of active voice status")
    func selfBundleExcludedAndWarningBannerIndependentOfVoiceState() {
        let state = StatusBarPresentation.make(
            effectiveMode: .automatic,
            currentLanguage: .english,
            accessibilityGranted: true,
            isEventTapActive: false,
            microphoneStatus: .authorized,
            hasStoredAPIKey: true,
            voiceState: .listening,
            pushToTalkBinding: .defaultPushToTalk,
            manualConvertBinding: .defaultManualConvert,
            lastCorrectionSummary: nil,
            autoLearnEnabled: true,
            userWordCount: 3,
            targetAppBundleID: "com.tidaltype.app",
            targetAppDisplayName: "TidalType",
            targetAppRuleMode: .manual,
            selfBundleID: "com.tidaltype.app"
        )

        #expect(state.targetAppBundleID == nil)
        #expect(state.targetAppDisplayName == nil)
        #expect(state.headerStatusText == "Listening - Gemini Live")
        #expect(state.warningBannerTitle == "Input Monitor Inactive")
        #expect(state.warningActionTitle == "Restart Input Monitor")
    }

    private struct UntrustedAccessibilityChecker: AccessibilityTrustChecking {
        func isProcessTrusted(prompt: Bool) -> Bool {
            _ = prompt
            return false
        }
    }

    private final class StubWorkspaceObserver: WorkspaceObserving, @unchecked Sendable {
        let initialBundle: String?

        init(initialBundle: String?) {
            self.initialBundle = initialBundle
        }

        func frontmostBundleIdentifier() -> String? {
            initialBundle
        }

        func startObservingActivations(_ handler: @escaping @Sendable (String?) -> Void) -> AnyObject? {
            _ = handler
            return NSObject()
        }

        func stopObservingActivations(_ token: AnyObject) {
            _ = token
        }
    }

    @Test("KeyPipelineController preserves word buffer across self-activation round-trip to initial launch app")
    func pipelinePreservesWordBufferAcrossSelfPopoverRoundTrip() throws {
        // Mirrors production launch: store starts with nil activeBundleIdentifier until start() runs startObserving().
        let store = PerAppRuleStore(
            rules: [],
            workspaceObserver: StubWorkspaceObserver(initialBundle: "com.googlecode.iterm2")
        )
        #expect(store.activeBundleIdentifier == nil)

        let controller = KeyPipelineController(
            injector: TaggedCGEventInjector(),
            perAppRuleStore: store,
            trustChecker: UntrustedAccessibilityChecker(),
            selfBundleIdentifier: "com.tidaltype.app"
        )
        try controller.start()
        defer { controller.stop() }
        #expect(store.activeBundleIdentifier == "com.googlecode.iterm2")

        controller.wordBuffer.append(raw: "g", thai: "เ", english: "g")
        controller.wordBuffer.append(raw: "o", thai: "น", english: "o")
        #expect(controller.wordBuffer.rawText == "go")

        // Activating TidalType's popover and returning to the exact same external app keeps the buffer intact.
        store.simulateApplicationActivation(bundleIdentifier: "com.tidaltype.app")
        #expect(controller.wordBuffer.rawText == "go")

        store.simulateApplicationActivation(bundleIdentifier: "com.googlecode.iterm2")
        #expect(controller.wordBuffer.rawText == "go")

        // Switching to a different external app resets the word buffer normally.
        store.simulateApplicationActivation(bundleIdentifier: "com.apple.Safari")
        #expect(controller.wordBuffer.rawText.isEmpty)
    }

    @Test("StatusBarIconLoader loads 1x, 2x, and 3x 18pt template PNG representations")
    @MainActor
    func loadsMultiScaleMenuBarTemplateIcons() throws {
        let repoIconsDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Icons/MenuBar", isDirectory: true)

        let loader = StatusBarIconLoader(extraSearchDirectories: [repoIconsDir])

        for kind in [StatusBarIconKind.idle, .listening, .disabled] {
            let image = try #require(loader.image(for: kind, accessibilityDescription: kind.rawValue))
            #expect(image.isTemplate == true)
            #expect(image.size == StatusBarIconLoader.iconPointSize)
            #expect(image.representations.count == 3)
            let pixelWidths = Set(image.representations.map(\.pixelsWide))
            #expect(pixelWidths == Set([18, 36, 54]))
        }
    }
}
