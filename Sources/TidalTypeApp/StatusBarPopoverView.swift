import AppKit
import KeyPipeline
import LayoutKit
import SwiftUI
import TidalTypeAppCore
import VoiceKit

struct StatusBarPopoverView: View {
    @ObservedObject var coordinator: AppCoordinator
    let startupErrorMessage: String?
    let onConvertAction: () -> Void
    let onUndoAction: () -> Void
    let onOpenSettings: () -> Void
    let onOpenPermissions: () -> Void
    let onWarningAction: () -> Void
    let onQuit: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var palette: PopoverPalette {
        PopoverPalette(colorScheme: colorScheme)
    }

    private var presentation: StatusBarPresentation {
        let selfBundle = Bundle.main.bundleIdentifier
        let candidateBundle = coordinator.lastExternalBundleIdentifier ?? coordinator.activeBundleIdentifier
        let targetBundle = (candidateBundle != selfBundle) ? candidateBundle : nil
        let displayName = targetBundle.flatMap { bundleID in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName
        }
        let targetRuleMode = targetBundle.flatMap {
            coordinator.perAppRuleStore.rule(forBundleIdentifier: $0)?.correctionMode
        }
        let presentedEffectiveMode = targetBundle.map {
            coordinator.perAppRuleStore.resolvedCorrectionMode(
                for: $0,
                globalMode: coordinator.correctionMode
            )
        } ?? coordinator.effectiveMode

        return StatusBarPresentation.make(
            effectiveMode: presentedEffectiveMode,
            currentLanguage: coordinator.currentLanguage,
            accessibilityGranted: coordinator.accessibilityGranted,
            isEventTapActive: coordinator.isEventTapActive,
            microphoneStatus: coordinator.microphoneStatus,
            hasStoredAPIKey: coordinator.hasStoredAPIKey,
            voiceState: coordinator.voiceState,
            pushToTalkBinding: coordinator.hotkeyBindings[.pushToTalk] ?? .defaultPushToTalk,
            manualConvertBinding: coordinator.hotkeyBindings[.manualConvert] ?? .defaultManualConvert,
            lastCorrectionSummary: coordinator.lastCorrectionSummary,
            autoLearnEnabled: coordinator.autoLearnEnabled,
            userWordCount: coordinator.englishUserWords.count + coordinator.thaiUserWords.count,
            targetAppBundleID: targetBundle,
            targetAppDisplayName: displayName,
            targetAppRuleMode: targetRuleMode,
            selfBundleID: selfBundle
        )
    }

    var body: some View {
        let state = presentation
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                headerRow(state: state)

                if let startupErrorMessage {
                    warningBanner(
                        title: startupErrorMessage,
                        actionLabel: "Permissions",
                        action: onOpenPermissions
                    )
                } else if let warningTitle = state.warningActionTitle,
                          let bannerTitle = state.warningBannerTitle {
                    warningBanner(
                        title: bannerTitle,
                        actionLabel: warningTitle,
                        action: onWarningAction
                    )
                }

                modeSegmentedControl

                voiceCard(state: state)

                quickActionsSection(state: state)

                smartControlsSection(state: state)
            }
            .padding(16)

            Divider()
                .overlay(palette.divider)

            footerBar(state: state)
        }
        .frame(width: 336)
        .background(palette.background)
    }

    private func headerRow(state: StatusBarPresentation) -> some View {
        HStack(spacing: 10) {
            brandBadge

            VStack(alignment: .leading, spacing: 2) {
                Text("TidalType")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.primaryText)

                HStack(spacing: 5) {
                    Circle()
                        .fill(statusDotColor(for: state.headerStatusTone))
                        .frame(width: 7, height: 7)

                    Text(state.headerStatusText)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(
                            state.headerStatusTone == .listening ? palette.accentText : palette.secondaryText
                        )
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Text(state.languageTag)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.langBadgeText)
                .frame(minWidth: 44, minHeight: 24)
                .padding(.horizontal, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.langBadgeFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.langBadgeBorder, lineWidth: 1)
                )
        }
    }

    private var brandBadge: some View {
        Group {
            if let appIcon = NSApplication.shared.applicationIconImage {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 32, height: 32)
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(palette.accent)
                    .frame(width: 30, height: 30)
                    .overlay(
                        Image(systemName: "keyboard")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                    )
            }
        }
    }

    private func warningBanner(title: String, actionLabel: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.warningText)

            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.primaryText)
                .lineLimit(2)

            Spacer(minLength: 4)

            Button(actionLabel, action: action)
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.warningText)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.warningPillFill)
                )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.warningCardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.warningBorder, lineWidth: 1)
        )
    }

    private var modeSegmentedControl: some View {
        HStack(spacing: 3) {
            modeSegmentButton(title: "Auto", mode: .automatic)
            modeSegmentButton(title: "Manual", mode: .manual)
            modeSegmentButton(title: "Off", mode: .disabled)
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.segmentTrack)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.segmentTrackBorder, lineWidth: 1)
        )
    }

    private func modeSegmentButton(title: String, mode: CorrectionMode) -> some View {
        let isSelected = coordinator.correctionMode == mode
        return Button {
            coordinator.setCorrectionMode(mode)
        } label: {
            Text(title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? palette.segmentActiveText : palette.secondaryText)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(isSelected ? palette.segmentActiveFill : Color.clear)
                        .shadow(color: isSelected ? palette.segmentActiveShadow : .clear, radius: 2, x: 0, y: 1)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .strokeBorder(isSelected ? palette.segmentActiveBorder : Color.clear, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func voiceCard(state: StatusBarPresentation) -> some View {
        let isActiveSession: Bool
        switch state.voiceCardState {
        case .connecting, .listening, .finishing:
            isActiveSession = true
        default:
            isActiveSession = false
        }

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isActiveSession ? palette.accent : palette.voiceIconBoxFill)
                    .frame(width: 24, height: 24)
                    .overlay(
                        Image(systemName: voiceIconName(for: state.voiceCardState))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(isActiveSession ? Color.white : palette.accentText)
                    )

                Text(voiceCardTitle(for: state.voiceCardState))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.primaryText)

                Spacer()

                voiceStatusTrailing(for: state.voiceCardState)
            }

            voiceCardDetailRow(for: state.voiceCardState)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isActiveSession ? palette.voiceActiveCardFill : palette.cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isActiveSession ? palette.voiceActiveBorder : palette.cardBorder,
                    lineWidth: isActiveSession ? 1.5 : 1
                )
        )
    }

    private func voiceIconName(for voiceCardState: StatusBarPresentation.VoiceCardState) -> String {
        switch voiceCardState {
        case .listening:
            return "waveform"
        case .connecting, .finishing:
            return "waveform.badge.mic"
        case .error:
            return "exclamationmark.triangle"
        case .ready, .missingAPIKey, .missingMicrophonePermission:
            return "mic.fill"
        }
    }

    private func voiceCardTitle(for voiceCardState: StatusBarPresentation.VoiceCardState) -> String {
        switch voiceCardState {
        case .connecting:
            return "Connecting..."
        case .listening:
            return "Listening..."
        case .finishing:
            return "Transcribing..."
        case .ready, .missingAPIKey, .missingMicrophonePermission, .error:
            return "Voice Typing"
        }
    }

    @ViewBuilder
    private func voiceStatusTrailing(for voiceCardState: StatusBarPresentation.VoiceCardState) -> some View {
        switch voiceCardState {
        case .ready:
            HStack(spacing: 5) {
                Circle()
                    .fill(palette.accent)
                    .frame(width: 6, height: 6)
                Text("Ready")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentText)
            }
        case .listening:
            Text("LIVE")
                .font(.system(size: 10, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.accent)
                )
        case .connecting, .finishing:
            Text("ACTIVE")
                .font(.system(size: 10, weight: .bold))
                .tracking(0.6)
                .foregroundStyle(palette.accentText)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.voiceIconBoxFill)
                )
        case .missingAPIKey:
            Button("Set API Key", action: onOpenSettings)
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.warningText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.warningPillFill)
                )
        case .missingMicrophonePermission:
            Button("Allow Mic", action: onOpenPermissions)
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.warningText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.warningPillFill)
                )
        case .error:
            Button("Settings", action: onOpenSettings)
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.warningText)
        }
    }

    @ViewBuilder
    private func voiceCardDetailRow(for voiceCardState: StatusBarPresentation.VoiceCardState) -> some View {
        switch voiceCardState {
        case let .ready(hotkeyDisplay):
            HStack(spacing: 6) {
                Text("Hold")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.secondaryText)
                keycapPill(hotkeyDisplay)
                Text("to speak - Gemini Live")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
            }
        case let .listening(hotkeyDisplay):
            HStack(spacing: 6) {
                Text("Release")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.secondaryText)
                keycapPill(hotkeyDisplay)
                Text("to insert at cursor")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
            }
        case .connecting:
            Text("Opening Gemini Transcribe Live session...")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.secondaryText)
        case .finishing:
            Text("Finalizing transcript and inserting text...")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.secondaryText)
        case .missingAPIKey:
            Text("Add a Gemini API key in Settings -> Voice to enable dictation.")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        case .missingMicrophonePermission:
            Text("Grant Microphone access to use push-to-talk voice typing.")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        case let .error(message):
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.warningText)
                .lineLimit(2)
        }
    }

    private func quickActionsSection(state: StatusBarPresentation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("QUICK ACTIONS")
                .font(.system(size: 10, weight: .semibold))
                .tracking(1.1)
                .foregroundStyle(palette.sectionHeader)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                Button(action: onConvertAction) {
                    HStack(spacing: 8) {
                        Text("Convert Word / Selection")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.primaryText)
                        Spacer()
                        keycapPill(state.manualConvertShortcut)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Divider()
                    .overlay(palette.divider)
                    .padding(.horizontal, 12)

                Button(action: onUndoAction) {
                    HStack(spacing: 8) {
                        Text("Undo Last Correction")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(
                                state.lastCorrectionSummary == nil ? palette.mutedText : palette.primaryText
                            )
                        Spacer()
                        if let summary = state.lastCorrectionSummary {
                            Text(summary)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.langBadgeText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(palette.langBadgeFill)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(palette.langBadgeBorder, lineWidth: 1)
                                )
                        } else {
                            Text("None")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.mutedText)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(state.lastCorrectionSummary == nil)
            }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.cardBorder, lineWidth: 1)
            )
        }
    }

    private func smartControlsSection(state: StatusBarPresentation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("SMART CONTROLS")
                .font(.system(size: 10, weight: .semibold))
                .tracking(1.1)
                .foregroundStyle(palette.sectionHeader)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Clean Auto-Learn")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.primaryText)
                        Text("Saves after 2x Shift+Delete - \(state.userWordCount) custom words")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(1)
                    }
                    Spacer()
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { coordinator.autoLearnEnabled },
                            set: { coordinator.setAutoLearnEnabled($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(palette.accent)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

                Divider()
                    .overlay(palette.divider)
                    .padding(.horizontal, 12)

                VStack(alignment: .leading, spacing: 7) {
                    if let bundleID = state.targetAppBundleID, let appName = state.targetAppDisplayName {
                        Text("This App: \(appName)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.primaryText)
                            .lineLimit(1)

                        HStack(spacing: 3) {
                            perAppSegmentButton(
                                title: "Default",
                                isSelected: state.targetAppSelection == .followGlobal,
                                action: { coordinator.setQuickPerAppMode(nil, for: bundleID) }
                            )
                            perAppSegmentButton(
                                title: "Auto",
                                isSelected: state.targetAppSelection == .automatic,
                                action: { coordinator.setQuickPerAppMode(.automatic, for: bundleID) }
                            )
                            perAppSegmentButton(
                                title: "Manual",
                                isSelected: state.targetAppSelection == .manual,
                                action: { coordinator.setQuickPerAppMode(.manual, for: bundleID) }
                            )
                            perAppSegmentButton(
                                title: "Off",
                                isSelected: state.targetAppSelection == .disabled,
                                action: { coordinator.setQuickPerAppMode(.disabled, for: bundleID) }
                            )
                        }
                        .padding(3)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(palette.segmentTrack)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.segmentTrackBorder, lineWidth: 1)
                        )
                    } else {
                        Text("This App: Switch to an app to set a rule")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.mutedText)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.cardBorder, lineWidth: 1)
            )
        }
    }

    private func perAppSegmentButton(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? palette.segmentActiveText : palette.secondaryText)
                .frame(maxWidth: .infinity)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isSelected ? palette.segmentActiveFill : Color.clear)
                        .shadow(color: isSelected ? palette.segmentActiveShadow : .clear, radius: 1.5, x: 0, y: 1)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isSelected ? palette.segmentActiveBorder : Color.clear, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func footerBar(state: StatusBarPresentation) -> some View {
        HStack {
            Button(action: onOpenSettings) {
                Text("Settings...")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.footerPrimary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(",", modifiers: .command)

            Spacer()

            Button(action: onOpenPermissions) {
                HStack(spacing: 4) {
                    if state.needsPermissionAttention {
                        Circle()
                            .fill(palette.warningText)
                            .frame(width: 6, height: 6)
                    }
                    Text("Permissions")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(palette.secondaryText)
                }
            }
            .buttonStyle(.plain)

            Spacer()

            Button(action: onQuit) {
                Text("Quit")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.secondaryText)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("q", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private func keycapPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(palette.keycapText)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(palette.keycapFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(palette.keycapBorder, lineWidth: 1)
            )
    }

    private func statusDotColor(for tone: StatusBarPresentation.StatusTone) -> Color {
        switch tone {
        case .active, .listening:
            return palette.accent
        case .warning:
            return palette.warningText
        case .inactive:
            return palette.mutedText
        }
    }
}

private struct PopoverPalette {
    let isDark: Bool

    init(colorScheme: ColorScheme) {
        self.isDark = colorScheme == .dark
    }

    var background: Color {
        isDark ? Color(red: 0.086, green: 0.118, blue: 0.161) : Color(red: 0.969, green: 0.980, blue: 0.988)
    }

    var cardFill: Color {
        isDark ? Color(red: 0.114, green: 0.153, blue: 0.208) : Color.white
    }

    var cardBorder: Color {
        isDark ? Color.white.opacity(0.08) : Color(red: 0.059, green: 0.090, blue: 0.165).opacity(0.08)
    }

    var divider: Color {
        isDark ? Color.white.opacity(0.08) : Color(red: 0.059, green: 0.090, blue: 0.165).opacity(0.08)
    }

    var primaryText: Color {
        isDark ? Color(red: 0.969, green: 0.980, blue: 0.988) : Color(red: 0.059, green: 0.090, blue: 0.165)
    }

    var secondaryText: Color {
        isDark ? Color(red: 0.580, green: 0.639, blue: 0.722) : Color(red: 0.392, green: 0.455, blue: 0.545)
    }

    var mutedText: Color {
        isDark ? Color(red: 0.392, green: 0.455, blue: 0.545) : Color(red: 0.580, green: 0.639, blue: 0.722)
    }

    var sectionHeader: Color {
        Color(red: 0.392, green: 0.455, blue: 0.545)
    }

    var footerPrimary: Color {
        isDark ? Color(red: 0.796, green: 0.835, blue: 0.882) : Color(red: 0.200, green: 0.255, blue: 0.333)
    }

    var accent: Color {
        isDark ? Color(red: 0.176, green: 0.831, blue: 0.749) : Color(red: 0.051, green: 0.580, blue: 0.533)
    }

    var accentText: Color {
        isDark ? Color(red: 0.369, green: 0.918, blue: 0.831) : Color(red: 0.059, green: 0.463, blue: 0.431)
    }

    var langBadgeFill: Color {
        isDark ? Color(red: 0.055, green: 0.188, blue: 0.267) : Color(red: 0.878, green: 0.949, blue: 0.996)
    }

    var langBadgeBorder: Color {
        isDark ? Color(red: 0.220, green: 0.741, blue: 0.973).opacity(0.28) : Color(red: 0.008, green: 0.518, blue: 0.780).opacity(0.20)
    }

    var langBadgeText: Color {
        isDark ? Color(red: 0.490, green: 0.827, blue: 0.988) : Color(red: 0.012, green: 0.412, blue: 0.631)
    }

    var segmentTrack: Color {
        isDark ? Color(red: 0.047, green: 0.075, blue: 0.114) : Color(red: 0.894, green: 0.925, blue: 0.949)
    }

    var segmentTrackBorder: Color {
        isDark ? Color.white.opacity(0.06) : Color(red: 0.059, green: 0.090, blue: 0.165).opacity(0.06)
    }

    var segmentActiveFill: Color {
        isDark ? Color(red: 0.106, green: 0.208, blue: 0.282) : Color.white
    }

    var segmentActiveBorder: Color {
        isDark ? Color(red: 0.220, green: 0.741, blue: 0.973).opacity(0.30) : Color.clear
    }

    var segmentActiveShadow: Color {
        isDark ? Color.clear : Color(red: 0.059, green: 0.090, blue: 0.165).opacity(0.10)
    }

    var segmentActiveText: Color {
        primaryText
    }

    var voiceIconBoxFill: Color {
        isDark ? Color(red: 0.055, green: 0.204, blue: 0.267) : Color(red: 0.800, green: 0.984, blue: 0.945)
    }

    var voiceActiveCardFill: Color {
        isDark ? Color(red: 0.047, green: 0.149, blue: 0.212) : Color(red: 0.929, green: 0.992, blue: 0.980)
    }

    var voiceActiveBorder: Color {
        isDark ? Color(red: 0.176, green: 0.831, blue: 0.749).opacity(0.50) : Color(red: 0.051, green: 0.580, blue: 0.533).opacity(0.45)
    }

    var keycapFill: Color {
        isDark ? Color(red: 0.051, green: 0.082, blue: 0.125) : Color(red: 0.945, green: 0.961, blue: 0.976)
    }

    var keycapBorder: Color {
        isDark ? Color(red: 0.200, green: 0.255, blue: 0.333) : Color(red: 0.796, green: 0.835, blue: 0.882)
    }

    var keycapText: Color {
        isDark ? Color(red: 0.886, green: 0.910, blue: 0.941) : Color(red: 0.059, green: 0.090, blue: 0.165)
    }

    var warningText: Color {
        isDark ? Color(red: 0.984, green: 0.749, blue: 0.141) : Color(red: 0.706, green: 0.325, blue: 0.035)
    }

    var warningCardFill: Color {
        isDark ? Color(red: 0.220, green: 0.157, blue: 0.055) : Color(red: 1.000, green: 0.976, blue: 0.922)
    }

    var warningPillFill: Color {
        isDark ? Color(red: 0.984, green: 0.749, blue: 0.141).opacity(0.16) : Color(red: 0.961, green: 0.620, blue: 0.043).opacity(0.16)
    }

    var warningBorder: Color {
        isDark ? Color(red: 0.984, green: 0.749, blue: 0.141).opacity(0.32) : Color(red: 0.851, green: 0.467, blue: 0.024).opacity(0.28)
    }
}
