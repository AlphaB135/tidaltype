import AppKit
import AVFoundation
import Combine
import SwiftUI
import TidalTypeAppCore

@MainActor
final class OnboardingUIState: ObservableObject {
    @Published var importSummary: String?
    @Published var isImporting: Bool = false
}

@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    private let coordinator: AppCoordinator
    private let uiState = OnboardingUIState()
    private var permissionPollTask: Task<Void, Never>?
    private var permissionPollGeneration: UInt64 = 0
    private var lastObservedAccessibilityGranted: Bool
    private var lastObservedMicAuthorized: Bool

    private var needsSetupPolling: Bool {
        !coordinator.accessibilityGranted
            || !coordinator.isEventTapActive
            || coordinator.microphoneStatus != .authorized
            || !coordinator.installedLanguages.thai
            || !coordinator.installedLanguages.english
    }

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        self.lastObservedAccessibilityGranted = coordinator.accessibilityGranted
        self.lastObservedMicAuthorized = (coordinator.microphoneStatus == .authorized)
        let placeholderView = OnboardingView(
            coordinator: coordinator,
            uiState: uiState,
            onReassertFocus: {},
            onFinish: {}
        )
        let hostingController = NSHostingController(rootView: placeholderView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "TidalType Setup"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 540, height: 500))
        window.center()
        super.init(window: window)
        window.delegate = self

        hostingController.rootView = OnboardingView(
            coordinator: coordinator,
            uiState: uiState,
            onReassertFocus: { [weak self] in
                self?.reassertWindowFront()
            },
            onFinish: { [weak self] in
                self?.stopPermissionPolling()
                self?.window?.close()
            }
        )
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
        lastObservedMicAuthorized = (coordinator.microphoneStatus == .authorized)
        showWindow(nil)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startPermissionPollingIfNeeded()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        _ = notification
        coordinator.refreshStatus()
        lastObservedAccessibilityGranted = coordinator.accessibilityGranted
        lastObservedMicAuthorized = (coordinator.microphoneStatus == .authorized)
        if coordinator.accessibilityGranted && !coordinator.isEventTapActive {
            _ = coordinator.recoverEventTapIfNeeded()
        }
        startPermissionPollingIfNeeded()
    }

    func windowWillClose(_ notification: Notification) {
        _ = notification
        stopPermissionPolling()
    }

    private func reassertWindowFront() {
        guard let window, window.isVisible else { return }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func startPermissionPollingIfNeeded() {
        guard needsSetupPolling, window?.isVisible == true else {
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
                let isMicAuthorized = self.coordinator.microphoneStatus == .authorized
                let newlyTrusted = !self.lastObservedAccessibilityGranted && isTrusted
                let newlyMicAuthorized = !self.lastObservedMicAuthorized && isMicAuthorized
                self.lastObservedAccessibilityGranted = isTrusted
                self.lastObservedMicAuthorized = isMicAuthorized
                if newlyTrusted && !self.coordinator.isEventTapActive {
                    _ = self.coordinator.recoverEventTapIfNeeded()
                }
                if newlyTrusted || newlyMicAuthorized {
                    self.reassertWindowFront()
                }
                if !self.needsSetupPolling {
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

struct OnboardingView: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var uiState: OnboardingUIState
    let onReassertFocus: () -> Void
    let onFinish: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("TidalType Permissions & Setup")
                    .font(.title2)
                    .fontWeight(.semibold)
                Text("Grant system permissions and confirm Thai/English keyboard layouts so typing correction and push-to-talk voice input operate reliably.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                PermissionRow(
                    title: "Accessibility",
                    detail: "Required for monitoring layout mistakes and replacing typed words. Toggle TidalType on in System Settings.",
                    isGranted: coordinator.accessibilityGranted,
                    statusLabel: coordinator.accessibilityGranted ? "Granted" : "Not Granted"
                ) {
                    Button("Prompt") {
                        coordinator.requestAccessibilityPrompt()
                        if !coordinator.accessibilityGranted {
                            coordinator.permissionChecker.openAccessibilitySettings()
                        }
                    }
                    if coordinator.accessibilityGranted {
                        Button("Open Settings") {
                            coordinator.permissionChecker.openAccessibilitySettings()
                        }
                    } else {
                        Button("Open Settings") {
                            coordinator.requestAccessibilityPrompt()
                            coordinator.permissionChecker.openAccessibilitySettings()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                PermissionRow(
                    title: "Microphone",
                    detail: HotkeyDisplayCopy.onboardingMicrophoneDetail(
                        pushToTalkBinding: coordinator.hotkeyBindings[.pushToTalk] ?? .defaultPushToTalk
                    ),
                    isGranted: coordinator.microphoneStatus == .authorized,
                    statusLabel: microphoneStatusText
                ) {
                    if coordinator.microphoneStatus == .notDetermined {
                        Button("Request Access") {
                            Task {
                                await coordinator.requestMicrophoneAccess()
                                onReassertFocus()
                            }
                        }
                    }
                    Button("Open Settings") {
                        coordinator.permissionChecker.openMicrophoneSettings()
                    }
                }

                PermissionRow(
                    title: "Thai & English Input Sources",
                    detail: "Both Thai and English keyboard layouts must be enabled in macOS.",
                    isGranted: coordinator.installedLanguages.thai && coordinator.installedLanguages.english,
                    statusLabel: inputSourcesText
                ) {
                    Button("Keyboard Settings") {
                        coordinator.permissionChecker.openKeyboardInputSourcesSettings()
                    }
                }
            }

            GroupBox("Custom Word Lists (Optional)") {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Import .txt word list files (e.g. user.en.txt, user.th.txt) or a folder (read-only) to preload personal Thai and English vocabulary.")
                            .font(.callout)
                        if let summary = uiState.importSummary {
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button(uiState.isImporting ? "Importing..." : "Import Word List...") {
                        let urls = WordListImportPanel.selectURLs()
                        guard !urls.isEmpty else { return }
                        uiState.isImporting = true
                        Task { @MainActor in
                            defer { uiState.isImporting = false }
                            let report = await coordinator.importUserDictionariesAsync(from: urls)
                            uiState.importSummary = report?.summaryText ?? coordinator.statusMessage
                        }
                    }
                    .disabled(uiState.isImporting)
                }
                .padding(6)
            }

            Spacer()

            HStack {
                Button("Refresh Status") {
                    coordinator.refreshStatus()
                    if coordinator.accessibilityGranted && !coordinator.isEventTapActive {
                        _ = coordinator.recoverEventTapIfNeeded()
                    }
                }
                Spacer()
                if coordinator.accessibilityGranted {
                    Button("Done") {
                        coordinator.settingsStore.hasCompletedOnboarding = true
                        coordinator.restartPipeline()
                        onFinish()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Close for Now") {
                        onFinish()
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 540, height: 500)
    }

    private var microphoneStatusText: String {
        switch coordinator.microphoneStatus {
        case .authorized:
            return "Granted"
        case .notDetermined:
            return "Not Requested"
        case .denied:
            return "Denied"
        case .restricted:
            return "Restricted"
        @unknown default:
            return "Unknown"
        }
    }

    private var inputSourcesText: String {
        let th = coordinator.installedLanguages.thai ? "TH Ready" : "Missing TH"
        let en = coordinator.installedLanguages.english ? "EN Ready" : "Missing EN"
        return "\(en), \(th)"
    }
}

private struct PermissionRow<Actions: View>: View {
    let title: String
    let detail: String
    let isGranted: Bool
    let statusLabel: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: isGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.title3)
                .foregroundStyle(isGranted ? Color.green : Color.orange)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(title)
                        .fontWeight(.medium)
                    Text(statusLabel)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(isGranted ? Color.green.opacity(0.15) : Color.orange.opacity(0.15))
                        .clipShape(Capsule())
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 8) {
                actions()
            }
        }
    }
}
