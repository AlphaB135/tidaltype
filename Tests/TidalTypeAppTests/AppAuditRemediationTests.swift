import AVFoundation
import Combine
import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import Testing
@testable import TidalTypeAppCore
import VoiceKit

private final class AuditMockSleepObserver: WorkspaceSleepObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var willSleep: (@Sendable () -> Void)?
    private var didWake: (@Sendable () -> Void)?

    func startObserving(
        onWillSleep: @escaping @Sendable () -> Void,
        onDidWake: @escaping @Sendable () -> Void
    ) {
        lock.withLock {
            willSleep = onWillSleep
            didWake = onDidWake
        }
    }

    func stopObserving() {
        lock.withLock {
            willSleep = nil
            didWake = nil
        }
    }

    func triggerSleep() {
        let cb = lock.withLock { willSleep }
        cb?()
    }

    func triggerWake() {
        let cb = lock.withLock { didWake }
        cb?()
    }
}

private final class AuditMutablePermissionChecker: PermissionChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _axTrusted: Bool
    private var _micStatus: AVAuthorizationStatus
    private var _grantMicOnRequest: Bool

    init(
        axTrusted: Bool = true,
        micStatus: AVAuthorizationStatus = .authorized,
        grantMicOnRequest: Bool = true
    ) {
        self._axTrusted = axTrusted
        self._micStatus = micStatus
        self._grantMicOnRequest = grantMicOnRequest
    }

    var axTrusted: Bool {
        get { lock.withLock { _axTrusted } }
        set { lock.withLock { _axTrusted = newValue } }
    }

    var micStatus: AVAuthorizationStatus {
        get { lock.withLock { _micStatus } }
        set { lock.withLock { _micStatus = newValue } }
    }

    func isAccessibilityTrusted(prompt: Bool) -> Bool {
        _ = prompt
        return axTrusted
    }

    func microphoneAuthorizationStatus() -> AVAuthorizationStatus {
        micStatus
    }

    func requestMicrophoneAccess() async -> Bool {
        let shouldGrant = lock.withLock { () -> Bool in
            if _grantMicOnRequest {
                _micStatus = .authorized
                return true
            }
            _micStatus = .denied
            return false
        }
        return shouldGrant
    }

    func openAccessibilitySettings() {}
    func openMicrophoneSettings() {}
    func openKeyboardInputSourcesSettings() {}
    func openLoginItemsSettings() {}
}

private final class AuditCountingTrustChecker: AccessibilityTrustChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0

    var callCount: Int {
        lock.withLock { _calls }
    }

    func resetCount() {
        lock.withLock { _calls = 0 }
    }

    func isProcessTrusted(prompt: Bool) -> Bool {
        _ = prompt
        lock.withLock { _calls += 1 }
        return false
    }
}

private final class AuditSpyCarbonBackend: CarbonHotKeyBackend, @unchecked Sendable {
    private final class Token: @unchecked Sendable {}
    private let lock = NSLock()
    private var _installCount = 0

    var installCount: Int { lock.withLock { _installCount } }

    func installHandler(_ handler: @escaping @Sendable (UInt32, Bool) -> Void) -> AnyObject? {
        _ = handler
        lock.withLock { _installCount += 1 }
        return Token()
    }

    func registerHotKey(id: UInt32, keyCode: UInt32, carbonModifiers: UInt32) -> AnyObject? {
        _ = (id, keyCode, carbonModifiers)
        return Token()
    }

    func unregisterHotKey(_ token: AnyObject) { _ = token }
    func removeHandler(_ token: AnyObject) { _ = token }
}

private final class AuditControllableTISBackend: TISSystemBackend, @unchecked Sendable {
    private final class Token: @unchecked Sendable {}
    private let lock = NSLock()
    private var currentSourceID = "com.apple.keylayout.US"
    private var handlers: [ObjectIdentifier: @Sendable () -> Void] = [:]

    func enabledSelectableSources() -> [TISInputSourceDescriptor] {
        [
            TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en"),
            TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th"),
        ]
    }

    func currentSourceDescriptor() -> TISInputSourceDescriptor? {
        let id = lock.withLock { currentSourceID }
        return TISInputSourceDescriptor(
            sourceID: id,
            primaryLanguage: id == "com.apple.keylayout.Thai" ? "th" : "en"
        )
    }

    func selectSource(withID sourceID: String) throws {
        lock.withLock { currentSourceID = sourceID }
    }

    func startObservingSourceChanges(_ handler: @escaping @Sendable () -> Void) -> AnyObject? {
        let token = Token()
        lock.withLock { handlers[ObjectIdentifier(token)] = handler }
        return token
    }

    func stopObservingSourceChanges(_ token: AnyObject) {
        lock.withLock { _ = handlers.removeValue(forKey: ObjectIdentifier(token)) }
    }

    func simulateExternalSwitch(toSourceID sourceID: String) {
        let callbacks: [@Sendable () -> Void] = lock.withLock {
            currentSourceID = sourceID
            return Array(handlers.values)
        }
        for cb in callbacks {
            cb()
        }
    }
}

private final class AuditMemoryKeychain: KeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var key: String?

    init(initialKey: String? = nil) {
        self.key = initialKey
    }

    func hasAPIKey() -> Bool {
        lock.withLock { key != nil }
    }

    func readAPIKey() throws -> String? {
        lock.withLock { key }
    }

    func saveAPIKey(_ newKey: String) throws {
        lock.withLock {
            let trimmed = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
            key = trimmed.isEmpty ? nil : trimmed
        }
    }

    func deleteAPIKey() throws {
        lock.withLock { key = nil }
    }
}

private struct AuditNoOpLaunch: LaunchAtLoginControlling {
    var status: LaunchAtLoginStatus { .notRegistered }
    func setEnabled(_ enabled: Bool) throws { _ = enabled }
}

private struct AuditNoOpNotifications: UserNotificationPosting {
    func configure(onUndoRequested: @escaping @Sendable () -> Void) { _ = onUndoRequested }
    func requestAuthorizationIfNeeded() {}
    func postCorrectionNotification(original: String, replacement: String, targetLanguage: Language) {
        _ = (original, replacement, targetLanguage)
    }
}

private struct AuditUnsecuredChecker: SecureInputChecking {
    func isSecureInputActive() -> Bool { false }
}

private struct AuditAudioCapture: AudioCaptureProviding {
    func startCapture(onFrame: @escaping @Sendable (Data) -> Void) throws { _ = onFrame }
    func stopCapture() -> Data? { nil }
}

private struct AuditMicAdapter: MicrophonePermissionChecking {
    let checker: AuditMutablePermissionChecker
    func authorizationStatus() -> AVAuthorizationStatus { checker.microphoneAuthorizationStatus() }
    func requestAccess() async -> Bool { await checker.requestMicrophoneAccess() }
}

@MainActor
@Suite("App Audit Remediation Tests (#1, #2, #4, #5, #6, #9, #10)")
struct AppAuditRemediationTests {
    private func makeFixture(
        keychain: AuditMemoryKeychain = AuditMemoryKeychain(),
        permissionChecker: AuditMutablePermissionChecker = AuditMutablePermissionChecker(),
        sleepObserver: AuditMockSleepObserver = AuditMockSleepObserver(),
        trustChecker: AuditCountingTrustChecker = AuditCountingTrustChecker(),
        tisBackend: AuditControllableTISBackend = AuditControllableTISBackend(),
        carbonBackend: AuditSpyCarbonBackend? = nil,
        voiceCoordinator: VoiceTypingCoordinator? = nil,
        permissionWatchInterval: Duration = .milliseconds(25)
    ) throws -> (coordinator: AppCoordinator, suiteName: String, rootDir: URL) {
        let suite = "com.tidaltype.tests.audit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let paths = AppPaths(
            appSupportDirectory: root.appendingPathComponent("TidalType", isDirectory: true)
        )
        let coordinator = try AppCoordinator(
            paths: paths,
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: keychain,
            launchAtLoginController: AuditNoOpLaunch(),
            permissionChecker: permissionChecker,
            sleepObserver: sleepObserver,
            notificationController: AuditNoOpNotifications(),
            inputSourceController: TISInputSourceController(backend: tisBackend),
            perAppRuleStore: try PerAppRuleStore(storageURL: paths.perAppRulesURL),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: carbonBackend),
            injector: StubTextInjector(),
            trustChecker: trustChecker,
            secureInputChecker: AuditUnsecuredChecker(),
            voiceCoordinator: voiceCoordinator,
            thaiWords: ["สวัสดี"],
            englishWords: ["hello"],
            prefixWhitelist: ["pre"],
            permissionWatchInterval: permissionWatchInterval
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

    @Test("Audit #1: Out-of-order stale voiceState callback and sync begin error never overwrite current voiceCoordinator.state")
    func voiceStateReadsCurrentCoordinatorStateWithoutStaleOverwrite() async throws {
        let keychain = AuditMemoryKeychain(initialKey: nil)
        let permChecker = AuditMutablePermissionChecker(axTrusted: true, micStatus: .authorized)
        let voice = VoiceTypingCoordinator(
            keychainStore: keychain,
            permissionChecker: AuditMicAdapter(checker: permChecker),
            audioCapture: AuditAudioCapture(),
            textInjector: StubTextInjector()
        )
        let (coordinator, suite, root) = try makeFixture(
            keychain: keychain,
            permissionChecker: permChecker,
            voiceCoordinator: voice
        )
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        // 1. Synchronous start error (.connecting -> .error) must never flash back to .connecting
        var observed: [VoiceSessionState] = []
        let cancellable = coordinator.$voiceState.dropFirst().sink { observed.append($0) }
        defer { cancellable.cancel() }

        coordinator.pipelineController.onPushToTalkDown?()
        try await waitUntil {
            if case .error = coordinator.voiceState { return true }
            return false
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(!observed.contains(.connecting))
        if case .error = coordinator.voiceState {
            // Expected
        } else {
            Issue.record("Expected .error state, got \(coordinator.voiceState)")
        }

        // 2. Late/preempted .listening callback fired after voiceCoordinator is already .idle must NOT stick HUD
        coordinator.clearVoiceErrorIfNeeded()
        #expect(coordinator.voiceState == .idle)
        #expect(voice.state == .idle)

        voice.onStateChanged?(.listening)
        voice.onStateChanged?(.finishing)
        try await Task.sleep(for: .milliseconds(30))
        #expect(coordinator.voiceState == .idle)
    }

    @Test("Audit #2: Sleep pauses permission watcher, wake re-arms it on inactive tap, and tap loss re-arms watcher")
    func sleepPausesWatcherAndWakeOrTapLossRearmsIt() async throws {
        let sleepObserver = AuditMockSleepObserver()
        let permChecker = AuditMutablePermissionChecker(axTrusted: true, micStatus: .authorized)
        let trustChecker = AuditCountingTrustChecker()
        let (coordinator, suite, root) = try makeFixture(
            permissionChecker: permChecker,
            sleepObserver: sleepObserver,
            trustChecker: trustChecker,
            voiceCoordinator: VoiceTypingCoordinator(),
            permissionWatchInterval: .milliseconds(30)
        )
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        coordinator.start()
        #expect(coordinator.isPipelineRunning == true)
        #expect(coordinator.isEventTapActive == false)
        #expect(coordinator.isPermissionWatcherActiveForTesting == true)

        // Sleep must stop pipeline AND pause watcher so Dark Wake/sleep does not poll
        sleepObserver.triggerSleep()
        try await waitUntil { !coordinator.isPipelineRunning && !coordinator.isPermissionWatcherActiveForTesting }
        #expect(coordinator.isPermissionWatcherActiveForTesting == false)

        trustChecker.resetCount()
        try await Task.sleep(for: .milliseconds(80))
        #expect(trustChecker.callCount == 0)

        // Wake resumes pipeline; because event tap still fails, watcher must re-arm automatically
        sleepObserver.triggerWake()
        try await waitUntil {
            coordinator.isPipelineRunning && coordinator.lastWakeRecoveryDate != nil
        }
        #expect(coordinator.isEventTapActive == false)
        #expect(coordinator.isPermissionWatcherActiveForTesting == true)

        // If tap availability drops while running, callback re-arms watcher
        coordinator.pipelineController.onEventTapAvailabilityChanged?(false)
        try await Task.sleep(for: .milliseconds(20))
        #expect(coordinator.isPermissionWatcherActiveForTesting == true)

        // User-stopped pipeline stops watcher and stays stopped across wake
        coordinator.stopPipeline()
        #expect(coordinator.isPermissionWatcherActiveForTesting == false)
        sleepObserver.triggerSleep()
        await Task { @MainActor in }.value
        let beforeWake = coordinator.lastWakeRecoveryDate
        sleepObserver.triggerWake()
        try await waitUntil { coordinator.lastWakeRecoveryDate != beforeWake }
        #expect(coordinator.isPipelineRunning == false)
        #expect(coordinator.isPermissionWatcherActiveForTesting == false)
    }

    @Test("Audit #4: permissionWatchTask generation guard prevents clobber, uses backoff, and preserves active voice sessions")
    func permissionWatcherGenerationGuardBackoffAndVoicePreservation() async throws {
        let permChecker = AuditMutablePermissionChecker(axTrusted: true, micStatus: .authorized)
        let trustChecker = AuditCountingTrustChecker()
        let carbonBackend = AuditSpyCarbonBackend()
        let (coordinator, suite, root) = try makeFixture(
            permissionChecker: permChecker,
            trustChecker: trustChecker,
            carbonBackend: carbonBackend,
            voiceCoordinator: VoiceTypingCoordinator(),
            permissionWatchInterval: .milliseconds(20)
        )
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        // 1. Rapid start -> stop -> start must NOT let cancelled task #1 clobber task #2 handle
        coordinator.start()
        let gen1 = coordinator.permissionWatchGenerationForTesting
        coordinator.stop()
        coordinator.start()
        let gen2 = coordinator.permissionWatchGenerationForTesting
        #expect(gen2 > gen1)

        try await Task.sleep(for: .milliseconds(45))
        #expect(coordinator.isPermissionWatcherActiveForTesting == true)

        // 2. Active voice session must NOT be cancelled and Carbon handler must NOT be recreated during tap recovery backoff
        let installsAfterStart = carbonBackend.installCount
        coordinator.pipelineController.onPushToTalkDown?()
        try await waitUntil { coordinator.voiceState == .listening }
        #expect(coordinator.voiceCoordinator.state == .listening)

        trustChecker.resetCount()
        // Wait ~220ms: with 20ms base + exponential backoff (20->40->80->160ms), at most ~4 attempts vs 11 linear
        try await Task.sleep(for: .milliseconds(220))
        #expect(coordinator.voiceCoordinator.state == .listening)
        #expect(coordinator.voiceState == .listening)
        #expect(carbonBackend.installCount == installsAfterStart)
        #expect(trustChecker.callCount >= 1 && trustChecker.callCount <= 6)
    }

    @Test("Audit #5: Stale voice .error clears on clearVoiceErrorIfNeeded, saveAPIKey, deleteAPIKey, and mic authorization without reverting on PTT up")
    func staleVoiceErrorClearsAcrossAllResolutionPaths() async throws {
        let keychain = AuditMemoryKeychain(initialKey: nil)
        let permChecker = AuditMutablePermissionChecker(axTrusted: true, micStatus: .authorized)
        let voice = VoiceTypingCoordinator(
            keychainStore: keychain,
            permissionChecker: AuditMicAdapter(checker: permChecker),
            audioCapture: AuditAudioCapture(),
            textInjector: StubTextInjector()
        )
        let (coordinator, suite, root) = try makeFixture(
            keychain: keychain,
            permissionChecker: permChecker,
            voiceCoordinator: voice
        )
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        // 1. clearVoiceErrorIfNeeded clears both AppCoordinator & VoiceTypingCoordinator and PTT up never reverts to .error
        coordinator.pipelineController.onPushToTalkDown?()
        try await waitUntil {
            if case .error = coordinator.voiceState { return true }
            return false
        }
        coordinator.clearVoiceErrorIfNeeded()
        #expect(coordinator.voiceState == .idle)
        #expect(voice.state == .idle)

        coordinator.pipelineController.onPushToTalkUp?()
        try await Task.sleep(for: .milliseconds(25))
        #expect(coordinator.voiceState == .idle)
        #expect(voice.state == .idle)

        // 2. saveAPIKey clears stale .error
        coordinator.pipelineController.onPushToTalkDown?()
        try await waitUntil {
            if case .error = coordinator.voiceState { return true }
            return false
        }
        #expect(coordinator.saveAPIKey("DUMMY_VALID_KEY") == true)
        #expect(coordinator.voiceState == .idle)
        #expect(voice.state == .idle)
        #expect(coordinator.statusMessage == "Gemini API key saved to Keychain.")

        // 3. Mic denied -> .error -> deleteAPIKey clears stale .error
        permChecker.micStatus = .denied
        coordinator.refreshStatus()
        coordinator.pipelineController.onPushToTalkDown?()
        try await waitUntil {
            if case .error = coordinator.voiceState { return true }
            return false
        }
        #expect(coordinator.deleteAPIKey() == true)
        #expect(coordinator.voiceState == .idle)
        #expect(voice.state == .idle)

        // 4. Mic denied -> .error -> mic becomes .authorized via refreshStatus() clears stale .error
        #expect(coordinator.saveAPIKey("DUMMY_VALID_KEY") == true)
        coordinator.pipelineController.onPushToTalkDown?()
        try await waitUntil {
            if case .error = coordinator.voiceState { return true }
            return false
        }
        permChecker.micStatus = .authorized
        coordinator.refreshStatus()
        #expect(coordinator.voiceState == .idle)
        #expect(voice.state == .idle)

        // 5. Mic notDetermined -> .error (missing key) -> requestMicrophoneAccess() grants mic -> clears stale .error
        permChecker.micStatus = .notDetermined
        coordinator.refreshStatus()
        #expect(coordinator.deleteAPIKey() == true)
        coordinator.pipelineController.onPushToTalkDown?()
        try await waitUntil {
            if case .error = coordinator.voiceState { return true }
            return false
        }
        await coordinator.requestMicrophoneAccess()
        #expect(coordinator.microphoneStatus == .authorized)
        #expect(coordinator.voiceState == .idle)
        #expect(voice.state == .idle)
    }

    @Test("Audit #6 & #10: No-op refreshStatus emits zero objectWillChange; correctionNotificationsEnabled publishes changes")
    func deduplicatedRefreshStatusAndPublishedCorrectionNotifications() throws {
        let (coordinator, suite, root) = try makeFixture(
            voiceCoordinator: VoiceTypingCoordinator()
        )
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        // Prime state once
        coordinator.refreshStatus()
        coordinator.recordActivatedBundle("com.apple.TextEdit")

        var changeCount = 0
        let cancellable = coordinator.objectWillChange.sink { _ in
            changeCount += 1
        }
        defer { cancellable.cancel() }

        // Repeated identical refreshStatus() and recordActivatedBundle() must emit zero objectWillChange events
        for _ in 0..<5 {
            coordinator.refreshStatus()
            coordinator.recordActivatedBundle("com.apple.TextEdit")
        }
        #expect(changeCount == 0)

        // Audit #10: toggling correctionNotificationsEnabled publishes objectWillChange & persists
        #expect(coordinator.correctionNotificationsEnabled == true)
        coordinator.setCorrectionNotificationsEnabled(false)
        #expect(coordinator.correctionNotificationsEnabled == false)
        #expect(coordinator.settingsStore.correctionNotificationsEnabled == false)
        #expect(changeCount == 1)

        // Setting same value again emits 0 redundant notifications
        coordinator.setCorrectionNotificationsEnabled(false)
        #expect(changeCount == 1)

        coordinator.setCorrectionNotificationsEnabled(true)
        #expect(coordinator.correctionNotificationsEnabled == true)
        #expect(coordinator.settingsStore.correctionNotificationsEnabled == true)
        #expect(changeCount == 2)
    }

    @Test("Audit #9: External keyboard layout switch updates AppCoordinator.currentLanguage immediately")
    func externalLanguageChangeUpdatesCurrentLanguage() async throws {
        let tisBackend = AuditControllableTISBackend()
        let (coordinator, suite, root) = try makeFixture(
            tisBackend: tisBackend,
            voiceCoordinator: VoiceTypingCoordinator()
        )
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        coordinator.start()
        #expect(coordinator.currentLanguage == .english)

        tisBackend.simulateExternalSwitch(toSourceID: "com.apple.keylayout.Thai")
        try await waitUntil { coordinator.currentLanguage == .thai }
        #expect(coordinator.currentLanguage == .thai)

        tisBackend.simulateExternalSwitch(toSourceID: "com.apple.keylayout.US")
        try await waitUntil { coordinator.currentLanguage == .english }
        #expect(coordinator.currentLanguage == .english)
    }

    @Test("BAN-83: AppCoordinator persists auto-learn confirmation state across restart and promotes alphanumeric word")
    func autoLearnStatePersistsAcrossAppCoordinatorRestart() throws {
        let suite = "com.tidaltype.tests.ban83.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-ban83-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let paths = AppPaths(
            appSupportDirectory: root.appendingPathComponent("TidalType", isDirectory: true)
        )
        #expect(paths.autoLearnStateURL.lastPathComponent == "auto-learn-state.json")

        let makeCoordinator = { () throws -> AppCoordinator in
            try AppCoordinator(
                paths: paths,
                settingsStore: AppSettingsStore(defaults: defaults),
                keychainStore: AuditMemoryKeychain(),
                launchAtLoginController: AuditNoOpLaunch(),
                permissionChecker: AuditMutablePermissionChecker(),
                sleepObserver: AuditMockSleepObserver(),
                notificationController: AuditNoOpNotifications(),
                inputSourceController: TISInputSourceController(backend: AuditControllableTISBackend()),
                perAppRuleStore: try PerAppRuleStore(storageURL: paths.perAppRulesURL),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                injector: StubTextInjector(),
                trustChecker: AuditCountingTrustChecker(),
                secureInputChecker: AuditUnsecuredChecker(),
                voiceCoordinator: VoiceTypingCoordinator(),
                thaiWords: ["สวัสดี"],
                englishWords: ["hello"],
                prefixWhitelist: ["pre"],
                permissionWatchInterval: .milliseconds(25)
            )
        }

        // Session 1: 1st confirmation for alphanumeric English word "v2ray" persists to disk without promoting yet
        let firstCoordinator = try makeCoordinator()
        defer { firstCoordinator.stop() }
        let firstManager = firstCoordinator.pipelineController.autoLearnManager
        let staged1 = firstManager.stageFromManualConvert(
            candidate: "v2ray",
            language: .english,
            thaiFilter: firstCoordinator.pipelineController.wordBuffer.thaiFilter,
            englishFilter: firstCoordinator.pipelineController.wordBuffer.englishFilter,
            thaiUserDictionary: firstCoordinator.thaiUserDictionary,
            englishUserDictionary: firstCoordinator.englishUserDictionary
        )
        #expect(staged1 == true)
        let promoted1 = firstManager.finalizeStagedIfReady(
            thaiFilter: firstCoordinator.pipelineController.wordBuffer.thaiFilter,
            englishFilter: firstCoordinator.pipelineController.wordBuffer.englishFilter,
            thaiUserDictionary: firstCoordinator.thaiUserDictionary,
            englishUserDictionary: firstCoordinator.englishUserDictionary
        )
        #expect(promoted1 == nil)
        #expect(firstManager.confirmationCount(for: "v2ray", language: .english) == 1)
        #expect(FileManager.default.fileExists(atPath: paths.autoLearnStateURL.path))
        #expect(!firstCoordinator.englishUserDictionary.contains("v2ray"))

        // Session 2: fresh AppCoordinator loads persisted count=1 and promotes on 2nd confirmation
        let secondCoordinator = try makeCoordinator()
        defer { secondCoordinator.stop() }
        let secondManager = secondCoordinator.pipelineController.autoLearnManager
        #expect(secondManager.confirmationCount(for: "v2ray", language: .english) == 1)
        let staged2 = secondManager.stageFromManualConvert(
            candidate: "v2ray",
            language: .english,
            thaiFilter: secondCoordinator.pipelineController.wordBuffer.thaiFilter,
            englishFilter: secondCoordinator.pipelineController.wordBuffer.englishFilter,
            thaiUserDictionary: secondCoordinator.thaiUserDictionary,
            englishUserDictionary: secondCoordinator.englishUserDictionary
        )
        #expect(staged2 == true)
        let promoted2 = secondManager.finalizeStagedIfReady(
            thaiFilter: secondCoordinator.pipelineController.wordBuffer.thaiFilter,
            englishFilter: secondCoordinator.pipelineController.wordBuffer.englishFilter,
            thaiUserDictionary: secondCoordinator.thaiUserDictionary,
            englishUserDictionary: secondCoordinator.englishUserDictionary
        )
        #expect(promoted2?.word == "v2ray")
        #expect(promoted2?.language == .english)
        #expect(secondManager.confirmationCount(for: "v2ray", language: .english) == 0)
        #expect(secondCoordinator.englishUserDictionary.contains("v2ray"))
        #expect(secondCoordinator.pipelineController.wordBuffer.englishFilter.containsExactSingleWord("v2ray"))

        // Unlearning removes both user dict entry and persisted auto-learn state cleanly
        #expect(secondCoordinator.unlearnUserWord("v2ray", language: .english) == true)
        #expect(!secondCoordinator.englishUserDictionary.contains("v2ray"))
        #expect(!secondCoordinator.pipelineController.wordBuffer.englishFilter.containsExactSingleWord("v2ray"))

        // Manual learnUserWord prunes pending auto-learn confirmation state from disk as well
        #expect(secondManager.stageFromManualConvert(
            candidate: "gpt5",
            language: .english,
            thaiFilter: secondCoordinator.pipelineController.wordBuffer.thaiFilter,
            englishFilter: secondCoordinator.pipelineController.wordBuffer.englishFilter,
            thaiUserDictionary: secondCoordinator.thaiUserDictionary,
            englishUserDictionary: secondCoordinator.englishUserDictionary
        ))
        #expect(secondManager.finalizeStagedIfReady(
            thaiFilter: secondCoordinator.pipelineController.wordBuffer.thaiFilter,
            englishFilter: secondCoordinator.pipelineController.wordBuffer.englishFilter,
            thaiUserDictionary: secondCoordinator.thaiUserDictionary,
            englishUserDictionary: secondCoordinator.englishUserDictionary
        ) == nil)
        #expect(secondManager.confirmationCount(for: "gpt5", language: .english) == 1)
        #expect(secondCoordinator.learnUserWord("gpt5", language: .english) == true)
        #expect(secondManager.confirmationCount(for: "gpt5", language: .english) == 0)

        let thirdCoordinator = try makeCoordinator()
        defer { thirdCoordinator.stop() }
        #expect(thirdCoordinator.pipelineController.autoLearnManager.confirmationCount(for: "gpt5", language: .english) == 0)
    }
}
