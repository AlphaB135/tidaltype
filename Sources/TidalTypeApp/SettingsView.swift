import AppKit
import Combine
import KeyPipeline
import LangEngine
import LayoutKit
import SwiftUI
import TidalTypeAppCore

private final class HotkeyRecorderCleanupBox: @unchecked Sendable {
    private let lock = NSLock()
    private var hotkeyMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var activeRecording = false
    private weak var hotkeyRegistry: HotkeyRegistry?

    var isActive: Bool {
        lock.withLock { activeRecording || hotkeyMonitor != nil || resignActiveObserver != nil }
    }

    func store(
        monitor: Any?,
        resignObserver: NSObjectProtocol?,
        hotkeyRegistry: HotkeyRegistry?
    ) {
        let previous: (monitor: Any?, observer: NSObjectProtocol?) = lock.withLock {
            let oldMonitor = hotkeyMonitor
            let oldObserver = resignActiveObserver
            hotkeyMonitor = monitor
            resignActiveObserver = resignObserver
            self.hotkeyRegistry = hotkeyRegistry
            activeRecording = true
            return (oldMonitor, oldObserver)
        }

        Self.remove(monitor: previous.monitor, observer: previous.observer)
    }

    func cleanup() {
        let previous: (monitor: Any?, observer: NSObjectProtocol?, registry: HotkeyRegistry?) = lock.withLock {
            let oldMonitor = hotkeyMonitor
            let oldObserver = resignActiveObserver
            let registry = activeRecording ? hotkeyRegistry : nil
            hotkeyMonitor = nil
            resignActiveObserver = nil
            hotkeyRegistry = nil
            activeRecording = false
            return (oldMonitor, oldObserver, registry)
        }

        Self.remove(monitor: previous.monitor, observer: previous.observer)
        previous.registry?.setRecordingHotkey(false)
    }

    private static func remove(monitor: Any?, observer: NSObjectProtocol?) {
        guard monitor != nil || observer != nil else { return }
        if Thread.isMainThread {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let observer { NotificationCenter.default.removeObserver(observer) }
        } else {
            nonisolated(unsafe) let detachedMonitor = monitor
            nonisolated(unsafe) let detachedObserver = observer
            DispatchQueue.main.async {
                if let detachedMonitor { NSEvent.removeMonitor(detachedMonitor) }
                if let detachedObserver { NotificationCenter.default.removeObserver(detachedObserver) }
            }
        }
    }

    deinit {
        cleanup()
    }
}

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
    @Published var isImportingDictionary: Bool = false
    @Published var apiKeyInput: String = ""
    @Published var keychainFeedback: String?

    private weak var coordinator: AppCoordinator?
    private let cleanupBox = HotkeyRecorderCleanupBox()
    private var recorderSession: HotkeyRecorderSession?

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        self.draftConfig = coordinator.engineConfig
    }

    deinit {
        cleanupBox.cleanup()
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

        let resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.stopRecordingHotkey()
            }
        }

        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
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
                    return nil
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

        cleanupBox.store(
            monitor: monitor,
            resignObserver: resignObserver,
            hotkeyRegistry: coordinator?.hotkeyRegistry
        )
    }

    func stopRecordingHotkey() {
        let wasRecording = (recordingAction != nil) || cleanupBox.isActive
        cleanupBox.cleanup()
        recorderSession = nil
        if recordingAction != nil {
            recordingAction = nil
        }
        if wasRecording {
            coordinator?.setRecordingHotkey(false)
        }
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
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let coordinator: AppCoordinator
    private let uiState: SettingsUIState
    private var permissionPollTask: Task<Void, Never>?
    private var permissionPollGeneration: UInt64 = 0
    private var lastObservedAccessibilityGranted: Bool

    private var needsPermissionPolling: Bool {
        !coordinator.accessibilityGranted
            || !coordinator.isEventTapActive
            || coordinator.microphoneStatus != .authorized
    }

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        self.uiState = SettingsUIState(coordinator: coordinator)
        self.lastObservedAccessibilityGranted = coordinator.accessibilityGranted
        let hostingController = NSHostingController(
            rootView: SettingsView(coordinator: coordinator, uiState: uiState)
        )
        let window = NSWindow(contentViewController: hostingController)
        window.title = "TidalType Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 680, height: 520))
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        permissionPollTask?.cancel()
    }

    func showAndActivate() {
        coordinator.refreshStatus()
        lastObservedAccessibilityGranted = coordinator.accessibilityGranted
        uiState.draftConfig = coordinator.engineConfig
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startPermissionPollingIfNeeded()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        _ = notification
        coordinator.refreshStatus()
        lastObservedAccessibilityGranted = coordinator.accessibilityGranted
        if coordinator.accessibilityGranted && !coordinator.isEventTapActive {
            _ = coordinator.recoverEventTapIfNeeded()
        }
        startPermissionPollingIfNeeded()
    }

    func windowDidResignKey(_ notification: Notification) {
        _ = notification
        uiState.stopRecordingHotkey()
    }

    func windowWillClose(_ notification: Notification) {
        _ = notification
        uiState.stopRecordingHotkey()
        stopPermissionPolling()
    }

    private func startPermissionPollingIfNeeded() {
        guard needsPermissionPolling, window?.isVisible == true else {
            stopPermissionPolling()
            return
        }
        guard permissionPollTask == nil else { return }
        permissionPollGeneration &+= 1
        let generation = permissionPollGeneration
        permissionPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled,
                      let self,
                      self.permissionPollGeneration == generation,
                      self.window?.isVisible == true else {
                    break
                }
                self.coordinator.refreshStatus()
                let isTrusted = self.coordinator.accessibilityGranted
                let newlyTrusted = !self.lastObservedAccessibilityGranted && isTrusted
                self.lastObservedAccessibilityGranted = isTrusted
                if newlyTrusted && !self.coordinator.isEventTapActive {
                    _ = self.coordinator.recoverEventTapIfNeeded()
                }
                if !self.needsPermissionPolling {
                    break
                }
            }
            if let self, self.permissionPollGeneration == generation {
                self.permissionPollTask = nil
            }
        }
    }

    private func stopPermissionPolling() {
        permissionPollGeneration &+= 1
        permissionPollTask?.cancel()
        permissionPollTask = nil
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
