import AppKit
import AVFoundation
import KeyPipeline
import LangEngine
import LayoutKit
import SwiftUI
import TidalTypeAppCore
import UniformTypeIdentifiers

@MainActor
enum WordListImportPanel {
    static func selectURLs() -> [URL] {
        let panel = NSOpenPanel()
        panel.title = "Import Word List"
        panel.message = "Select one or more .txt word list files or a folder containing .txt files."
        panel.prompt = "Import"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK else {
            return []
        }
        return panel.urls
    }
}

struct GeneralSettingsTab: View {
    @ObservedObject var coordinator: AppCoordinator

    var body: some View {
        Form {
            Section("Correction Behavior") {
                Picker("Global Mode", selection: Binding(
                    get: { coordinator.correctionMode },
                    set: { coordinator.setCorrectionMode($0) }
                )) {
                    Text("Automatic").tag(CorrectionMode.automatic)
                    Text("Manual Only").tag(CorrectionMode.manual)
                    Text("Disabled").tag(CorrectionMode.disabled)
                }
                .pickerStyle(.segmented)

                Toggle("Show correction notifications with Undo action", isOn: Binding(
                    get: { coordinator.correctionNotificationsEnabled },
                    set: { coordinator.setCorrectionNotificationsEnabled($0) }
                ))
            }

            Section("Startup & Recovery") {
                Toggle("Launch at login", isOn: Binding(
                    get: { coordinator.launchAtLoginStatus.isEnabled },
                    set: { coordinator.setLaunchAtLogin($0) }
                ))

                LabeledContent("Login Item Status") {
                    HStack(spacing: 8) {
                        Text(coordinator.launchAtLoginStatus.displayText)
                            .foregroundStyle(.secondary)
                        if coordinator.launchAtLoginStatus == .requiresApproval {
                            Button("Open Login Items") {
                                coordinator.permissionChecker.openLoginItemsSettings()
                            }
                        }
                    }
                }

                LabeledContent("Input Event Tap") {
                    HStack(spacing: 8) {
                        Text(coordinator.isEventTapActive ? "Running" : "Inactive")
                            .foregroundStyle(coordinator.isEventTapActive ? .green : .orange)
                        Button("Restart Monitor") {
                            coordinator.restartPipeline()
                        }
                    }
                }

                if let wakeDate = coordinator.lastWakeRecoveryDate {
                    LabeledContent("Last Wake Recovery") {
                        Text(wakeDate.formatted(date: .omitted, time: .standard))
                            .foregroundStyle(.secondary)
                    }
                }
                if let tapDate = coordinator.lastTapRecoveryDate {
                    LabeledContent("Last Tap Timeout Recovery") {
                        Text(tapDate.formatted(date: .omitted, time: .standard))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Permissions") {
                LabeledContent("Accessibility") {
                    HStack(spacing: 8) {
                        Text(coordinator.accessibilityGranted ? "Granted" : "Not Granted")
                            .foregroundStyle(coordinator.accessibilityGranted ? .green : .orange)
                        Button("Request") {
                            coordinator.requestAccessibilityPrompt()
                            if !coordinator.accessibilityGranted {
                                coordinator.permissionChecker.openAccessibilitySettings()
                            }
                        }
                        Button("Open Settings") {
                            coordinator.permissionChecker.openAccessibilitySettings()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct EngineThresholdsSettingsTab: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var uiState: SettingsUIState

    var body: some View {
        Form {
            Section("Fuzzy Matching & Thresholds") {
                Toggle("Allow typo-tolerant layout correction", isOn: Binding(
                    get: { uiState.draftConfig.maxInsertDelete > 0 },
                    set: { enabled in
                        uiState.draftConfig.maxInsertDelete = enabled ? max(uiState.draftConfig.maxInsertDelete, 3) : 0
                    }
                ))

                LabeledContent("Quota") {
                    HStack {
                        Slider(value: $uiState.draftConfig.quota, in: 0.0...0.5, step: 0.01)
                        Text(String(format: "%.2f", uiState.draftConfig.quota))
                            .monospacedDigit()
                            .frame(width: 48, alignment: .trailing)
                    }
                }

                Stepper("Max Depth: \(uiState.draftConfig.maxDepth)", value: $uiState.draftConfig.maxDepth, in: 1...8)
                Stepper("Tolerance (Max Insert/Delete): \(uiState.draftConfig.maxInsertDelete)", value: $uiState.draftConfig.maxInsertDelete, in: 0...6)
                Stepper("Suggestion Size: \(uiState.draftConfig.suggestionSize)", value: $uiState.draftConfig.suggestionSize, in: 1...5)

                LabeledContent("Threshold Min") {
                    TextField("Min", value: $uiState.draftConfig.thresholdMin, format: .number.precision(.fractionLength(2...4)))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                }
                LabeledContent("Threshold Max") {
                    TextField("Max", value: $uiState.draftConfig.thresholdMax, format: .number.precision(.fractionLength(2...4)))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                }
            }

            Section("Edit & Keyboard Adjacency Costs") {
                LabeledContent("Add / Delete Distance") {
                    HStack(spacing: 8) {
                        TextField("Add", value: $uiState.draftConfig.addDistance, format: .number.precision(.fractionLength(1...2)))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 72)
                        TextField("Del", value: $uiState.draftConfig.deleteDistance, format: .number.precision(.fractionLength(1...2)))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 72)
                    }
                }

                LabeledContent("Substitution / Row / Col / Shift") {
                    HStack(spacing: 6) {
                        TextField("Sub", value: $uiState.draftConfig.distanceCosts.substitution, format: .number.precision(.fractionLength(1...2)))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 58)
                        TextField("Row", value: $uiState.draftConfig.distanceCosts.adjacentRow, format: .number.precision(.fractionLength(1...2)))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 58)
                        TextField("Col", value: $uiState.draftConfig.distanceCosts.adjacentColumn, format: .number.precision(.fractionLength(1...2)))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 58)
                        TextField("Shift", value: $uiState.draftConfig.distanceCosts.shifted, format: .number.precision(.fractionLength(1...2)))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 58)
                    }
                }
            }

            HStack {
                Button("Reset to Parity Defaults") {
                    coordinator.resetEngineConfigToDefaults()
                    uiState.draftConfig = coordinator.engineConfig
                }
                Spacer()
                Button("Apply Changes") {
                    coordinator.updateEngineConfig(uiState.draftConfig)
                    uiState.draftConfig = coordinator.engineConfig
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.top, 4)
        }
        .formStyle(.grouped)
        .onAppear {
            uiState.draftConfig = coordinator.engineConfig
        }
    }
}

struct HotkeysSettingsTab: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var uiState: SettingsUIState

    var body: some View {
        Form {
            Section("Global Shortcuts") {
                HotkeyRow(
                    title: "Cycle Correction Mode",
                    action: .cycleMode,
                    binding: bindingFor(.cycleMode),
                    uiState: uiState,
                    onUpdate: { coordinator.updateHotkey($0, for: .cycleMode) }
                )
                HotkeyRow(
                    title: "Manual Convert Selection / Word",
                    action: .manualConvert,
                    binding: bindingFor(.manualConvert),
                    uiState: uiState,
                    onUpdate: { coordinator.updateHotkey($0, for: .manualConvert) }
                )
                HotkeyRow(
                    title: "Undo Last Correction",
                    action: .undoLastCorrection,
                    binding: bindingFor(.undoLastCorrection),
                    uiState: uiState,
                    onUpdate: { coordinator.updateHotkey($0, for: .undoLastCorrection) }
                )
            }

            Section("Push-to-Talk Voice Typing") {
                HotkeyRow(
                    title: "Hold to Talk (Push-to-Talk)",
                    action: .pushToTalk,
                    binding: bindingFor(.pushToTalk),
                    uiState: uiState,
                    onUpdate: { coordinator.updateHotkey($0, for: .pushToTalk) }
                )

                Toggle("Modifier-only trigger for Push-to-Talk", isOn: Binding(
                    get: { bindingFor(.pushToTalk).isModifierOnly },
                    set: { isModOnly in
                        let updated = HotkeyToggleHelper.applyModifierOnly(isModOnly, to: bindingFor(.pushToTalk))
                        coordinator.updateHotkey(updated, for: .pushToTalk)
                    }
                ))

                Text(
                    HotkeyDisplayCopy.pushToTalkSettingsCaption(
                        pushToTalkBinding: bindingFor(.pushToTalk),
                        isRecording: uiState.recordingAction == .pushToTalk
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Reset Hotkeys to Defaults") {
                    uiState.stopRecordingHotkey()
                    coordinator.resetHotkeysToDefaults()
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear {
            uiState.stopRecordingHotkey()
        }
    }

    private func bindingFor(_ action: HotkeyAction) -> HotkeyBinding {
        coordinator.hotkeyBindings[action] ?? HotkeyBinding.defaultBindings[action]!
    }
}

private struct HotkeyRow: View {
    let title: String
    let action: HotkeyAction
    let binding: HotkeyBinding
    @ObservedObject var uiState: SettingsUIState
    let onUpdate: (HotkeyBinding) -> Void

    private var isRecording: Bool {
        uiState.recordingAction == action
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(HotkeyFormatter.format(binding))
                    .font(.system(.body, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                Button(isRecording ? (action == .pushToTalk ? "Press Key or Modifier..." : "Press Shortcut...") : "Record") {
                    if isRecording {
                        uiState.stopRecordingHotkey()
                    } else {
                        uiState.startRecordingHotkey(for: action, currentBinding: binding, onCaptured: onUpdate)
                    }
                }
            }

            if HotkeyRegistry.hasSystemShortcutConflict(binding) {
                Text("Warning: This shortcut conflicts with a standard macOS system shortcut.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
}

struct PerAppRulesSettingsTab: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var uiState: SettingsUIState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("Add or Update Application Rule") {
                HStack(spacing: 8) {
                    TextField("Bundle ID (e.g. com.apple.Terminal)", text: $uiState.newRuleBundleID)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: uiState.newRuleBundleID) { _, updated in
                            syncDefaultPasteboardForDraft(bundleID: updated)
                        }

                    Picker("Mode", selection: $uiState.newRuleMode) {
                        Text("Automatic").tag(CorrectionMode.automatic)
                        Text("Manual").tag(CorrectionMode.manual)
                        Text("Disabled").tag(CorrectionMode.disabled)
                    }
                    .frame(width: 130)

                    Toggle("Paste Voice", isOn: Binding(
                        get: { uiState.newRulePasteboardOnRelease },
                        set: { value in
                            uiState.newRulePasteboardOnRelease = value
                            uiState.didManuallyEditNewRulePasteboard = true
                        }
                    ))
                    .toggleStyle(.checkbox)

                    Button("Save Rule") {
                        let trimmed = uiState.newRuleBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        let resolvedPasteboard = uiState.didManuallyEditNewRulePasteboard
                            ? uiState.newRulePasteboardOnRelease
                            : coordinator.perAppRuleStore.resolvedPasteboardOnRelease(for: trimmed)
                        let existing = coordinator.perAppRuleStore.rule(forBundleIdentifier: trimmed)
                        coordinator.upsertPerAppRule(
                            PerAppRule(
                                bundleIdentifier: trimmed,
                                correctionMode: uiState.newRuleMode,
                                preferredLanguage: existing?.preferredLanguage,
                                pasteboardOnRelease: resolvedPasteboard,
                                deletionGranularity: existing?.deletionGranularity,
                                preferAXRangeReplacement: existing?.preferAXRangeReplacement
                                    ?? coordinator.perAppRuleStore.resolvedPreferAXRangeReplacement(for: trimmed)
                            )
                        )
                        uiState.newRuleBundleID = ""
                        uiState.newRulePasteboardOnRelease = false
                        uiState.didManuallyEditNewRulePasteboard = false
                    }
                    .disabled(uiState.newRuleBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(6)
            }

            if let lastApp = coordinator.lastExternalBundleIdentifier {
                HStack {
                    Text("Last active external app: \(lastApp)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Use Bundle ID") {
                        uiState.didManuallyEditNewRulePasteboard = false
                        uiState.newRuleBundleID = lastApp
                        syncDefaultPasteboardForDraft(bundleID: lastApp)
                    }
                    .font(.caption)
                }
            }

            List {
                if coordinator.perAppRules.isEmpty {
                    Text("No custom per-app rules configured.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(coordinator.perAppRules, id: \.bundleIdentifier) { rule in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.bundleIdentifier)
                                    .fontWeight(.medium)
                                Text(ruleSummary(rule))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Remove", role: .destructive) {
                                coordinator.removePerAppRule(forBundleIdentifier: rule.bundleIdentifier)
                            }
                        }
                    }
                }
            }
            .listStyle(.bordered)
        }
    }

    private func syncDefaultPasteboardForDraft(bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            uiState.didManuallyEditNewRulePasteboard = false
            uiState.newRulePasteboardOnRelease = false
            return
        }
        guard !uiState.didManuallyEditNewRulePasteboard else { return }
        uiState.newRulePasteboardOnRelease = coordinator.perAppRuleStore.resolvedPasteboardOnRelease(for: trimmed)
    }

    private func ruleSummary(_ rule: PerAppRule) -> String {
        var parts: [String] = []
        if let mode = rule.correctionMode {
            parts.append("Mode: \(mode.rawValue)")
        }
        if let lang = rule.preferredLanguage {
            parts.append("Preferred: \(lang.rawValue)")
        }
        if rule.pasteboardOnRelease {
            parts.append("Voice Pasteboard Fallback")
        }
        if let gran = rule.deletionGranularity {
            parts.append("Delete: \(gran.rawValue)")
        }
        let defaultAX = PerAppRuleStore.defaultPreferAXRangeReplacement(for: rule.bundleIdentifier)
        if rule.preferAXRangeReplacement != defaultAX {
            parts.append(rule.preferAXRangeReplacement ? "AX Range On" : "AX Range Off")
        }
        return parts.isEmpty ? "Default overrides" : parts.joined(separator: " | ")
    }
}

struct WordlistsDictionarySettingsTab: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var uiState: SettingsUIState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Auto-learn confirmed words from Shift+Delete", isOn: Binding(
                get: { coordinator.autoLearnEnabled },
                set: { coordinator.setAutoLearnEnabled($0) }
            ))

            HStack {
                Picker("Dictionary", selection: $uiState.selectedDictionaryLanguage) {
                    Text("English (\(coordinator.englishUserWords.count))").tag(Language.english)
                    Text("Thai (\(coordinator.thaiUserWords.count))").tag(Language.thai)
                }
                .pickerStyle(.segmented)
                .frame(width: 280)

                Spacer()

                Button(uiState.isImportingDictionary ? "Importing..." : "Import Word List...") {
                    let urls = WordListImportPanel.selectURLs()
                    guard !urls.isEmpty else { return }
                    uiState.isImportingDictionary = true
                    Task { @MainActor in
                        defer { uiState.isImportingDictionary = false }
                        let report = await coordinator.importUserDictionariesAsync(from: urls)
                        uiState.dictionaryImportMessage = report?.summaryText ?? coordinator.statusMessage
                    }
                }
                .disabled(uiState.isImportingDictionary)
            }

            if let importMessage = uiState.dictionaryImportMessage {
                Text(importMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                TextField("Add custom word to user dictionary", text: $uiState.newDictionaryWord)
                    .textFieldStyle(.roundedBorder)
                Button("Learn Word") {
                    let trimmed = uiState.newDictionaryWord.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    _ = coordinator.learnUserWord(trimmed, language: uiState.selectedDictionaryLanguage)
                    uiState.newDictionaryWord = ""
                }
                .disabled(uiState.newDictionaryWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            List {
                let words = uiState.selectedDictionaryLanguage == .english
                    ? coordinator.englishUserWords
                    : coordinator.thaiUserWords
                if words.isEmpty {
                    Text("No custom words learned for \(uiState.selectedDictionaryLanguage == .english ? "English" : "Thai") yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(words, id: \.self) { word in
                        HStack {
                            Text(word)
                            Spacer()
                            Button("Unlearn", role: .destructive) {
                                _ = coordinator.unlearnUserWord(word, language: uiState.selectedDictionaryLanguage)
                            }
                        }
                    }
                }
            }
            .listStyle(.bordered)
        }
    }
}

struct VoiceKeychainSettingsTab: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var uiState: SettingsUIState

    var body: some View {
        Form {
            Section("Gemini API Key (macOS Keychain)") {
                LabeledContent("Keychain Status") {
                    Text(coordinator.hasStoredAPIKey ? "Configured (tidaltype.gemini-api-key / mac)" : "Not Configured")
                        .foregroundStyle(coordinator.hasStoredAPIKey ? .green : .secondary)
                }

                SecureField("Enter Gemini API Key", text: $uiState.apiKeyInput)
                    .textFieldStyle(.roundedBorder)

                HStack {
                    Button("Save to Keychain") {
                        let ok = coordinator.saveAPIKey(uiState.apiKeyInput)
                        if ok {
                            uiState.apiKeyInput = ""
                        }
                        uiState.keychainFeedback = coordinator.statusMessage
                    }
                    .disabled(uiState.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button("Delete from Keychain", role: .destructive) {
                        _ = coordinator.deleteAPIKey()
                        uiState.apiKeyInput = ""
                        uiState.keychainFeedback = coordinator.statusMessage
                    }
                    .disabled(!coordinator.hasStoredAPIKey)
                }

                if let feedbackMessage = uiState.keychainFeedback {
                    Text(feedbackMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Push-to-Talk Status") {
                LabeledContent("Microphone Permission") {
                    HStack(spacing: 8) {
                        Text(coordinator.microphoneStatus == .authorized ? "Granted" : "Needs Permission")
                            .foregroundStyle(coordinator.microphoneStatus == .authorized ? .green : .orange)
                        if coordinator.microphoneStatus == .notDetermined {
                            Button("Request Access") {
                                Task {
                                    await coordinator.requestMicrophoneAccess()
                                    if let settingsWindow = NSApp.windows.first(where: {
                                        $0.title == "TidalType Settings" && $0.isVisible
                                    }) {
                                        settingsWindow.makeKeyAndOrderFront(nil)
                                        NSApp.activate(ignoringOtherApps: true)
                                    }
                                }
                            }
                        } else if coordinator.microphoneStatus != .authorized {
                            Button("Open Settings") {
                                coordinator.permissionChecker.openMicrophoneSettings()
                            }
                        }
                    }
                }

                LabeledContent("Custom Vocabulary Pool") {
                    Text("\(coordinator.customVocabularyCount) / 1000 words")
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Voice Coordinator State") {
                    Text(voiceStateDescription)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var voiceStateDescription: String {
        switch coordinator.voiceState {
        case .idle:
            return "Idle (Ready)"
        case .connecting:
            return "Connecting"
        case .listening:
            return "Listening"
        case .finishing:
            return "Finishing"
        case let .error(msg):
            return "Error: \(msg)"
        }
    }
}
