import AVFoundation
import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import Testing
@testable import TidalTypeAppCore
import VoiceKit

private struct NoOpSleepObserver: WorkspaceSleepObserving {
    func startObserving(onWillSleep: @escaping @Sendable () -> Void, onDidWake: @escaping @Sendable () -> Void) {}
    func stopObserving() {}
}

private struct NoOpLaunchController: LaunchAtLoginControlling {
    var status: LaunchAtLoginStatus { .notRegistered }
    func setEnabled(_ enabled: Bool) throws {}
}

private struct NoOpPermissionChecker: PermissionChecking {
    func isAccessibilityTrusted(prompt: Bool) -> Bool { true }
    func microphoneAuthorizationStatus() -> AVAuthorizationStatus { .authorized }
    func requestMicrophoneAccess() async -> Bool { true }
    func openAccessibilitySettings() {}
    func openMicrophoneSettings() {}
    func openKeyboardInputSourcesSettings() {}
    func openLoginItemsSettings() {}
}

private struct NoOpNotificationPoster: UserNotificationPosting {
    func configure(onUndoRequested: @escaping @Sendable () -> Void) {}
    func requestAuthorizationIfNeeded() {}
    func postCorrectionNotification(original: String, replacement: String, targetLanguage: Language) {}
}

private struct NoOpInputController: InputSourceControlling {
    func currentLanguage() -> Language? { .english }
    func selectLanguage(_ language: Language) throws {}
    func installedRequiredLanguages() -> (thai: Bool, english: Bool) { (true, true) }
}

private struct UntrustedChecker: AccessibilityTrustChecking {
    func isProcessTrusted(prompt: Bool) -> Bool { false }
}

private struct UnsecuredChecker: SecureInputChecking {
    func isSecureInputActive() -> Bool { false }
}

private final class IsolatedInMemoryKeychain: KeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var key: String?
    private(set) var readCallCount = 0
    private(set) var hasCallCount = 0

    func hasAPIKey() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        hasCallCount += 1
        return key != nil
    }

    func readAPIKey() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        readCallCount += 1
        return key
    }

    func saveAPIKey(_ key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        self.key = trimmed.isEmpty ? nil : trimmed
    }

    func deleteAPIKey() throws {
        lock.lock()
        defer { lock.unlock() }
        key = nil
    }
}

private final class SpyCarbonHotKeyBackend: CarbonHotKeyBackend, @unchecked Sendable {
    private final class HandlerToken: @unchecked Sendable {}
    private final class HotKeyToken: @unchecked Sendable {
        let id: UInt32
        init(id: UInt32) { self.id = id }
    }

    private let lock = NSLock()
    private var handlerTokens: [ObjectIdentifier] = []
    private var hotKeyTokens: [ObjectIdentifier] = []

    var activeHandlerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return handlerTokens.count
    }

    var activeHotKeyCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return hotKeyTokens.count
    }

    func installHandler(_ handler: @escaping @Sendable (UInt32, Bool) -> Void) -> AnyObject? {
        _ = handler
        let token = HandlerToken()
        lock.lock()
        handlerTokens.append(ObjectIdentifier(token))
        lock.unlock()
        return token
    }

    func registerHotKey(id: UInt32, keyCode: UInt32, carbonModifiers: UInt32) -> AnyObject? {
        _ = keyCode
        _ = carbonModifiers
        let token = HotKeyToken(id: id)
        lock.lock()
        hotKeyTokens.append(ObjectIdentifier(token))
        lock.unlock()
        return token
    }

    func unregisterHotKey(_ token: AnyObject) {
        lock.lock()
        hotKeyTokens.removeAll { $0 == ObjectIdentifier(token) }
        lock.unlock()
    }

    func removeHandler(_ token: AnyObject) {
        lock.lock()
        handlerTokens.removeAll { $0 == ObjectIdentifier(token) }
        lock.unlock()
    }
}

private final class SpyWorkspaceObserver: WorkspaceObserving, @unchecked Sendable {
    private final class Token: @unchecked Sendable {}

    private let lock = NSLock()
    private var tokens: [ObjectIdentifier] = []

    var activeObserverCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return tokens.count
    }

    func frontmostBundleIdentifier() -> String? {
        "com.apple.TextEdit"
    }

    func startObservingActivations(_ handler: @escaping @Sendable (String?) -> Void) -> AnyObject? {
        _ = handler
        let token = Token()
        lock.lock()
        tokens.append(ObjectIdentifier(token))
        lock.unlock()
        return token
    }

    func stopObservingActivations(_ token: AnyObject) {
        lock.lock()
        tokens.removeAll { $0 == ObjectIdentifier(token) }
        lock.unlock()
    }
}

private final class SpyTISBackend: TISSystemBackend, @unchecked Sendable {
    private final class Token: @unchecked Sendable {}

    private let lock = NSLock()
    private var tokens: [ObjectIdentifier] = []
    private var currentSourceID = "com.apple.keylayout.US"

    var activeObserverCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return tokens.count
    }

    func enabledSelectableSources() -> [TISInputSourceDescriptor] {
        [
            TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en"),
            TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th"),
        ]
    }

    func currentSourceDescriptor() -> TISInputSourceDescriptor? {
        lock.lock()
        let id = currentSourceID
        lock.unlock()
        return TISInputSourceDescriptor(
            sourceID: id,
            primaryLanguage: id == "com.apple.keylayout.Thai" ? "th" : "en"
        )
    }

    func selectSource(withID sourceID: String) throws {
        lock.lock()
        currentSourceID = sourceID
        lock.unlock()
    }

    func startObservingSourceChanges(_ handler: @escaping @Sendable () -> Void) -> AnyObject? {
        _ = handler
        let token = Token()
        lock.lock()
        tokens.append(ObjectIdentifier(token))
        lock.unlock()
        return token
    }

    func stopObservingSourceChanges(_ token: AnyObject) {
        lock.lock()
        tokens.removeAll { $0 == ObjectIdentifier(token) }
        lock.unlock()
    }
}

@MainActor
@Suite("AppCoordinator Lifecycle Tests")
struct AppCoordinatorLifecycleTests {
    private func makeCoordinator() throws -> (coordinator: AppCoordinator, paths: AppPaths, suiteName: String, rootDir: URL) {
        let suite = "com.tidaltype.tests.coord.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-coord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let paths = AppPaths(
            appSupportDirectory: root.appendingPathComponent("TidalType", isDirectory: true)
        )
        let coordinator = try AppCoordinator(
            paths: paths,
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: IsolatedInMemoryKeychain(),
            launchAtLoginController: NoOpLaunchController(),
            permissionChecker: NoOpPermissionChecker(),
            sleepObserver: NoOpSleepObserver(),
            notificationController: NoOpNotificationPoster(),
            inputSourceController: NoOpInputController(),
            perAppRuleStore: try PerAppRuleStore(storageURL: paths.perAppRulesURL),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            injector: StubTextInjector(),
            trustChecker: UntrustedChecker(),
            secureInputChecker: UnsecuredChecker(),
            voiceCoordinator: VoiceTypingCoordinator(),
            thaiWords: ["สวัสดี", "ทดสอบ"],
            englishWords: ["hello", "world"],
            prefixWhitelist: ["pre"]
        )
        return (coordinator, paths, suite, root)
    }

    @Test("Updating EngineConfig rebuilds KeyPipelineController while preserving rules, hotkeys, and user dicts")
    func engineConfigUpdateRebuildsPipelinePreservingState() throws {
        let (coordinator, _, suite, root) = try makeCoordinator()
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        coordinator.start()
        _ = coordinator.learnUserWord("customword", language: .english)
        coordinator.upsertPerAppRule(PerAppRule(bundleIdentifier: "com.apple.Terminal", correctionMode: .disabled))

        let oldController = coordinator.pipelineController
        var updatedConfig = coordinator.engineConfig
        updatedConfig.quota = 0.25
        updatedConfig.maxInsertDelete = 1

        coordinator.updateEngineConfig(updatedConfig)

        let newController = coordinator.pipelineController
        #expect(newController !== oldController)
        #expect(newController.decider.config.quota == 0.25)
        #expect(newController.decider.config.maxInsertDelete == 1)
        #expect(newController.wordBuffer.englishFilter.config.quota == 0.25)
        #expect(newController.perAppRuleStore.rule(forBundleIdentifier: "com.apple.Terminal")?.correctionMode == .disabled)
        #expect(coordinator.isPipelineRunning == true)

        for scalar in "customword".unicodeScalars {
            newController.wordBuffer.englishFilter.appendScalar(scalar)
        }
        #expect(newController.wordBuffer.englishFilter.isExactMatch)
    }

    @Test("PerAppRuleStore persists rules to per-app-rules.json and updates effective mode")
    func perAppRulePersistence() throws {
        let (coordinator, paths, suite, root) = try makeCoordinator()
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let rule = PerAppRule(
            bundleIdentifier: "com.mitchellh.ghostty",
            correctionMode: .manual,
            preferredLanguage: .english,
            pasteboardOnRelease: true,
            deletionGranularity: .graphemeCluster,
            preferAXRangeReplacement: false
        )
        coordinator.upsertPerAppRule(rule)

        #expect(FileManager.default.fileExists(atPath: paths.perAppRulesURL.path))
        let reloaded = try PerAppRuleStore(storageURL: paths.perAppRulesURL)
        #expect(reloaded.rule(forBundleIdentifier: "com.mitchellh.ghostty") == rule)

        coordinator.setQuickPerAppMode(nil, for: "com.mitchellh.ghostty")
        #expect(coordinator.perAppRuleStore.rule(forBundleIdentifier: "com.mitchellh.ghostty")?.correctionMode == nil)

        coordinator.removePerAppRule(forBundleIdentifier: "com.mitchellh.ghostty")
        #expect(coordinator.perAppRules.isEmpty)
    }

    @Test("learnUserWord and unlearnUserWord synchronize disk UserDictionary and live TrieFilter")
    func learnAndUnlearnSynchronizeDiskAndTrie() throws {
        let (coordinator, paths, suite, root) = try makeCoordinator()
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        #expect(coordinator.learnUserWord("tidaltype", language: .english) == true)
        #expect(coordinator.englishUserWords == ["tidaltype"])

        let diskDict = try UserDictionary(fileURL: paths.englishUserDictURL)
        #expect(diskDict.contains("tidaltype"))

        let filter = coordinator.pipelineController.wordBuffer.englishFilter
        for scalar in "tidaltype".unicodeScalars {
            filter.appendScalar(scalar)
        }
        #expect(filter.isExactMatch)

        #expect(coordinator.unlearnUserWord("tidaltype", language: .english) == true)
        #expect(coordinator.englishUserWords.isEmpty)

        filter.reset()
        for scalar in "tidaltype".unicodeScalars {
            filter.appendScalar(scalar)
        }
        #expect(!filter.isExactMatch)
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

    @Test("Hotkey updates and PTT callbacks drive VoiceTypingCoordinator state")
    func hotkeyAndPTTWiring() async throws {
        let (coordinator, _, suite, root) = try makeCoordinator()
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let customPTT = HotkeyBinding(keyCode: nil, modifiers: [.option], isModifierOnly: true)
        coordinator.updateHotkey(customPTT, for: .pushToTalk)
        #expect(coordinator.hotkeyRegistry.binding(for: .pushToTalk) == customPTT)

        coordinator.pipelineController.onPushToTalkDown?()
        try await waitUntil {
            coordinator.voiceCoordinator.state == .listening && coordinator.voiceState == .listening
        }
        #expect(coordinator.voiceCoordinator.state == .listening)
        #expect(coordinator.voiceState == .listening)

        coordinator.pipelineController.onPushToTalkUp?()
        try await waitUntil {
            coordinator.voiceCoordinator.state == .idle && coordinator.voiceState == .idle
        }
        #expect(coordinator.voiceCoordinator.state == .idle)
        #expect(coordinator.voiceState == .idle)

        coordinator.resetHotkeysToDefaults()
        #expect(coordinator.hotkeyRegistry.binding(for: .pushToTalk) == HotkeyBinding.defaultPushToTalk)
    }

    @Test("API key save and delete update hasStoredAPIKey without exposing secret")
    func keychainSaveAndDeleteState() throws {
        let (coordinator, _, suite, root) = try makeCoordinator()
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        #expect(coordinator.hasStoredAPIKey == false)
        #expect(coordinator.saveAPIKey("DUMMY_SECRET_TOKEN") == true)
        #expect(coordinator.hasStoredAPIKey == true)
        #expect(!(coordinator.statusMessage ?? "").contains("DUMMY_SECRET_TOKEN"))

        coordinator.start()
        coordinator.refreshStatus()
        coordinator.restartPipeline()
        #expect(coordinator.hasStoredAPIKey == true)

        #expect(coordinator.deleteAPIKey() == true)
        #expect(coordinator.hasStoredAPIKey == false)

        if let spyKeychain = coordinator.keychainStore as? IsolatedInMemoryKeychain {
            #expect(spyKeychain.readCallCount == 0)
            #expect(spyKeychain.hasCallCount >= 4)
        }
    }

    @Test("Stale KeyPipelineController deinit after updateEngineConfig leaves active observers intact")
    func staleControllerDeinitDoesNotDestroyRebuiltObservers() throws {
        let suite = "com.tidaltype.tests.coord.f01.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-coord-f01-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let paths = AppPaths(
            appSupportDirectory: root.appendingPathComponent("TidalType", isDirectory: true)
        )
        let spyCarbon = SpyCarbonHotKeyBackend()
        let spyWorkspace = SpyWorkspaceObserver()
        let spyTIS = SpyTISBackend()

        let coordinator = try AppCoordinator(
            paths: paths,
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: IsolatedInMemoryKeychain(),
            launchAtLoginController: NoOpLaunchController(),
            permissionChecker: NoOpPermissionChecker(),
            sleepObserver: NoOpSleepObserver(),
            notificationController: NoOpNotificationPoster(),
            inputSourceController: TISInputSourceController(backend: spyTIS),
            perAppRuleStore: try PerAppRuleStore(workspaceObserver: spyWorkspace, storageURL: paths.perAppRulesURL),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: spyCarbon),
            injector: StubTextInjector(),
            trustChecker: UntrustedChecker(),
            secureInputChecker: UnsecuredChecker(),
            thaiWords: ["สวัสดี"],
            englishWords: ["hello"],
            prefixWhitelist: ["pre"]
        )
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        coordinator.start()
        #expect(spyCarbon.activeHandlerCount == 1)
        #expect(spyCarbon.activeHotKeyCount == 3)
        #expect(spyWorkspace.activeObserverCount == 1)
        #expect(spyTIS.activeObserverCount == 1)
        #expect(coordinator.hotkeyRegistry.isCarbonRegistered == true)

        var staleController: KeyPipelineController? = coordinator.pipelineController
        weak let weakStale = staleController

        var updatedConfig = coordinator.engineConfig
        updatedConfig.quota = 0.2
        coordinator.updateEngineConfig(updatedConfig)

        #expect(coordinator.pipelineController !== staleController)
        #expect(spyCarbon.activeHandlerCount == 1)
        #expect(spyCarbon.activeHotKeyCount == 3)
        #expect(spyWorkspace.activeObserverCount == 1)
        #expect(spyTIS.activeObserverCount == 1)
        #expect(coordinator.hotkeyRegistry.isCarbonRegistered == true)

        // Release stale controller after rebuilt controller is already running.
        staleController = nil
        #expect(weakStale == nil)

        #expect(spyCarbon.activeHandlerCount == 1)
        #expect(spyCarbon.activeHotKeyCount == 3)
        #expect(spyWorkspace.activeObserverCount == 1)
        #expect(spyTIS.activeObserverCount == 1)
        #expect(coordinator.hotkeyRegistry.isCarbonRegistered == true)

        let customToggle = HotkeyBinding(keyCode: 12, modifiers: [.control, .option], isModifierOnly: false)
        coordinator.updateHotkey(customToggle, for: .cycleMode)
        #expect(coordinator.hotkeyRegistry.binding(for: .cycleMode) == customToggle)
        #expect(spyCarbon.activeHandlerCount == 1)
        #expect(spyCarbon.activeHotKeyCount == 3)

        coordinator.upsertPerAppRule(PerAppRule(bundleIdentifier: "com.apple.TextEdit", correctionMode: .manual))
        #expect(coordinator.perAppRuleStore.rule(forBundleIdentifier: "com.apple.TextEdit")?.correctionMode == .manual)
    }

    @Test("M4: AppCoordinator PTT wiring enforces secure-input guard, 1000-term vocab cap, pasteboard fallback, and async voiceState")
    func m4PTTWiringEnforcesSecureGuardVocabCapAndPasteboardFallback() async throws {
        final class MutableSecureChecker: SecureInputChecking, @unchecked Sendable {
            private let lock = NSLock()
            private var active: Bool
            init(active: Bool) { self.active = active }
            func setActive(_ value: Bool) { lock.lock(); active = value; lock.unlock() }
            func isSecureInputActive() -> Bool { lock.lock(); defer { lock.unlock() }; return active }
        }

        final class MockAudioCapture: AudioCaptureProviding, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var startCount = 0
            private(set) var stopCount = 0
            func startCapture(onFrame: @escaping @Sendable (Data) -> Void) throws {
                lock.lock()
                startCount += 1
                lock.unlock()
                onFrame(Data(repeating: 0x01, count: 3_200))
            }
            func stopCapture() -> Data? {
                lock.lock()
                stopCount += 1
                lock.unlock()
                return nil
            }
        }

        final class SpyVoiceInjector: TextInjecting, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var pasted: [String] = []
            private(set) var diffs: [(Int, String)] = []
            func replaceWord(backspaceCount: Int, text: String) throws {}
            func typeDiff(backspaceCount: Int, appendText: String) throws {
                lock.lock(); diffs.append((backspaceCount, appendText)); lock.unlock()
            }
            func pasteText(_ text: String) throws {
                lock.lock(); pasted.append(text); lock.unlock()
            }
        }

        final class ScriptedTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var _sentTexts: [String] = []
            private var queue: [String] = [
                #"{"setupComplete":{}}"#,
                #"{"serverContent":{"interimInputTranscription":{"text":"สวัสดี ครับ"}}}"#,
                #"{"serverContent":{"inputTranscription":{"text":"สวัสดีครับ","languageCode":"th"}}}"#,
                #"{"serverContent":{"generationComplete":true}}"#,
                #"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_END"}}"#,
            ]
            private var streamEndSeen = false

            var sentTexts: [String] {
                lock.withLock { _sentTexts }
            }

            func sendText(_ text: String) async throws {
                lock.withLock {
                    _sentTexts.append(text)
                    if text.contains("audioStreamEnd") {
                        streamEndSeen = true
                    }
                }
            }

            func receiveText() async throws -> String {
                while true {
                    let next: String? = lock.withLock {
                        guard !queue.isEmpty else { return nil }
                        let first = queue[0]
                        if first.contains("setupComplete") || streamEndSeen {
                            queue.removeFirst()
                            return first
                        }
                        return nil
                    }
                    if let next {
                        return next
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }

            func close() async {}
        }

        let suite = "com.tidaltype.tests.coord.m4.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-coord-m4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let paths = AppPaths(
            appSupportDirectory: root.appendingPathComponent("TidalType", isDirectory: true)
        )
        let keychain = IsolatedInMemoryKeychain()
        try keychain.saveAPIKey("DUMMY_M4_APP_KEY")
        let audioCapture = MockAudioCapture()
        let spyInjector = SpyVoiceInjector()
        let transport = ScriptedTransport()
        let secureChecker = MutableSecureChecker(active: true)

        let voiceCoordinator = VoiceTypingCoordinator(
            keychainStore: keychain,
            permissionChecker: MockMicPermission(),
            audioCapture: audioCapture,
            textInjector: spyInjector,
            transportFactory: { _, _ in transport },
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )

        let ruleStore = try PerAppRuleStore(storageURL: paths.perAppRulesURL)
        ruleStore.setRule(PerAppRule(bundleIdentifier: "com.apple.Terminal", correctionMode: .disabled, pasteboardOnRelease: true))
        ruleStore.simulateApplicationActivation(bundleIdentifier: "com.apple.Terminal")

        let enDict = try UserDictionary(fileURL: paths.englishUserDictURL)
        for idx in 0..<1_050 {
            _ = try enDict.learnWord("vocab\(idx)")
        }

        let coordinator = try AppCoordinator(
            paths: paths,
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: keychain,
            launchAtLoginController: NoOpLaunchController(),
            permissionChecker: NoOpPermissionChecker(),
            sleepObserver: NoOpSleepObserver(),
            notificationController: NoOpNotificationPoster(),
            inputSourceController: NoOpInputController(),
            perAppRuleStore: ruleStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            injector: StubTextInjector(),
            trustChecker: UntrustedChecker(),
            secureInputChecker: secureChecker,
            englishUserDictionary: enDict,
            voiceCoordinator: voiceCoordinator,
            thaiWords: ["สวัสดี"],
            englishWords: ["hello"],
            prefixWhitelist: ["pre"]
        )
        defer { coordinator.stop() }

        // 1. Secure input blocks PTT start (fail closed)
        coordinator.pipelineController.onPushToTalkDown?()
        await Task { @MainActor in }.value
        #expect(audioCapture.startCount == 0)
        #expect(coordinator.voiceState == .idle)

        // 2. Normal focus starts capture, caps customVocabulary at 1000, and pastes on release in Terminal
        secureChecker.setActive(false)
        coordinator.pipelineController.onPushToTalkDown?()
        try await waitUntil { coordinator.voiceState == .listening }
        #expect(coordinator.voiceState == .listening)
        #expect(audioCapture.startCount == 1)

        coordinator.pipelineController.onPushToTalkUp?()
        await coordinator.voiceCoordinator.endPushToTalkAndWait()
        try await waitUntil { coordinator.voiceState == .idle }

        #expect(coordinator.voiceState == .idle)
        #expect(spyInjector.pasted == ["สวัสดีครับ"])
        #expect(spyInjector.diffs.isEmpty)

        let setupJSON = try #require(transport.sentTexts.first)
        let setupObj = try #require(JSONSerialization.jsonObject(with: Data(setupJSON.utf8)) as? [String: Any])
        let setup = try #require(setupObj["setup"] as? [String: Any])
        let transcription = try #require(setup["inputAudioTranscription"] as? [String: Any])
        let vocab = try #require(transcription["customVocabulary"] as? [String])
        #expect(vocab.count == 1_000)

        // 3. Prior .error state is reset to .idle on voiceCoordinator too when secure input blocks PTT
        try keychain.deleteAPIKey()
        coordinator.pipelineController.onPushToTalkDown?()
        try await waitUntil {
            if case .error = coordinator.voiceCoordinator.state,
               case .error = coordinator.voiceState {
                return true
            }
            return false
        }
        if case .error = coordinator.voiceCoordinator.state {
            // Expected prior error
        } else {
            Issue.record("Expected prior .error state when API key deleted, got \(coordinator.voiceCoordinator.state)")
        }
        secureChecker.setActive(true)
        coordinator.pipelineController.onPushToTalkDown?()
        try await waitUntil {
            coordinator.voiceState == .idle && coordinator.voiceCoordinator.state == .idle
        }
        #expect(coordinator.voiceState == .idle)
        #expect(coordinator.voiceCoordinator.state == .idle)
    }

    @Test("Tier 5 Iter 2: updateEngineConfig cancels active PTT cleanly across controller rebuild")
    func updateEngineConfigCancelsActivePushToTalkCleanly() async throws {
        final class MockAudioCapture: AudioCaptureProviding, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var startCount = 0
            private(set) var stopCount = 0
            func startCapture(onFrame: @escaping @Sendable (Data) -> Void) throws {
                lock.withLock { startCount += 1 }
                onFrame(Data(repeating: 0x01, count: 3_200))
            }
            func stopCapture() -> Data? {
                lock.withLock { stopCount += 1 }
                return nil
            }
        }

        final class StubVoiceInjector: TextInjecting, @unchecked Sendable {
            func replaceWord(backspaceCount: Int, text: String) throws {}
            func typeDiff(backspaceCount: Int, appendText: String) throws {}
            func pasteText(_ text: String) throws {}
        }

        final class HoldingTransport: GeminiLiveTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var queue: [String] = [#"{"setupComplete":{}}"#]
            private var streamEndSeen = false
            private var closed = false

            func sendText(_ text: String) async throws {
                if text.contains("audioStreamEnd") {
                    lock.withLock {
                        if !streamEndSeen {
                            streamEndSeen = true
                            queue.append(#"{"serverContent":{"inputTranscription":{"text":"ok","languageCode":"en"}}}"#)
                            queue.append(#"{"serverContent":{"generationComplete":true}}"#)
                            queue.append(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_END"}}"#)
                        }
                    }
                }
            }

            func receiveText() async throws -> String {
                while true {
                    try Task.checkCancellation()
                    enum Step { case item(String), closed, wait }
                    let step: Step = lock.withLock {
                        if closed { return .closed }
                        if !queue.isEmpty {
                            return .item(queue.removeFirst())
                        }
                        return .wait
                    }
                    switch step {
                    case let .item(text):
                        return text
                    case .closed:
                        throw CancellationError()
                    case .wait:
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
            }

            func close() async {
                lock.withLock { closed = true }
            }
        }

        let suite = "com.tidaltype.tests.coord.pttcfg.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-coord-pttcfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let paths = AppPaths(
            appSupportDirectory: root.appendingPathComponent("TidalType", isDirectory: true)
        )
        let keychain = IsolatedInMemoryKeychain()
        try keychain.saveAPIKey("DUMMY_PTT_REBUILD_KEY")
        let audioCapture = MockAudioCapture()

        let voiceCoordinator = VoiceTypingCoordinator(
            keychainStore: keychain,
            permissionChecker: MockMicPermission(),
            audioCapture: audioCapture,
            textInjector: StubVoiceInjector(),
            transportFactory: { _, _ in HoldingTransport() },
            diffThrottleInterval: .zero,
            silenceTailDurationMs: 0
        )

        let coordinator = try AppCoordinator(
            paths: paths,
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: keychain,
            launchAtLoginController: NoOpLaunchController(),
            permissionChecker: NoOpPermissionChecker(),
            sleepObserver: NoOpSleepObserver(),
            notificationController: NoOpNotificationPoster(),
            inputSourceController: NoOpInputController(),
            perAppRuleStore: try PerAppRuleStore(storageURL: paths.perAppRulesURL),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            injector: StubTextInjector(),
            trustChecker: UntrustedChecker(),
            secureInputChecker: UnsecuredChecker(),
            voiceCoordinator: voiceCoordinator,
            thaiWords: ["สวัสดี"],
            englishWords: ["hello"],
            prefixWhitelist: ["pre"]
        )
        defer { coordinator.stop() }

        coordinator.start()
        let pttBinding = HotkeyBinding(keyCode: 49, modifiers: [.option], isModifierOnly: false)
        coordinator.updateHotkey(pttBinding, for: .pushToTalk)

        _ = coordinator.hotkeyRegistry.processTapEvent(
            type: .keyDown,
            keyCode: 49,
            flags: [.maskAlternate],
            isARepeat: false
        )
        #expect(coordinator.hotkeyRegistry.pushToTalkActive == true)
        try await waitUntil {
            coordinator.voiceCoordinator.state == .listening && coordinator.voiceState == .listening
        }
        #expect(audioCapture.startCount == 1)

        // Rebuild pipeline via updateEngineConfig while PTT is actively held
        let oldController = coordinator.pipelineController
        var nextConfig = coordinator.engineConfig
        nextConfig.quota = 0.22
        coordinator.updateEngineConfig(nextConfig)

        #expect(coordinator.pipelineController !== oldController)
        #expect(coordinator.voiceCoordinator.state == .idle)
        #expect(coordinator.voiceState == .idle)
        #expect(coordinator.hotkeyRegistry.pushToTalkActive == false)
        #expect(audioCapture.stopCount >= 1)
        #expect(coordinator.isPipelineRunning == true)

        // Allow any deferred callbackQueue/MainActor tasks from the stopped controller to settle
        try await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.voiceCoordinator.state == .idle)
        #expect(coordinator.voiceState == .idle)

        // Subsequent PTT press/release works on the rebuilt controller
        _ = coordinator.hotkeyRegistry.processTapEvent(
            type: .keyDown,
            keyCode: 49,
            flags: [.maskAlternate],
            isARepeat: false
        )
        try await waitUntil {
            coordinator.voiceCoordinator.state == .listening && coordinator.voiceState == .listening
        }
        #expect(audioCapture.startCount == 2)

        _ = coordinator.hotkeyRegistry.processTapEvent(
            type: .keyUp,
            keyCode: 49,
            flags: [],
            isARepeat: false
        )
        try await waitUntil {
            coordinator.voiceCoordinator.state == .idle && coordinator.voiceState == .idle
        }
        #expect(coordinator.voiceCoordinator.state == .idle)
        #expect(coordinator.voiceState == .idle)
    }

    @Test("Tier 5 Iter 5: setQuickPerAppMode preserves default terminal pasteboardOnRelease and prunes only default rules")
    func quickPerAppModePreservesTerminalPasteboardDefaults() throws {
        let (coordinator, _, suite, root) = try makeCoordinator()
        defer {
            coordinator.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        // 1. All 5 default terminals preserve pasteboardOnRelease when mode-only quick rule is applied and prune cleanly on nil.
        for bundleID in PerAppRuleStore.defaultPasteboardOnReleaseBundleIDs.sorted() {
            coordinator.perAppRuleStore.simulateApplicationActivation(bundleIdentifier: bundleID)
            #expect(coordinator.perAppRuleStore.resolvedPasteboardOnRelease(for: bundleID) == true)
            #expect(coordinator.perAppRuleStore.isPasteboardOnReleaseEnabledForActiveApp() == true)

            coordinator.setQuickPerAppMode(.disabled, for: bundleID)
            let disabledRule = try #require(coordinator.perAppRuleStore.rule(forBundleIdentifier: bundleID))
            #expect(disabledRule.correctionMode == .disabled)
            #expect(disabledRule.pasteboardOnRelease == true)
            #expect(coordinator.perAppRuleStore.resolvedPasteboardOnRelease(for: bundleID) == true)
            #expect(coordinator.perAppRuleStore.isPasteboardOnReleaseEnabledForActiveApp() == true)

            coordinator.setQuickPerAppMode(.manual, for: bundleID)
            let manualRule = try #require(coordinator.perAppRuleStore.rule(forBundleIdentifier: bundleID))
            #expect(manualRule.correctionMode == .manual)
            #expect(manualRule.pasteboardOnRelease == true)
            #expect(coordinator.perAppRuleStore.resolvedPasteboardOnRelease(for: bundleID) == true)

            coordinator.setQuickPerAppMode(nil, for: bundleID)
            #expect(coordinator.perAppRuleStore.rule(forBundleIdentifier: bundleID) == nil)
            #expect(coordinator.perAppRuleStore.resolvedPasteboardOnRelease(for: bundleID) == true)
            #expect(coordinator.perAppRuleStore.isPasteboardOnReleaseEnabledForActiveApp() == true)
        }

        // 2. Direct PerAppRule init defaults terminal pasteboardOnRelease to true unless explicitly overridden to false.
        let defaultTerminalRule = PerAppRule(bundleIdentifier: "com.apple.Terminal", correctionMode: .disabled)
        #expect(defaultTerminalRule.pasteboardOnRelease == true)

        let explicitFalseTerminal = PerAppRule(
            bundleIdentifier: "com.apple.Terminal",
            correctionMode: .disabled,
            pasteboardOnRelease: false
        )
        #expect(explicitFalseTerminal.pasteboardOnRelease == false)
        coordinator.upsertPerAppRule(explicitFalseTerminal)
        coordinator.setQuickPerAppMode(nil, for: "com.apple.Terminal")
        let keptTerminalOverride = try #require(coordinator.perAppRuleStore.rule(forBundleIdentifier: "com.apple.Terminal"))
        #expect(keptTerminalOverride.correctionMode == nil)
        #expect(keptTerminalOverride.pasteboardOnRelease == false)
        #expect(coordinator.perAppRuleStore.resolvedPasteboardOnRelease(for: "com.apple.Terminal") == false)

        // 3. Non-terminal mode-only rule prunes on nil, while explicit pasteboardOnRelease: true override is preserved.
        coordinator.setQuickPerAppMode(.manual, for: "com.apple.TextEdit")
        #expect(coordinator.perAppRuleStore.resolvedPasteboardOnRelease(for: "com.apple.TextEdit") == false)
        coordinator.setQuickPerAppMode(nil, for: "com.apple.TextEdit")
        #expect(coordinator.perAppRuleStore.rule(forBundleIdentifier: "com.apple.TextEdit") == nil)

        coordinator.upsertPerAppRule(
            PerAppRule(bundleIdentifier: "com.apple.TextEdit", correctionMode: .manual, pasteboardOnRelease: true)
        )
        coordinator.setQuickPerAppMode(nil, for: "com.apple.TextEdit")
        let keptTextEditOverride = try #require(coordinator.perAppRuleStore.rule(forBundleIdentifier: "com.apple.TextEdit"))
        #expect(keptTextEditOverride.correctionMode == nil)
        #expect(keptTextEditOverride.pasteboardOnRelease == true)
    }

    @Test("AppCoordinator wires production PTT threshold, preserves it across config updates, and supports remapping + recording suppression")
    func coordinatorProductionWiringRemappingAndRecording() throws {
        let suite = "com.tidaltype.tests.hotkeycoord.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-hotkeycoord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let paths = AppPaths(
            appSupportDirectory: root.appendingPathComponent("TidalType", isDirectory: true)
        )

        // 1. Default production AppCoordinator init wires SystemModifierKeyStateChecker + 150ms threshold
        let prodCoordinator = try AppCoordinator(
            paths: paths,
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: IsolatedInMemoryKeychain(),
            launchAtLoginController: NoOpLaunchController(),
            permissionChecker: NoOpPermissionChecker(),
            sleepObserver: NoOpSleepObserver(),
            notificationController: NoOpNotificationPoster(),
            inputSourceController: NoOpInputController(),
            perAppRuleStore: try PerAppRuleStore(storageURL: paths.perAppRulesURL),
            injector: StubTextInjector(),
            trustChecker: UntrustedChecker(),
            secureInputChecker: UnsecuredChecker(),
            thaiWords: ["สวัสดี"],
            englishWords: ["hello"],
            prefixWhitelist: ["pre"]
        )
        #expect(prodCoordinator.hotkeyBindings[.pushToTalk] == .defaultPushToTalk)
        let mirrorThreshold = Mirror(reflecting: prodCoordinator.hotkeyRegistry).children
            .first(where: { $0.label == "modifierHoldThreshold" })?.value as? Duration
        #expect(mirrorThreshold == HotkeyRegistry.defaultModifierHoldThreshold)
        let mirrorChecker = Mirror(reflecting: prodCoordinator.hotkeyRegistry).children
            .first(where: { $0.label == "modifierKeyStateChecker" })?.value as? (any ModifierKeyStateChecking)?
        #expect((mirrorChecker ?? nil) is SystemModifierKeyStateChecker)

        var nextConfig = prodCoordinator.engineConfig
        nextConfig.quota = 0.21
        prodCoordinator.updateEngineConfig(nextConfig)
        let rebuiltThreshold = Mirror(reflecting: prodCoordinator.hotkeyRegistry).children
            .first(where: { $0.label == "modifierHoldThreshold" })?.value as? Duration
        #expect(rebuiltThreshold == HotkeyRegistry.defaultModifierHoldThreshold)
        prodCoordinator.stop()

        // 2. Remapping & setRecordingHotkey integration with injected SpyCarbon + MockModifierChecker
        let spyCarbon = SpyCarbonHotKeyBackend()
        let mockKeyState = CoordinatorMockModifierChecker()
        let injectedRegistry = HotkeyRegistry(
            bindings: HotkeyBinding.defaultBindings,
            carbonBackend: spyCarbon,
            modifierKeyStateChecker: mockKeyState,
            modifierHoldThreshold: .zero
        )
        let coordinator = try AppCoordinator(
            paths: paths,
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: IsolatedInMemoryKeychain(),
            launchAtLoginController: NoOpLaunchController(),
            permissionChecker: NoOpPermissionChecker(),
            sleepObserver: NoOpSleepObserver(),
            notificationController: NoOpNotificationPoster(),
            inputSourceController: NoOpInputController(),
            perAppRuleStore: try PerAppRuleStore(storageURL: paths.perAppRulesURL),
            hotkeyRegistry: injectedRegistry,
            injector: StubTextInjector(),
            trustChecker: UntrustedChecker(),
            secureInputChecker: UnsecuredChecker(),
            thaiWords: ["สวัสดี"],
            englishWords: ["hello"],
            prefixWhitelist: ["pre"]
        )
        defer { coordinator.stop() }
        coordinator.start()

        #expect(spyCarbon.activeHotKeyCount == 3)

        coordinator.setRecordingHotkey(true)
        #expect(spyCarbon.activeHotKeyCount == 0)
        #expect(coordinator.hotkeyRegistry.isRecordingHotkey)
        mockKeyState.setPressed(61, isPressed: true)
        _ = coordinator.hotkeyRegistry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        #expect(!coordinator.hotkeyRegistry.pushToTalkActive)

        let rightCmd = HotkeyBinding(keyCode: 54, modifiers: [.command], isModifierOnly: true)
        coordinator.updateHotkey(rightCmd, for: .pushToTalk)
        coordinator.setRecordingHotkey(false)
        #expect(!coordinator.hotkeyRegistry.isRecordingHotkey)
        #expect(spyCarbon.activeHotKeyCount == 3)
        #expect(coordinator.hotkeyBindings[.pushToTalk] == rightCmd)
        #expect(coordinator.settingsStore.hotkeyBindings[.pushToTalk] == rightCmd)

        mockKeyState.setPressed(54, isPressed: true)
        _ = coordinator.hotkeyRegistry.processTapEvent(type: .flagsChanged, keyCode: 54, flags: [.maskCommand], isARepeat: false)
        #expect(coordinator.hotkeyRegistry.pushToTalkActive)

        mockKeyState.setPressed(54, isPressed: false)
        coordinator.recordActivatedBundle("com.apple.TextEdit")
        #expect(!coordinator.hotkeyRegistry.pushToTalkActive)

        coordinator.resetHotkeysToDefaults()
        #expect(coordinator.hotkeyBindings[.pushToTalk] == .defaultPushToTalk)
    }

    @Test("M1.85 F12: AppCoordinator persists autoLearnEnabled across config updates, refreshes UI wordlists, and clears LRU on unlearnUserWord")
    func coordinatorAutoLearnIntegration() async throws {
        let suite = "com.tidaltype.tests.autolearn.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-autolearn-coord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let paths = AppPaths(
            appSupportDirectory: root.appendingPathComponent("TidalType", isDirectory: true)
        )
        let tisBackend = SpyTISBackend()
        let tisController = TISInputSourceController(backend: tisBackend)
        try tisController.selectLanguage(.thai)

        let coordinator = try AppCoordinator(
            paths: paths,
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: IsolatedInMemoryKeychain(),
            launchAtLoginController: NoOpLaunchController(),
            permissionChecker: NoOpPermissionChecker(),
            sleepObserver: NoOpSleepObserver(),
            notificationController: NoOpNotificationPoster(),
            inputSourceController: tisController,
            perAppRuleStore: try PerAppRuleStore(storageURL: paths.perAppRulesURL),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: SpyCarbonHotKeyBackend()),
            injector: StubTextInjector(),
            trustChecker: UntrustedChecker(),
            secureInputChecker: UnsecuredChecker(),
            thaiWords: ["สวัสดี"],
            englishWords: ["hello"],
            prefixWhitelist: ["pre"]
        )
        defer { coordinator.stop() }

        #expect(coordinator.autoLearnEnabled == true)
        #expect(coordinator.pipelineController.autoLearnManager.isEnabled == true)

        coordinator.setAutoLearnEnabled(false)
        #expect(coordinator.autoLearnEnabled == false)
        #expect(coordinator.settingsStore.autoLearnEnabled == false)
        #expect(coordinator.pipelineController.autoLearnManager.isEnabled == false)

        // Propagates across updateEngineConfig
        var updatedConfig = coordinator.engineConfig
        updatedConfig.quota = 0.22
        coordinator.updateEngineConfig(updatedConfig)
        #expect(coordinator.autoLearnEnabled == false)
        #expect(coordinator.pipelineController.autoLearnManager.isEnabled == false)

        coordinator.setAutoLearnEnabled(true)
        #expect(coordinator.pipelineController.autoLearnManager.isEnabled == true)

        let mapper = LayoutMapper()
        let wrongLayoutZorba = mapper.translateString("zorba", from: .usQwerty, to: .thaiKedmanee)

        func triggerAutoLearnCycle() throws {
            try tisController.selectLanguage(.thai)
            for scalar in wrongLayoutZorba.unicodeScalars {
                let kc = mapper.keyCode(for: scalar, in: .thaiKedmanee)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                _ = try coordinator.pipelineController.processSimulatedKeyEvent(
                    RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
                )
            }
            _ = coordinator.manualConvert()
            _ = try coordinator.pipelineController.processSimulatedKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)
            )
        }

        // 1st confirmation -> count 1, not yet persisted
        try triggerAutoLearnCycle()
        #expect(coordinator.pipelineController.autoLearnManager.confirmationCount(for: "zorba", language: .english) == 1)
        #expect(!coordinator.englishUserDictionary.contains("zorba"))

        // unlearnUserWord clears LRU count even before promotion
        _ = coordinator.unlearnUserWord("zorba", language: .english)
        #expect(coordinator.pipelineController.autoLearnManager.confirmationCount(for: "zorba", language: .english) == 0)

        // 2x confirmations -> persists to user.en.txt & updates coordinator.englishUserWords
        try triggerAutoLearnCycle()
        #expect(coordinator.pipelineController.autoLearnManager.confirmationCount(for: "zorba", language: .english) == 1)
        try triggerAutoLearnCycle()

        let deadline = ContinuousClock.now + .seconds(1)
        while !coordinator.englishUserWords.contains("zorba") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coordinator.englishUserDictionary.contains("zorba"))
        #expect(coordinator.englishUserWords.contains("zorba"))
        let savedText = try String(contentsOf: paths.englishUserDictURL, encoding: .utf8)
        #expect(savedText.contains("zorba"))
    }
}

private final class CoordinatorMockModifierChecker: ModifierKeyStateChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var pressed: [UInt16: Bool] = [:]

    func setPressed(_ keyCode: UInt16, isPressed: Bool) {
        lock.withLock { pressed[keyCode] = isPressed }
    }

    func isKeyPressed(keyCode: UInt16) -> Bool? {
        lock.withLock { pressed[keyCode] }
    }
}

private struct MockMicPermission: MicrophonePermissionChecking {
    func authorizationStatus() -> AVAuthorizationStatus { .authorized }
    func requestAccess() async -> Bool { true }
}
