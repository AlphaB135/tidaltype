import AppKit
import Combine
import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import ServiceManagement
import SwiftUI
import TidalTypeAppCore
import UserNotifications
import VoiceKit

@main
@MainActor
final class TidalTypeAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var coordinator: AppCoordinator?
    private var statusItem: NSStatusItem?
    private let statusBarIconLoader = StatusBarIconLoader()
    private var settingsWindowController: SettingsWindowController?
    private var onboardingWindowController: OnboardingWindowController?
    private var voiceHUDController: VoiceHUDController?
    private var cancellables: Set<AnyCancellable> = []
    private var startupErrorMessage: String?
    private var isMenuRefreshScheduled = false

    private var statusSummaryItem: NSMenuItem?
    private var languageItem: NSMenuItem?
    private var voiceStatusItem: NSMenuItem?
    private var warningItem: NSMenuItem?
    private var autoModeItem: NSMenuItem?
    private var manualModeItem: NSMenuItem?
    private var disabledModeItem: NSMenuItem?
    private var undoItem: NSMenuItem?
    private var perAppSubmenuItem: NSMenuItem?
    private var perAppMenu: NSMenu?

    static func main() {
        let app = NSApplication.shared
        let delegate = TidalTypeAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = notification

        do {
            let paths = AppPaths.live()
            let settingsStore = AppSettingsStore()
            let keychainStore = AppKeychainStore()
            let launchController = SMAppServiceLaunchAtLoginController()
            let permissionChecker = SystemPermissionChecker()
            let sleepObserver = SystemWorkspaceSleepObserver()
            let notificationController = SystemUserNotificationController()

            let coordinator = try AppCoordinator(
                paths: paths,
                settingsStore: settingsStore,
                keychainStore: keychainStore,
                launchAtLoginController: launchController,
                permissionChecker: permissionChecker,
                sleepObserver: sleepObserver,
                notificationController: notificationController
            )
            self.coordinator = coordinator

            NSApplication.shared.servicesProvider = coordinator.serviceHandler
            NSUpdateDynamicServices()

            coordinator.start()
            self.voiceHUDController = VoiceHUDController(onErrorAutoDismissed: { [weak coordinator] in
                coordinator?.clearVoiceErrorIfNeeded()
            })
            bindCoordinatorState(coordinator)
        } catch {
            self.startupErrorMessage = SecretScrubber.scrub(error.localizedDescription)
        }

        setupStatusItem()
        refreshMenuState()

        let noAutoOpen = ProcessInfo.processInfo.environment["TIDALTYPE_NO_UI_AUTO_OPEN"] == "1"
        if !noAutoOpen, let coordinator {
            let needsOnboarding = !coordinator.settingsStore.hasCompletedOnboarding || !coordinator.accessibilityGranted
            if needsOnboarding {
                openOnboardingWindow()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        _ = notification
        voiceHUDController?.hide()
        coordinator?.stop()
    }

    private func bindCoordinatorState(_ coordinator: AppCoordinator) {
        coordinator.objectWillChange
            .sink { [weak self] _ in
                guard let self else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self.scheduleMenuRefresh()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.scheduleMenuRefresh()
                    }
                }
            }
            .store(in: &cancellables)

        coordinator.$voiceState
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newState in
                self?.voiceHUDController?.update(for: newState)
            }
            .store(in: &cancellables)
    }

    private func scheduleMenuRefresh() {
        guard !isMenuRefreshScheduled else { return }
        isMenuRefreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isMenuRefreshScheduled = false
            self.refreshMenuState()
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self

        let summary = NSMenuItem(title: "TidalType: Starting", action: nil, keyEquivalent: "")
        summary.isEnabled = false
        menu.addItem(summary)
        self.statusSummaryItem = summary

        let lang = NSMenuItem(title: "Input Source: EN", action: nil, keyEquivalent: "")
        lang.isEnabled = false
        menu.addItem(lang)
        self.languageItem = lang

        let voice = NSMenuItem(title: "Voice Typing: Ready", action: nil, keyEquivalent: "")
        voice.isEnabled = false
        menu.addItem(voice)
        self.voiceStatusItem = voice

        let warning = NSMenuItem(
            title: "Accessibility Permission Required...",
            action: #selector(openOnboardingAction(_:)),
            keyEquivalent: ""
        )
        warning.target = self
        warning.isHidden = true
        menu.addItem(warning)
        self.warningItem = warning

        menu.addItem(.separator())

        let autoItem = NSMenuItem(title: "Automatic", action: #selector(selectAutomaticMode(_:)), keyEquivalent: "")
        autoItem.target = self
        menu.addItem(autoItem)
        self.autoModeItem = autoItem

        let manualItem = NSMenuItem(title: "Manual Only", action: #selector(selectManualMode(_:)), keyEquivalent: "")
        manualItem.target = self
        menu.addItem(manualItem)
        self.manualModeItem = manualItem

        let disabledItem = NSMenuItem(title: "Disabled", action: #selector(selectDisabledMode(_:)), keyEquivalent: "")
        disabledItem.target = self
        menu.addItem(disabledItem)
        self.disabledModeItem = disabledItem

        let cycleItem = NSMenuItem(title: "Cycle Mode", action: #selector(cycleModeAction(_:)), keyEquivalent: "")
        cycleItem.target = self
        menu.addItem(cycleItem)

        menu.addItem(.separator())

        let convertItem = NSMenuItem(title: "Convert Selection / Word", action: #selector(manualConvertAction(_:)), keyEquivalent: "")
        convertItem.target = self
        menu.addItem(convertItem)

        let undoItem = NSMenuItem(title: "Undo Last Correction", action: #selector(undoLastCorrectionAction(_:)), keyEquivalent: "")
        undoItem.target = self
        menu.addItem(undoItem)
        self.undoItem = undoItem

        let perAppMenu = NSMenu()
        let perAppItem = NSMenuItem(title: "Per-App Rule", action: nil, keyEquivalent: "")
        perAppItem.submenu = perAppMenu
        menu.addItem(perAppItem)
        self.perAppSubmenuItem = perAppItem
        self.perAppMenu = perAppMenu

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettingsAction(_:)), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let onboardingItem = NSMenuItem(title: "Permissions & Setup...", action: #selector(openOnboardingAction(_:)), keyEquivalent: "")
        onboardingItem.target = self
        menu.addItem(onboardingItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit TidalType", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    func menuWillOpen(_ menu: NSMenu) {
        _ = menu
        guard let coordinator else { return }
        coordinator.clearVoiceErrorIfNeeded()
        coordinator.refreshStatus()
        if coordinator.accessibilityGranted && !coordinator.isEventTapActive {
            _ = coordinator.recoverEventTapIfNeeded()
        }
        refreshMenuState()
    }

    private func refreshMenuState() {
        guard let coordinator else {
            statusItem?.button?.title = "TT"
            statusSummaryItem?.title = startupErrorMessage ?? "TidalType: Unavailable"
            return
        }

        let modeTitle: String
        switch coordinator.effectiveMode {
        case .automatic:
            modeTitle = "Automatic"
        case .manual:
            modeTitle = "Manual"
        case .disabled:
            modeTitle = "Disabled"
        }

        let langTag = coordinator.currentLanguage == .thai ? "TH" : "EN"
        let hasWarning = !coordinator.accessibilityGranted || !coordinator.isEventTapActive
        let iconKind: StatusBarIconKind
        let statusTitle: String
        let accessibilityDesc: String

        switch coordinator.voiceState {
        case .connecting:
            iconKind = .listening
            statusTitle = " \(langTag) (Voice)"
            accessibilityDesc = "TidalType Voice Connecting"
        case .listening:
            iconKind = .listening
            statusTitle = " \(langTag) (Rec)"
            accessibilityDesc = "TidalType Voice Listening"
        case .finishing:
            iconKind = .listening
            statusTitle = " \(langTag) (Voice)"
            accessibilityDesc = "TidalType Voice Finishing"
        case .idle, .error:
            if hasWarning {
                iconKind = .warning
            } else if coordinator.effectiveMode == .disabled {
                iconKind = .disabled
            } else {
                iconKind = .idle
            }
            statusTitle = " \(langTag)"
            accessibilityDesc = "TidalType"
        }

        if let button = statusItem?.button {
            button.image = statusBarIconLoader.image(for: iconKind, accessibilityDescription: accessibilityDesc)
            button.imagePosition = .imageLeading
            button.title = statusTitle
        }

        let tapLabel = coordinator.isEventTapActive ? "Active" : "Tap Inactive"
        statusSummaryItem?.title = "Mode: \(modeTitle) (\(tapLabel))"
        languageItem?.title = "Input Source: \(coordinator.currentLanguage == .thai ? "Thai" : "English")"
        voiceStatusItem?.title = voiceMenuLabel(for: coordinator)
        warningItem?.isHidden = !hasWarning
        if !coordinator.accessibilityGranted {
            warningItem?.title = "Grant Accessibility Permission..."
        } else if !coordinator.isEventTapActive {
            warningItem?.title = "Restart Input Monitor..."
        }

        autoModeItem?.state = coordinator.correctionMode == .automatic ? .on : .off
        manualModeItem?.state = coordinator.correctionMode == .manual ? .on : .off
        disabledModeItem?.state = coordinator.correctionMode == .disabled ? .on : .off

        if let summary = coordinator.lastCorrectionSummary {
            undoItem?.title = "Undo Last Correction (\(summary))"
        } else {
            undoItem?.title = "Undo Last Correction"
        }

        rebuildPerAppSubmenu(coordinator)
    }

    private func voiceMenuLabel(for coordinator: AppCoordinator) -> String {
        switch coordinator.voiceState {
        case .idle:
            if !coordinator.hasStoredAPIKey {
                return "Voice Typing: API Key Not Set"
            }
            if coordinator.microphoneStatus != .authorized {
                return "Voice Typing: Microphone Permission Needed"
            }
            return HotkeyDisplayCopy.menuVoiceReadyLabel(
                pushToTalkBinding: coordinator.hotkeyBindings[.pushToTalk] ?? .defaultPushToTalk
            )
        case .connecting:
            return "Voice Typing: Connecting..."
        case .listening:
            return "Voice Typing: Listening"
        case .finishing:
            return "Voice Typing: Finishing..."
        case let .error(message):
            return "Voice Typing: Error (\(message))"
        }
    }

    private func rebuildPerAppSubmenu(_ coordinator: AppCoordinator) {
        guard let perAppMenu, let perAppSubmenuItem else { return }
        perAppMenu.removeAllItems()

        let targetBundle = coordinator.lastExternalBundleIdentifier ?? coordinator.activeBundleIdentifier
        guard let targetBundle, !targetBundle.isEmpty else {
            perAppSubmenuItem.title = "Per-App Rule (No Active App)"
            let noneItem = NSMenuItem(title: "Switch to another app first", action: nil, keyEquivalent: "")
            noneItem.isEnabled = false
            perAppMenu.addItem(noneItem)
            return
        }

        perAppSubmenuItem.title = "Rule for \(targetBundle)"
        let currentRuleMode = coordinator.perAppRuleStore.rule(forBundleIdentifier: targetBundle)?.correctionMode

        let options: [(String, CorrectionMode?)] = [
            ("Follow Global Mode", nil),
            ("Automatic", .automatic),
            ("Manual Only", .manual),
            ("Disabled", .disabled),
        ]

        for (title, mode) in options {
            let item = NSMenuItem(title: title, action: #selector(applyQuickPerAppRule(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = QuickPerAppRuleSelection(bundleIdentifier: targetBundle, mode: mode)
            item.state = (currentRuleMode == mode) ? .on : .off
            perAppMenu.addItem(item)
        }
    }

    @objc private func selectAutomaticMode(_ sender: Any?) {
        coordinator?.setCorrectionMode(.automatic)
    }

    @objc private func selectManualMode(_ sender: Any?) {
        coordinator?.setCorrectionMode(.manual)
    }

    @objc private func selectDisabledMode(_ sender: Any?) {
        coordinator?.setCorrectionMode(.disabled)
    }

    @objc private func cycleModeAction(_ sender: Any?) {
        coordinator?.cycleCorrectionMode()
    }

    @objc private func manualConvertAction(_ sender: Any?) {
        _ = coordinator?.manualConvert()
    }

    @objc private func undoLastCorrectionAction(_ sender: Any?) {
        _ = coordinator?.undoLastCorrection()
    }

    @objc private func applyQuickPerAppRule(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? QuickPerAppRuleSelection else { return }
        coordinator?.setQuickPerAppMode(selection.mode, for: selection.bundleIdentifier)
    }

    @objc private func openSettingsAction(_ sender: Any?) {
        openSettingsWindow()
    }

    @objc private func openOnboardingAction(_ sender: Any?) {
        if let coordinator {
            if !coordinator.accessibilityGranted {
                coordinator.refreshStatus()
            } else if !coordinator.isEventTapActive {
                coordinator.restartPipeline()
            } else {
                coordinator.refreshStatus()
            }
        }
        openOnboardingWindow()
    }

    private func openSettingsWindow() {
        guard let coordinator else { return }
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(coordinator: coordinator)
        }
        settingsWindowController?.showAndActivate()
    }

    private func openOnboardingWindow() {
        guard let coordinator else { return }
        if onboardingWindowController == nil {
            onboardingWindowController = OnboardingWindowController(coordinator: coordinator)
        }
        onboardingWindowController?.showAndActivate()
    }
}

private final class QuickPerAppRuleSelection: NSObject {
    let bundleIdentifier: String
    let mode: CorrectionMode?

    init(bundleIdentifier: String, mode: CorrectionMode?) {
        self.bundleIdentifier = bundleIdentifier
        self.mode = mode
    }
}
