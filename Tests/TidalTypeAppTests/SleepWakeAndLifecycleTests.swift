import AVFoundation
import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import Testing
@testable import TidalTypeAppCore
import VoiceKit

private final class MockSleepObserver: WorkspaceSleepObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var willSleep: (@Sendable () -> Void)?
    private var didWake: (@Sendable () -> Void)?
    private(set) var isObserving = false

    func startObserving(
        onWillSleep: @escaping @Sendable () -> Void,
        onDidWake: @escaping @Sendable () -> Void
    ) {
        lock.lock()
        willSleep = onWillSleep
        didWake = onDidWake
        isObserving = true
        lock.unlock()
    }

    func stopObserving() {
        lock.lock()
        willSleep = nil
        didWake = nil
        isObserving = false
        lock.unlock()
    }

    func triggerSleep() {
        lock.lock()
        let cb = willSleep
        lock.unlock()
        cb?()
    }

    func triggerWake() {
        lock.lock()
        let cb = didWake
        lock.unlock()
        cb?()
    }
}

private final class MockLaunchAtLoginController: LaunchAtLoginControlling, @unchecked Sendable {
    var status: LaunchAtLoginStatus = .notRegistered
    var errorToThrow: (any Error)?

    func setEnabled(_ enabled: Bool) throws {
        if let errorToThrow {
            throw errorToThrow
        }
        status = enabled ? .enabled : .notRegistered
    }
}

private struct MockPermissionChecker: PermissionChecking {
    let axTrusted: Bool
    let micStatus: AVAuthorizationStatus
    let grantedOnRequest: Bool

    func isAccessibilityTrusted(prompt: Bool) -> Bool {
        _ = prompt
        return axTrusted
    }

    func microphoneAuthorizationStatus() -> AVAuthorizationStatus {
        micStatus
    }

    func requestMicrophoneAccess() async -> Bool {
        grantedOnRequest
    }

    func openAccessibilitySettings() {}
    func openMicrophoneSettings() {}
    func openKeyboardInputSourcesSettings() {}
    func openLoginItemsSettings() {}
}

private struct MockNotificationPoster: UserNotificationPosting {
    func configure(onUndoRequested: @escaping @Sendable () -> Void) {}
    func requestAuthorizationIfNeeded() {}
    func postCorrectionNotification(original: String, replacement: String, targetLanguage: Language) {}
}

private struct MockInputSourceController: InputSourceControlling {
    let installed: (thai: Bool, english: Bool)
    func currentLanguage() -> Language? { .english }
    func selectLanguage(_ language: Language) throws {}
    func installedRequiredLanguages() -> (thai: Bool, english: Bool) { installed }
}

private struct MockTrustChecker: AccessibilityTrustChecking {
    func isProcessTrusted(prompt: Bool) -> Bool { false }
}

private struct MockSecureChecker: SecureInputChecking {
    func isSecureInputActive() -> Bool { false }
}

private struct MockKeychain: KeychainStoring {
    func readAPIKey() throws -> String? { nil }
    func saveAPIKey(_ key: String) throws {}
    func deleteAPIKey() throws {}
}

@MainActor
@Suite("SleepWake, LaunchAtLogin, and Permissions Tests")
struct SleepWakeAndLifecycleTests {
    private func makeCoordinator(
        sleepObserver: MockSleepObserver = MockSleepObserver(),
        launchController: MockLaunchAtLoginController = MockLaunchAtLoginController(),
        permissionChecker: MockPermissionChecker = MockPermissionChecker(
            axTrusted: true,
            micStatus: .authorized,
            grantedOnRequest: true
        ),
        installedLanguages: (thai: Bool, english: Bool) = (true, true)
    ) throws -> (coordinator: AppCoordinator, suiteName: String, rootDir: URL) {
        let suite = "com.tidaltype.tests.lifecycle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let paths = AppPaths(
            appSupportDirectory: root.appendingPathComponent("TidalType", isDirectory: true)
        )
        let coordinator = try AppCoordinator(
            paths: paths,
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: MockKeychain(),
            launchAtLoginController: launchController,
            permissionChecker: permissionChecker,
            sleepObserver: sleepObserver,
            notificationController: MockNotificationPoster(),
            inputSourceController: MockInputSourceController(installed: installedLanguages),
            perAppRuleStore: try PerAppRuleStore(storageURL: paths.perAppRulesURL),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            injector: StubTextInjector(),
            trustChecker: MockTrustChecker(),
            secureInputChecker: MockSecureChecker(),
            thaiWords: ["สวัสดี"],
            englishWords: ["hello"],
            prefixWhitelist: ["pre"]
        )
        return (coordinator, suite, root)
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("Sleep pauses running pipeline and wake resumes it cleanly")
    func sleepWakeStopsAndRestartsRunningPipeline() async throws {
        let sleepObserver = MockSleepObserver()
        let (coordinator, suite, root) = try makeCoordinator(sleepObserver: sleepObserver)
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        coordinator.start()
        #expect(sleepObserver.isObserving == true)
        #expect(coordinator.isPipelineRunning == true)

        sleepObserver.triggerSleep()
        try await waitUntil { !coordinator.isPipelineRunning }
        #expect(coordinator.isPipelineRunning == false)

        sleepObserver.triggerWake()
        try await waitUntil { coordinator.isPipelineRunning && coordinator.lastWakeRecoveryDate != nil }
        #expect(coordinator.isPipelineRunning == true)
        #expect(coordinator.lastWakeRecoveryDate != nil)
    }

    @Test("Wake does not auto-start pipeline if user stopped it before sleep")
    func wakeRespectsUserStoppedState() async throws {
        let sleepObserver = MockSleepObserver()
        let (coordinator, suite, root) = try makeCoordinator(sleepObserver: sleepObserver)
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        coordinator.start()
        coordinator.stopPipeline()
        #expect(coordinator.isPipelineRunning == false)

        sleepObserver.triggerSleep()
        await Task { @MainActor in }.value
        sleepObserver.triggerWake()
        try await waitUntil { coordinator.lastWakeRecoveryDate != nil }

        #expect(coordinator.isPipelineRunning == false)
    }

    @Test("Tap disabled recovery callback records recovery timestamp")
    func tapRecoveryCallbackUpdatesDate() async throws {
        let (coordinator, suite, root) = try makeCoordinator()
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        #expect(coordinator.lastTapRecoveryDate == nil)
        coordinator.pipelineController.onTapDisabledRecovered?()
        try await waitUntil { coordinator.lastTapRecoveryDate != nil }
        #expect(coordinator.lastTapRecoveryDate != nil)
    }

    @Test("LaunchAtLoginController status updates and handles registration errors gracefully")
    func launchAtLoginToggleAndErrorHandling() throws {
        enum SampleError: Error { case denied }
        let launchController = MockLaunchAtLoginController()
        let (coordinator, suite, root) = try makeCoordinator(launchController: launchController)
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        #expect(coordinator.launchAtLoginStatus == .notRegistered)
        coordinator.setLaunchAtLogin(true)
        #expect(coordinator.launchAtLoginStatus == .enabled)

        launchController.errorToThrow = SampleError.denied
        coordinator.setLaunchAtLogin(false)
        #expect(coordinator.launchAtLoginStatus == .enabled)
        #expect(coordinator.statusMessage != nil)
    }

    @Test("PermissionChecker exposes Accessibility, Microphone, and Input Source readiness")
    func permissionReadinessStates() throws {
        let checker = MockPermissionChecker(
            axTrusted: false,
            micStatus: .denied,
            grantedOnRequest: false
        )
        let (coordinator, suite, root) = try makeCoordinator(
            permissionChecker: checker,
            installedLanguages: (thai: false, english: true)
        )
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        coordinator.refreshStatus()
        #expect(coordinator.accessibilityGranted == false)
        #expect(coordinator.microphoneStatus == .denied)
        #expect(coordinator.installedLanguages.thai == false)
        #expect(coordinator.installedLanguages.english == true)
    }

    @Test("Repeated willSleep notifications preserve resume intent across double willSleep -> didWake -> didWake")
    func repeatedWillSleepResumesOnWake() async throws {
        let sleepObserver = MockSleepObserver()
        let (coordinator, suite, root) = try makeCoordinator(sleepObserver: sleepObserver)
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        coordinator.start()
        #expect(coordinator.isPipelineRunning == true)

        sleepObserver.triggerSleep()
        try await waitUntil { !coordinator.isPipelineRunning }
        #expect(coordinator.isPipelineRunning == false)

        sleepObserver.triggerSleep()
        await Task { @MainActor in }.value
        #expect(coordinator.isPipelineRunning == false)

        sleepObserver.triggerWake()
        try await waitUntil { coordinator.isPipelineRunning && coordinator.lastWakeRecoveryDate != nil }
        #expect(coordinator.isPipelineRunning == true)

        coordinator.stopPipeline()
        #expect(coordinator.isPipelineRunning == false)

        let prevWakeDate = coordinator.lastWakeRecoveryDate
        sleepObserver.triggerWake()
        try await waitUntil { coordinator.lastWakeRecoveryDate != prevWakeDate }
        #expect(coordinator.isPipelineRunning == false)
    }

    @Test("restartPipeline after stop re-arms SleepWakeObserver and lifecycle state")
    func restartPipelineAfterStopRearmsObservers() async throws {
        let sleepObserver = MockSleepObserver()
        let (coordinator, suite, root) = try makeCoordinator(sleepObserver: sleepObserver)
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        coordinator.start()
        #expect(sleepObserver.isObserving == true)

        coordinator.stop()
        #expect(sleepObserver.isObserving == false)
        #expect(coordinator.isPipelineRunning == false)

        coordinator.restartPipeline()
        #expect(sleepObserver.isObserving == true)
        #expect(coordinator.isPipelineRunning == true)

        sleepObserver.triggerSleep()
        try await waitUntil { !coordinator.isPipelineRunning }
        #expect(coordinator.isPipelineRunning == false)

        sleepObserver.triggerWake()
        try await waitUntil { coordinator.isPipelineRunning && coordinator.lastWakeRecoveryDate != nil }
        #expect(coordinator.isPipelineRunning == true)
    }
}
