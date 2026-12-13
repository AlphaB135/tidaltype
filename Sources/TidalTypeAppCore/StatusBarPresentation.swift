import AppKit
import AVFoundation
import Foundation
import KeyPipeline
import LayoutKit
import VoiceKit

public enum StatusBarIconKind: String, Equatable, Sendable {
    case idle = "MenuBarIdle"
    case listening = "MenuBarListening"
    case disabled = "MenuBarDisabled"
    case warning = "MenuBarWarning"

    public var fallbackSymbolName: String {
        switch self {
        case .idle:
            return "keyboard"
        case .listening:
            return "waveform"
        case .disabled:
            return "keyboard.badge.ellipsis"
        case .warning:
            return "exclamationmark.triangle"
        }
    }
}

public struct StatusBarPresentation: Equatable, Sendable {
    public enum StatusTone: Equatable, Sendable {
        case active
        case listening
        case warning
        case inactive
    }

    public enum VoiceCardState: Equatable, Sendable {
        case ready(hotkeyDisplay: String)
        case missingAPIKey
        case missingMicrophonePermission
        case connecting
        case listening(hotkeyDisplay: String)
        case finishing
        case error(String)
    }

    public enum PerAppQuickSelection: Equatable, Sendable {
        case followGlobal
        case automatic
        case manual
        case disabled

        public var correctionModeOverride: CorrectionMode? {
            switch self {
            case .followGlobal:
                return nil
            case .automatic:
                return .automatic
            case .manual:
                return .manual
            case .disabled:
                return .disabled
            }
        }

        public init(ruleMode: CorrectionMode?) {
            switch ruleMode {
            case nil:
                self = .followGlobal
            case .automatic:
                self = .automatic
            case .manual:
                self = .manual
            case .disabled:
                self = .disabled
            }
        }
    }

    public let iconKind: StatusBarIconKind
    public let statusBarTitle: String
    public let accessibilityDescription: String
    public let languageTag: String
    public let headerStatusText: String
    public let headerStatusTone: StatusTone
    public let warningBannerTitle: String?
    public let warningActionTitle: String?
    public let voiceCardState: VoiceCardState
    public let manualConvertShortcut: String
    public let lastCorrectionSummary: String?
    public let autoLearnEnabled: Bool
    public let userWordCount: Int
    public let targetAppBundleID: String?
    public let targetAppDisplayName: String?
    public let targetAppSelection: PerAppQuickSelection
    public let needsPermissionAttention: Bool

    public static func make(
        effectiveMode: CorrectionMode,
        currentLanguage: Language,
        accessibilityGranted: Bool,
        isEventTapActive: Bool,
        microphoneStatus: AVAuthorizationStatus,
        hasStoredAPIKey: Bool,
        voiceState: VoiceSessionState,
        pushToTalkBinding: HotkeyBinding,
        manualConvertBinding: HotkeyBinding,
        lastCorrectionSummary: String?,
        autoLearnEnabled: Bool,
        userWordCount: Int,
        targetAppBundleID: String?,
        targetAppDisplayName: String?,
        targetAppRuleMode: CorrectionMode?,
        selfBundleID: String? = Bundle.main.bundleIdentifier
    ) -> StatusBarPresentation {
        let langTag = currentLanguage == .thai ? "TH" : "EN"
        let hasWarning = !accessibilityGranted || !isEventTapActive
        let pttDisplay = HotkeyFormatter.format(pushToTalkBinding)
        let manualDisplay = HotkeyFormatter.format(manualConvertBinding)

        let iconKind: StatusBarIconKind
        let statusBarTitle: String
        let accessibilityDescription: String
        let headerStatusText: String
        let headerStatusTone: StatusTone
        let voiceCardState: VoiceCardState

        switch voiceState {
        case .connecting:
            iconKind = .listening
            statusBarTitle = " \(langTag) (Voice)"
            accessibilityDescription = "TidalType Voice Connecting"
            headerStatusText = "Connecting to Gemini Live..."
            headerStatusTone = .listening
            voiceCardState = .connecting
        case .listening:
            iconKind = .listening
            statusBarTitle = " \(langTag) (Rec)"
            accessibilityDescription = "TidalType Voice Listening"
            headerStatusText = "Listening - Gemini Live"
            headerStatusTone = .listening
            voiceCardState = .listening(hotkeyDisplay: pttDisplay)
        case .finishing:
            iconKind = .listening
            statusBarTitle = " \(langTag) (Voice)"
            accessibilityDescription = "TidalType Voice Transcribing"
            headerStatusText = "Transcribing audio..."
            headerStatusTone = .listening
            voiceCardState = .finishing
        case let .error(message):
            iconKind = hasWarning ? .warning : (effectiveMode == .disabled ? .disabled : .idle)
            statusBarTitle = " \(langTag)"
            accessibilityDescription = "TidalType Voice Error"
            headerStatusText = hasWarning
                ? (!accessibilityGranted ? "Accessibility Permission Needed" : "Input Monitor Inactive")
                : "Voice Error"
            headerStatusTone = .warning
            voiceCardState = .error(message)
        case .idle:
            if hasWarning {
                iconKind = .warning
                headerStatusText = !accessibilityGranted ? "Accessibility Permission Needed" : "Input Monitor Inactive"
                headerStatusTone = .warning
            } else if effectiveMode == .disabled {
                iconKind = .disabled
                headerStatusText = "Paused - Off"
                headerStatusTone = .inactive
            } else if effectiveMode == .manual {
                iconKind = .idle
                headerStatusText = "Manual Mode - Event Tap OK"
                headerStatusTone = .active
            } else {
                iconKind = .idle
                headerStatusText = "Active - Event Tap OK"
                headerStatusTone = .active
            }
            statusBarTitle = " \(langTag)"
            accessibilityDescription = "TidalType"

            if !hasStoredAPIKey {
                voiceCardState = .missingAPIKey
            } else if microphoneStatus != .authorized {
                voiceCardState = .missingMicrophonePermission
            } else {
                voiceCardState = .ready(hotkeyDisplay: pttDisplay)
            }
        }

        let warningBannerTitle: String?
        let warningActionTitle: String?
        if !accessibilityGranted {
            warningBannerTitle = "Accessibility Permission Needed"
            warningActionTitle = "Grant Accessibility Permission..."
        } else if !isEventTapActive {
            warningBannerTitle = "Input Monitor Inactive"
            warningActionTitle = "Restart Input Monitor"
        } else {
            warningBannerTitle = nil
            warningActionTitle = nil
        }

        let normalizedSelfBundle = selfBundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBundleID = targetAppBundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedBundleID: String?
        if let cleanBundleID, !cleanBundleID.isEmpty, cleanBundleID != normalizedSelfBundle {
            resolvedBundleID = cleanBundleID
        } else {
            resolvedBundleID = nil
        }
        let resolvedDisplayName: String? = resolvedBundleID.map { bundleID in
            let trimmedName = targetAppDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmedName.isEmpty ? Self.fallbackAppName(forBundleIdentifier: bundleID) : trimmedName
        }

        return StatusBarPresentation(
            iconKind: iconKind,
            statusBarTitle: statusBarTitle,
            accessibilityDescription: accessibilityDescription,
            languageTag: langTag,
            headerStatusText: headerStatusText,
            headerStatusTone: headerStatusTone,
            warningBannerTitle: warningBannerTitle,
            warningActionTitle: warningActionTitle,
            voiceCardState: voiceCardState,
            manualConvertShortcut: manualDisplay,
            lastCorrectionSummary: lastCorrectionSummary,
            autoLearnEnabled: autoLearnEnabled,
            userWordCount: max(0, userWordCount),
            targetAppBundleID: resolvedBundleID,
            targetAppDisplayName: resolvedDisplayName,
            targetAppSelection: PerAppQuickSelection(ruleMode: targetAppRuleMode),
            needsPermissionAttention: !accessibilityGranted || microphoneStatus != .authorized
        )
    }

    public static func fallbackAppName(forBundleIdentifier bundleID: String) -> String {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Current App" }
        let lastSegment = trimmed.split(separator: ".").last.map(String.init) ?? trimmed
        if lastSegment.isEmpty { return trimmed }
        if lastSegment == lastSegment.lowercased() {
            return lastSegment.prefix(1).uppercased() + lastSegment.dropFirst()
        }
        return lastSegment
    }
}

@MainActor
public final class StatusBarIconLoader {
    public static let iconPointSize = NSSize(width: 18, height: 18)

    private var cache: [StatusBarIconKind: NSImage] = [:]
    private let searchDirectories: [URL]

    public init(bundle: Bundle = .main, extraSearchDirectories: [URL] = []) {
        var dirs: [URL] = []
        if let resourceURL = bundle.resourceURL {
            dirs.append(resourceURL.appendingPathComponent("Icons/MenuBar", isDirectory: true))
        }
        dirs.append(contentsOf: extraSearchDirectories)
        let cwdIcons = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("Resources/Icons/MenuBar", isDirectory: true)
        dirs.append(cwdIcons)
        self.searchDirectories = dirs
    }

    public func image(for kind: StatusBarIconKind, accessibilityDescription: String) -> NSImage? {
        if kind == .warning {
            let symbol = NSImage(
                systemSymbolName: kind.fallbackSymbolName,
                accessibilityDescription: accessibilityDescription
            )
            symbol?.isTemplate = true
            return symbol
        }

        if let cached = cache[kind] {
            cached.accessibilityDescription = accessibilityDescription
            return cached
        }

        if let loaded = loadMultiScaleTemplateImage(baseName: kind.rawValue, accessibilityDescription: accessibilityDescription) {
            cache[kind] = loaded
            return loaded
        }

        let fallback = NSImage(
            systemSymbolName: kind.fallbackSymbolName,
            accessibilityDescription: accessibilityDescription
        )
        fallback?.isTemplate = true
        return fallback
    }

    public func loadMultiScaleTemplateImage(baseName: String, accessibilityDescription: String) -> NSImage? {
        let fm = FileManager.default
        for directory in searchDirectories {
            var isDir = ObjCBool(false)
            guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            var reps: [NSBitmapImageRep] = []
            for suffix in ["", "@2x", "@3x"] {
                let fileURL = directory.appendingPathComponent("\(baseName)\(suffix).png")
                guard fm.fileExists(atPath: fileURL.path),
                      let data = try? Data(contentsOf: fileURL),
                      let rep = NSBitmapImageRep(data: data) else {
                    continue
                }
                rep.size = Self.iconPointSize
                reps.append(rep)
            }

            if !reps.isEmpty {
                let image = NSImage(size: Self.iconPointSize)
                for rep in reps {
                    image.addRepresentation(rep)
                }
                image.isTemplate = true
                image.accessibilityDescription = accessibilityDescription
                return image
            }
        }
        return nil
    }
}
