import AppKit
import Combine
import KeyPipeline
import LangEngine
import LayoutKit
import SwiftUI
import TidalTypeAppCore

@MainActor
final class SettingsUIState: ObservableObject {
    @Published var draftConfig: EngineConfig
    @Published var recordingAction: HotkeyAction?
    @Published var newRuleBundleID: String = ""
    @Published var newRuleMode: CorrectionMode = .disabled
    @Published var newRulePasteboardOnRelease: Bool = false
    @Published var didManuallyEditNewRulePasteboard: Bool = false
    @Published var selectedDictionaryLanguage: Language = .english
    @Published var newDictionaryWord: String = ""
    @Published var dictionaryImportMessage: String?
    @Published var apiKeyInput: String = ""
    @Published var keychainFeedback: String?

    private weak var coordinator: AppCoordinator?
    private var hotkeyMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var recorderSession: HotkeyRecorderSession?

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        self.draftConfig = coordinator.engineConfig
    }

    func startRecordingHotkey(
        for action: HotkeyAction,
        currentBinding _: HotkeyBinding,
        onCaptured: @escaping (HotkeyBinding) -> Void
    ) {
        stopRecordingHotkey()
        coordinator?.setRecordingHotkey(true)
        recorderSession = HotkeyRecorderSession(allowsModifierOnly: action == .pushToTalk)
        recordingAction = action

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.stopRecordingHotkey()
            }
        }

        hotkeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            let mods = Self.modifiers(from: event.modifierFlags)
            if event.type == .keyDown {
                let outcome = self.recorderSession?.handleKeyDown(keyCode: event.keyCode, modifiers: mods) ?? .ignored
                switch outcome {
                case .cancelled:
                    self.stopRecordingHotkey()
                    return nil
                case let .captured(next):
                    onCaptured(next)
                    self.stopRecordingHotkey()
                    return nil
                case .pending, .ignored:
                    return event
                }
            } else if event.type == .flagsChanged {
                let outcome = self.recorderSession?.handleFlagsChanged(keyCode: event.keyCode, modifiers: mods) ?? .ignored
                switch outcome {
                case let .captured(next):
                    onCaptured(next)
                    self.stopRecordingHotkey()
                    return event
                case .cancelled:
                    self.stopRecordingHotkey()
                    return event
                case .pending, .ignored:
                    return event
                }
            }
            return event
        }
    }

    func stopRecordingHotkey() {
        if let hotkeyMonitor {
            NSEvent.removeMonitor(hotkeyMonitor)
            self.hotkeyMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
        recorderSession = nil
        recordingAction = nil
        coordinator?.setRecordingHotkey(false)
    }

    private static func modifiers(from flags: NSEvent.ModifierFlags) -> HotkeyModifiers {
        var result: HotkeyModifiers = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.function) { result.insert(.function) }
        return result
    }
}

@MainActor
final class SettingsWindowController: NSWindowController {
    private let coordinator: AppCoordinator
    private let uiState: SettingsUIState

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        self.uiState = SettingsUIState(coordinator: coordinator)
        let hostingController = NSHostingController(
            rootView: SettingsView(coordinator: coordinator, uiState: uiState)
        )
        let window = NSWindow(contentViewController: hostingController)
        window.title = "TidalType Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 680, height: 520))
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func showAndActivate() {
        coordinator.refreshStatus()
        uiState.draftConfig = coordinator.engineConfig
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct SettingsView: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var uiState: SettingsUIState

    var body: some View {
        TabView {
            GeneralSettingsTab(coordinator: coordinator)
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }

            EngineThresholdsSettingsTab(coordinator: coordinator, uiState: uiState)
                .tabItem {
                    Label("Thresholds", systemImage: "slider.horizontal.3")
                }

            HotkeysSettingsTab(coordinator: coordinator, uiState: uiState)
                .tabItem {
                    Label("Hotkeys", systemImage: "command")
                }

            PerAppRulesSettingsTab(coordinator: coordinator, uiState: uiState)
                .tabItem {
                    Label("Per-App Rules", systemImage: "app.badge")
                }

            WordlistsDictionarySettingsTab(coordinator: coordinator, uiState: uiState)
                .tabItem {
                    Label("Dictionary", systemImage: "text.book.closed")
                }

            VoiceKeychainSettingsTab(coordinator: coordinator, uiState: uiState)
                .tabItem {
                    Label("Voice & Keychain", systemImage: "mic")
                }
        }
        .padding(16)
        .frame(width: 680, height: 520)
        .onDisappear {
            uiState.stopRecordingHotkey()
        }
    }
}
