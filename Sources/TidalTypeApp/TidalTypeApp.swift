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
final class TidalTypeAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var coordinator: AppCoordinator?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var popoverHostingController: NSHostingController<AnyView>?
    private var contextMenu: NSMenu?
    private var popoverGlobalMonitor: Any?
    private var popoverLocalMonitor: Any?
    private var popoverResignObserver: NSObjectProtocol?
    private var previousExternalApp: NSRunningApplication?
    private var deferredPopoverActionTask: Task<Void, Never>?
    private let statusBarIconLoader = StatusBarIconLoader()
    private var settingsWindowController: SettingsWindowController?
    private var onboardingWindowController: OnboardingWindowController?
    private var voiceHUDController: VoiceHUDController?
    private var cancellables: Set<AnyCancellable> = []
    private var startupErrorMessage: String?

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
            self.voiceHUDController = VoiceHUDController()
            bindCoordinatorState(coordinator)
        } catch {
            self.startupErrorMessage = SecretScrubber.scrub(error.localizedDescription)
        }

        setupStatusItem()
        setupPopover()
        refreshStatusItemAppearance()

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
        deferredPopoverActionTask?.cancel()
        deferredPopoverActionTask = nil
        removePopoverDismissMonitors()
        popover?.performClose(nil)
        voiceHUDController?.hide()
        coordinator?.stop()
    }

    private func bindCoordinatorState(_ coordinator: AppCoordinator) {
        coordinator.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.refreshStatusItemAppearance()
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

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
        }

        let menu = NSMenu()
        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettingsAction(_:)), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let onboardingItem = NSMenuItem(title: "Permissions & Setup...", action: #selector(openOnboardingAction(_:)), keyEquivalent: "")
        onboardingItem.target = self
        menu.addItem(onboardingItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit TidalType", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        self.contextMenu = menu
        self.statusItem = item
    }

    private func setupPopover() {
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.delegate = self

        let rootView: AnyView
        if let coordinator {
            rootView = AnyView(
                StatusBarPopoverView(
                    coordinator: coordinator,
                    startupErrorMessage: startupErrorMessage,
                    onConvertAction: { [weak self] in
                        self?.performDeferredAfterClosingPopover {
                            _ = self?.coordinator?.manualConvert()
                        }
                    },
                    onUndoAction: { [weak self] in
                        self?.performDeferredAfterClosingPopover {
                            _ = self?.coordinator?.undoLastCorrection()
                        }
                    },
                    onOpenSettings: { [weak self] in
                        self?.closePopover()
                        self?.openSettingsWindow()
                    },
                    onOpenPermissions: { [weak self] in
                        self?.closePopover()
                        self?.openOnboardingAction(nil)
                    },
                    onWarningAction: { [weak self] in
                        self?.closePopover()
                        self?.handleWarningButtonAction()
                    },
                    onQuit: {
                        NSApplication.shared.terminate(nil)
                    }
                )
            )
        } else {
            rootView = AnyView(
                VStack(alignment: .leading, spacing: 10) {
                    Text("TidalType: Unavailable")
                        .font(.headline)
                    if let startupErrorMessage {
                        Text(startupErrorMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Spacer()
                        Button("Quit") {
                            NSApplication.shared.terminate(nil)
                        }
                    }
                }
                .padding(16)
                .frame(width: 280)
            )
        }

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting

        self.popoverHostingController = hosting
        self.popover = popover
    }

    @objc private func handleStatusItemClick(_ sender: Any?) {
        _ = sender
        guard let button = statusItem?.button else { return }

        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            closePopover()
            if let contextMenu {
                contextMenu.popUp(
                    positioning: nil,
                    at: NSPoint(x: 0, y: button.bounds.height + 4),
                    in: button
                )
            }
            return
        }

        togglePopover(relativeTo: button)
    }

    private func togglePopover(relativeTo button: NSStatusBarButton) {
        guard let popover else { return }
        if popover.isShown {
            closePopover()
            return
        }

        deferredPopoverActionTask?.cancel()
        deferredPopoverActionTask = nil

        let selfBundle = Bundle.main.bundleIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.bundleIdentifier != selfBundle {
            previousExternalApp = frontmost
        }

        coordinator?.refreshStatus()
        refreshStatusItemAppearance()

        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        installPopoverDismissMonitors()
    }

    private func closePopover() {
        removePopoverDismissMonitors()
        if popover?.isShown == true {
            popover?.performClose(nil)
        }
    }

    private func resolveExternalTargetApp() -> NSRunningApplication? {
        let selfBundle = Bundle.main.bundleIdentifier
        if let lastExternal = coordinator?.lastExternalBundleIdentifier,
           !lastExternal.isEmpty,
           lastExternal != selfBundle {
            if let cached = previousExternalApp,
               !cached.isTerminated,
               cached.bundleIdentifier == lastExternal {
                return cached
            }
            return NSRunningApplication
                .runningApplications(withBundleIdentifier: lastExternal)
                .first { !$0.isTerminated }
        }
        if let cached = previousExternalApp,
           !cached.isTerminated,
           cached.bundleIdentifier != selfBundle {
            return cached
        }
        return nil
    }

    private func performDeferredAfterClosingPopover(_ action: @escaping @MainActor () -> Void) {
        deferredPopoverActionTask?.cancel()
        let targetApp = resolveExternalTargetApp()
        let selfBundle = Bundle.main.bundleIdentifier
        closePopover()

        deferredPopoverActionTask = Task { @MainActor [weak self] in
            if let targetApp, !targetApp.isTerminated {
                let targetPID = targetApp.processIdentifier
                let targetBundle = targetApp.bundleIdentifier
                NSApp.yieldActivation(to: targetApp)
                targetApp.activate()
                let deadline = ContinuousClock.now + .milliseconds(300)
                while !Task.isCancelled && ContinuousClock.now < deadline {
                    let frontmostMatches = NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID
                    let storeMatches = targetBundle == nil
                        || self?.coordinator?.perAppRuleStore.activeBundleIdentifier == targetBundle
                    if frontmostMatches && storeMatches {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(15))
                }
            } else {
                NSApp.hide(nil)
                let deadline = ContinuousClock.now + .milliseconds(300)
                while !Task.isCancelled && ContinuousClock.now < deadline {
                    if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != selfBundle {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }

            guard !Task.isCancelled else { return }
            self?.deferredPopoverActionTask = nil
            // Never run convert/undo while TidalType itself is still frontmost.
            if let selfBundle,
               NSWorkspace.shared.frontmostApplication?.bundleIdentifier == selfBundle {
                return
            }
            action()
        }
    }

    private func installPopoverDismissMonitors() {
        removePopoverDismissMonitors()

        popoverGlobalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in
                self?.closePopover()
            }
        }

        popoverLocalMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, let popover = self.popover, popover.isShown else {
                return event
            }
            if event.type == .keyDown && event.keyCode == 53 {
                self.closePopover()
                return nil
            }
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                let popoverWindow = popover.contentViewController?.view.window
                let statusButtonWindow = self.statusItem?.button?.window
                if event.window !== popoverWindow && event.window !== statusButtonWindow {
                    self.closePopover()
                }
            }
            return event
        }

        popoverResignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.closePopover()
            }
        }
    }

    private func removePopoverDismissMonitors() {
        if let monitor = popoverGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            popoverGlobalMonitor = nil
        }
        if let monitor = popoverLocalMonitor {
            NSEvent.removeMonitor(monitor)
            popoverLocalMonitor = nil
        }
        if let observer = popoverResignObserver {
            NotificationCenter.default.removeObserver(observer)
            popoverResignObserver = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        _ = notification
        if popover?.isShown != true {
            removePopoverDismissMonitors()
        }
    }

    private func refreshStatusItemAppearance() {
        guard let button = statusItem?.button else { return }
        guard let coordinator else {
            button.image = statusBarIconLoader.image(for: .warning, accessibilityDescription: "TidalType Unavailable")
            button.title = " TT"
            return
        }

        let selfBundle = Bundle.main.bundleIdentifier
        let candidateBundle = coordinator.lastExternalBundleIdentifier ?? coordinator.activeBundleIdentifier
        let targetBundle = (candidateBundle != selfBundle) ? candidateBundle : nil
        let presentedEffectiveMode = targetBundle.map {
            coordinator.perAppRuleStore.resolvedCorrectionMode(
                for: $0,
                globalMode: coordinator.correctionMode
            )
        } ?? coordinator.effectiveMode

        let presentation = StatusBarPresentation.make(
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
            targetAppDisplayName: nil,
            targetAppRuleMode: nil,
            selfBundleID: selfBundle
        )

        button.image = statusBarIconLoader.image(
            for: presentation.iconKind,
            accessibilityDescription: presentation.accessibilityDescription
        )
        button.imagePosition = .imageLeading
        button.title = presentation.statusBarTitle
    }

    private func handleWarningButtonAction() {
        guard let coordinator else { return }
        if !coordinator.accessibilityGranted {
            coordinator.refreshStatus()
            openOnboardingWindow()
        } else if !coordinator.isEventTapActive {
            coordinator.restartPipeline()
        } else {
            openOnboardingWindow()
        }
    }

    @objc private func openSettingsAction(_ sender: Any?) {
        _ = sender
        closePopover()
        openSettingsWindow()
    }

    @objc private func openOnboardingAction(_ sender: Any?) {
        _ = sender
        closePopover()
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
