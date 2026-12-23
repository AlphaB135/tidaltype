import AppKit
import AVFoundation
import Combine
import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import VoiceKit

@MainActor
public final class AppCoordinator: ObservableObject {
    public typealias HotkeyRegistryFactory = @Sendable ([HotkeyAction: HotkeyBinding]) -> HotkeyRegistry
    public typealias PerAppRuleStoreFactory = @Sendable ([PerAppRule]) throws -> PerAppRuleStore
    public typealias InputSourceControllerFactory = @Sendable () -> any InputSourceControlling

    public let paths: AppPaths
    public let settingsStore: AppSettingsStore
    public let keychainStore: any KeychainStoring
    public let launchAtLoginController: any LaunchAtLoginControlling
    public let permissionChecker: any PermissionChecking
    public let sleepObserver: any WorkspaceSleepObserving
    public let notificationController: any UserNotificationPosting
    public private(set) var inputSourceController: any InputSourceControlling
    public private(set) var perAppRuleStore: PerAppRuleStore
    public private(set) var hotkeyRegistry: HotkeyRegistry
    public let undoManager: CorrectionUndoManager
    public let injector: any TextInjecting
    public let translator: any KeyTranslating
    public let trustChecker: any AccessibilityTrustChecking
    public let secureInputChecker: any SecureInputChecking
    public let thaiUserDictionary: UserDictionary
    public let englishUserDictionary: UserDictionary
    public let voiceCoordinator: VoiceTypingCoordinator
    public let userDictImporter: UserDictionaryImporter
    public let serviceHandler: ServiceHandler
    public private(set) var pipelineController: KeyPipelineController

    public let thaiLexicon: CompiledLexicon
    public let englishLexicon: CompiledLexicon
    public let prefixWhitelist: Set<String>

    private let selfBundleIdentifier: String?
    private let hotkeyRegistryFactory: HotkeyRegistryFactory?
    private let perAppRuleStoreFactory: PerAppRuleStoreFactory?
    private let inputSourceControllerFactory: InputSourceControllerFactory?
    private let activeInputSourceBox: ActiveInputSourceBox
    private let activePerAppStoreBox: PerAppRuleStoreBox
    private let autoLearnManager: AutoLearnManager
    private var appActivationObserver: NotificationTokenBox?
    private var permissionWatchTask: Task<Void, Never>?
    private var permissionWatchGeneration: UInt64 = 0
    private let permissionWatchInterval: Duration
    private var isStarted = false
    private var isSystemSleeping = false
    private var shouldResumeAfterWake = false

    internal var isPermissionWatcherActiveForTesting: Bool {
        permissionWatchTask != nil
    }

    internal var permissionWatchGenerationForTesting: UInt64 {
        permissionWatchGeneration
    }

    @Published public private(set) var correctionMode: CorrectionMode
    @Published public private(set) var effectiveMode: CorrectionMode
    @Published public private(set) var activeBundleIdentifier: String?
    @Published public private(set) var lastExternalBundleIdentifier: String?
    @Published public private(set) var currentLanguage: Language
    @Published public private(set) var isPipelineRunning: Bool = false
    @Published public private(set) var isEventTapActive: Bool = false
    @Published public private(set) var accessibilityGranted: Bool = false
    @Published public private(set) var microphoneStatus: AVAuthorizationStatus = .notDetermined
    @Published public private(set) var installedLanguages: (thai: Bool, english: Bool) = (false, false)
    @Published public private(set) var launchAtLoginStatus: LaunchAtLoginStatus
    @Published public private(set) var lastTapRecoveryDate: Date?
    @Published public private(set) var lastWakeRecoveryDate: Date?
    @Published public private(set) var lastCorrectionSummary: String?
    @Published public private(set) var statusMessage: String?
    @Published public private(set) var engineConfig: EngineConfig
    @Published public private(set) var allowTypoCorrection: Bool
    @Published public private(set) var autoLearnEnabled: Bool
    @Published public private(set) var correctionNotificationsEnabled: Bool
    @Published public private(set) var hotkeyBindings: [HotkeyAction: HotkeyBinding]
    @Published public private(set) var perAppRules: [PerAppRule]
    @Published public private(set) var englishUserWords: [String]
    @Published public private(set) var thaiUserWords: [String]
    public private(set) var customVocabularyCount: Int = 0
    @Published public private(set) var hasStoredAPIKey: Bool = false
    @Published public private(set) var voiceState: VoiceSessionState = .idle

    public init(
        paths: AppPaths = .live(),
        settingsStore: AppSettingsStore = AppSettingsStore(),
        keychainStore: any KeychainStoring = AppKeychainStore(),
        launchAtLoginController: any LaunchAtLoginControlling = SMAppServiceLaunchAtLoginController(),
        permissionChecker: any PermissionChecking = SystemPermissionChecker(),
        sleepObserver: any WorkspaceSleepObserving = SystemWorkspaceSleepObserver(),
        notificationController: any UserNotificationPosting = SystemUserNotificationController(),
        inputSourceController: any InputSourceControlling = TISInputSourceController(),
        perAppRuleStore: PerAppRuleStore? = nil,
        hotkeyRegistry: HotkeyRegistry? = nil,
        undoManager: CorrectionUndoManager = CorrectionUndoManager(),
        injector: any TextInjecting = TaggedCGEventInjector(),
        translator: any KeyTranslating = UCKeyTranslator(),
        trustChecker: any AccessibilityTrustChecking = SystemAccessibilityTrustChecker(),
        secureInputChecker: (any SecureInputChecking)? = nil,
        thaiUserDictionary: UserDictionary? = nil,
        englishUserDictionary: UserDictionary? = nil,
        voiceCoordinator: VoiceTypingCoordinator? = nil,
        voiceInjector: (any TextInjecting)? = nil,
        thaiWords: [String]? = nil,
        englishWords: [String]? = nil,
        prefixWhitelist: Set<String>? = nil,
        selfBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        hotkeyRegistryFactory: HotkeyRegistryFactory? = nil,
        perAppRuleStoreFactory: PerAppRuleStoreFactory? = nil,
        inputSourceControllerFactory: InputSourceControllerFactory? = nil,
        permissionWatchInterval: Duration = .milliseconds(1500)
    ) throws {
        self.paths = paths
        self.settingsStore = settingsStore
        self.keychainStore = keychainStore
        self.launchAtLoginController = launchAtLoginController
        self.permissionChecker = permissionChecker
        self.sleepObserver = sleepObserver
        self.notificationController = notificationController
        self.inputSourceController = inputSourceController
        self.undoManager = undoManager
        self.injector = injector
        self.translator = translator
        self.trustChecker = trustChecker
        self.secureInputChecker = secureInputChecker ?? SystemSecureInputChecker()
        self.userDictImporter = UserDictionaryImporter()
        self.selfBundleIdentifier = selfBundleIdentifier
        self.hotkeyRegistryFactory = hotkeyRegistryFactory
        self.perAppRuleStoreFactory = perAppRuleStoreFactory
        self.inputSourceControllerFactory = inputSourceControllerFactory
        self.permissionWatchInterval = permissionWatchInterval
        let inputBox = ActiveInputSourceBox(current: inputSourceController)
        self.activeInputSourceBox = inputBox

        let initialConfig = settingsStore.engineConfig
        let initialMode = settingsStore.globalCorrectionMode
        let initialHotkeys = settingsStore.hotkeyBindings
        let initialAutoLearn = settingsStore.autoLearnEnabled

        self.engineConfig = initialConfig
        self.allowTypoCorrection = settingsStore.allowTypoCorrection
        self.autoLearnEnabled = initialAutoLearn
        self.correctionNotificationsEnabled = settingsStore.correctionNotificationsEnabled
        self.autoLearnManager = AutoLearnManager(
            isEnabled: initialAutoLearn,
            storageURL: paths.autoLearnStateURL
        )
        self.correctionMode = initialMode
        self.effectiveMode = initialMode
        self.hotkeyBindings = initialHotkeys
        self.launchAtLoginStatus = launchAtLoginController.status

        if let perAppRuleStore {
            self.perAppRuleStore = perAppRuleStore
        } else {
            self.perAppRuleStore = try PerAppRuleStore(storageURL: paths.perAppRulesURL)
        }
        self.activePerAppStoreBox = PerAppRuleStoreBox(current: self.perAppRuleStore)
        self.perAppRules = self.perAppRuleStore.allRules()

        self.hotkeyRegistry = hotkeyRegistry ?? HotkeyRegistry(
            bindings: initialHotkeys,
            modifierKeyStateChecker: SystemModifierKeyStateChecker(),
            modifierHoldThreshold: HotkeyRegistry.defaultModifierHoldThreshold
        )

        if let thaiUserDictionary {
            self.thaiUserDictionary = thaiUserDictionary
        } else {
            self.thaiUserDictionary = try UserDictionary(fileURL: paths.thaiUserDictURL)
        }

        if let englishUserDictionary {
            self.englishUserDictionary = englishUserDictionary
        } else {
            self.englishUserDictionary = try UserDictionary(fileURL: paths.englishUserDictURL)
        }

        let initialThaiWords = self.thaiUserDictionary.allWords()
        let initialEnglishWords = self.englishUserDictionary.allWords()
        self.thaiUserWords = initialThaiWords
        self.englishUserWords = initialEnglishWords
        self.customVocabularyCount = Self.computeCustomVocabularyCount(
            thaiWords: initialThaiWords,
            englishWords: initialEnglishWords,
            limit: 1000
        )

        let resolvedThaiWords = try thaiWords ?? WordlistLoader.loadDefaultThaiWords()
        let resolvedEnglishWords = try englishWords ?? WordlistLoader.loadDefaultEnglishWords()
        let resolvedPrefixes = try prefixWhitelist ?? WordlistLoader.loadDefaultEnglishPrefixes()

        let compiledThai = CompiledLexicon(words: resolvedThaiWords)
        let compiledEnglish = CompiledLexicon(words: resolvedEnglishWords)
        self.thaiLexicon = compiledThai
        self.englishLexicon = compiledEnglish
        self.prefixWhitelist = resolvedPrefixes

        self.currentLanguage = inputSourceController.cachedOrCurrentLanguage() ?? .english
        self.accessibilityGranted = permissionChecker.isAccessibilityTrusted(prompt: false)
        self.microphoneStatus = permissionChecker.microphoneAuthorizationStatus()
        self.installedLanguages = inputSourceController.installedRequiredLanguages()
        self.hasStoredAPIKey = keychainStore.hasAPIKey()

        let handler = ServiceHandler(
            secureInputChecker: self.secureInputChecker,
            currentLanguageProvider: { [inputBox] in
                inputBox.current.cachedOrCurrentLanguage() ?? .english
            }
        )
        self.serviceHandler = handler

        let controller = Self.makePipelineController(
            config: initialConfig,
            thaiLexicon: compiledThai,
            englishLexicon: compiledEnglish,
            thaiUserDictionary: self.thaiUserDictionary,
            englishUserDictionary: self.englishUserDictionary,
            prefixWhitelist: resolvedPrefixes,
            injector: injector,
            inputSourceController: inputSourceController,
            perAppRuleStore: self.perAppRuleStore,
            hotkeyRegistry: self.hotkeyRegistry,
            undoManager: undoManager,
            translator: translator,
            trustChecker: trustChecker,
            secureInputChecker: self.secureInputChecker,
            globalCorrectionMode: initialMode,
            autoLearnEnabled: initialAutoLearn,
            autoLearnManager: self.autoLearnManager
        )
        self.pipelineController = controller

        let perAppStoreBox = self.activePerAppStoreBox
        self.voiceCoordinator = voiceCoordinator ?? VoiceTypingCoordinator.live(
            keychainStore: keychainStore,
            permissionChecker: VoicePermissionCheckerAdapter(permissionChecker),
            textInjector: voiceInjector ?? controller.makeVoiceTextInjector(),
            deletionGranularityProvider: {
                let store = perAppStoreBox.current
                return store.resolvedDeletionGranularity(for: store.activeBundleIdentifier)
            }
        )

        handler.onLanguageConverted = { [weak self] targetLanguage in
            guard let self else { return }
            try? self.inputSourceController.selectLanguage(targetLanguage)
            self.currentLanguage = targetLanguage
        }
        wireVoiceStateCallback()
        wirePipelineCallbacks(for: self.pipelineController)
    }

    deinit {
        permissionWatchTask?.cancel()
        appActivationObserver?.invalidate()
        sleepObserver.stopObserving()
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true
        isSystemSleeping = false

        notificationController.configure { [weak self] in
            Task { @MainActor in
                self?.undoLastCorrection()
            }
        }
        if settingsStore.correctionNotificationsEnabled {
            notificationController.requestAuthorizationIfNeeded()
        }

        sleepObserver.startObserving(
            onWillSleep: { [weak self] in
                Task { @MainActor in
                    self?.handleWillSleep()
                }
            },
            onDidWake: { [weak self] in
                Task { @MainActor in
                    self?.handleDidWake()
                }
            }
        )

        let token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .bundleIdentifier
            Task { @MainActor in
                self?.recordActivatedBundle(bundleID)
            }
        }
        appActivationObserver = NotificationTokenBox(token: token)

        startPipeline()
        refreshStatus()
        updatePermissionWatcherState()
    }

    public func stop() {
        isStarted = false
        isSystemSleeping = false
        shouldResumeAfterWake = false
        stopPermissionWatcher()
        sleepObserver.stopObserving()
        appActivationObserver?.invalidate()
        appActivationObserver = nil
        pipelineController.stop()
        voiceCoordinator.cancelPushToTalk()
        syncVoiceStateFromCoordinator(syncErrorStatus: false)
        syncPipelineFlags()
    }

    public func startPipeline() {
        do {
            try pipelineController.start(requireEventTap: false)
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription)
        }
        syncPipelineFlags()
        updatePermissionWatcherState()
    }

    public func stopPipeline() {
        shouldResumeAfterWake = false
        stopPermissionWatcher()
        pipelineController.stop()
        voiceCoordinator.cancelPushToTalk()
        syncVoiceStateFromCoordinator(syncErrorStatus: false)
        syncPipelineFlags()
    }

    public func restartPipeline() {
        if !isStarted {
            pipelineController.stop()
            voiceCoordinator.cancelPushToTalk()
            syncVoiceStateFromCoordinator(syncErrorStatus: false)
            start()
            return
        }
        pipelineController.stop()
        voiceCoordinator.cancelPushToTalk()
        syncVoiceStateFromCoordinator(syncErrorStatus: false)
        startPipeline()
        refreshStatus()
    }

    @discardableResult
    public func recoverEventTapIfNeeded() -> Bool {
        guard accessibilityGranted else { return false }
        if pipelineController.isEventTapActive {
            syncPipelineFlags()
            return true
        }
        if pipelineController.isRunning {
            do {
                try pipelineController.start(requireEventTap: true)
            } catch {
                // Keep running pipeline and any active voice session intact on transient tap failure.
            }
        } else if isStarted && !isSystemSleeping {
            startPipeline()
        }
        syncPipelineFlags()
        return isEventTapActive
    }

    public func clearVoiceErrorIfNeeded() {
        if case .error = voiceCoordinator.state {
            voiceCoordinator.cancelPushToTalk()
        }
        syncVoiceStateFromCoordinator(syncErrorStatus: false)
    }

    public func refreshStatus() {
        let nextAccessibility = permissionChecker.isAccessibilityTrusted(prompt: false)
        if accessibilityGranted != nextAccessibility {
            accessibilityGranted = nextAccessibility
        }
        applyMicrophoneStatus(permissionChecker.microphoneAuthorizationStatus())
        let nextInstalled = inputSourceController.installedRequiredLanguages()
        if installedLanguages.thai != nextInstalled.thai || installedLanguages.english != nextInstalled.english {
            installedLanguages = nextInstalled
        }
        let nextLaunchStatus = launchAtLoginController.status
        if launchAtLoginStatus != nextLaunchStatus {
            launchAtLoginStatus = nextLaunchStatus
        }
        let nextLanguage = inputSourceController.cachedOrCurrentLanguage() ?? .english
        if currentLanguage != nextLanguage {
            currentLanguage = nextLanguage
        }
        let nextHasAPIKey = keychainStore.hasAPIKey()
        if hasStoredAPIKey != nextHasAPIKey {
            hasStoredAPIKey = nextHasAPIKey
        }
        let nextNotifications = settingsStore.correctionNotificationsEnabled
        if correctionNotificationsEnabled != nextNotifications {
            correctionNotificationsEnabled = nextNotifications
        }
        syncPipelineFlags()
        if let active = perAppRuleStore.activeBundleIdentifier {
            recordActivatedBundle(active)
        }
        updatePermissionWatcherState()
    }

    private func applyMicrophoneStatus(_ next: AVAuthorizationStatus) {
        let previous = microphoneStatus
        if previous != next {
            microphoneStatus = next
        }
        if previous != .authorized && next == .authorized {
            clearVoiceErrorIfNeeded()
        }
    }

    private func updatePermissionWatcherState() {
        guard isStarted, !isSystemSleeping, isPipelineRunning else {
            stopPermissionWatcher()
            return
        }
        let needsWatch = !accessibilityGranted || !isEventTapActive
        if !needsWatch {
            stopPermissionWatcher()
            return
        }
        guard permissionWatchTask == nil else { return }
        permissionWatchGeneration &+= 1
        let generation = permissionWatchGeneration
        let baseInterval = permissionWatchInterval
        let maxBackoff = baseInterval * 16
        permissionWatchTask = Task { @MainActor [weak self] in
            var currentInterval = baseInterval
            var consecutiveTapFailures = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: currentInterval)
                guard !Task.isCancelled,
                      let self,
                      self.isStarted,
                      !self.isSystemSleeping,
                      self.isPipelineRunning,
                      self.permissionWatchGeneration == generation else {
                    break
                }
                let nextAccessibility = self.permissionChecker.isAccessibilityTrusted(prompt: false)
                let nextMicrophone = self.permissionChecker.microphoneAuthorizationStatus()
                let becameTrusted = !self.accessibilityGranted && nextAccessibility
                if nextAccessibility != self.accessibilityGranted {
                    self.accessibilityGranted = nextAccessibility
                }
                self.applyMicrophoneStatus(nextMicrophone)
                if nextAccessibility && !self.isEventTapActive {
                    if becameTrusted {
                        consecutiveTapFailures = 0
                    }
                    let recovered = self.recoverEventTapIfNeeded()
                    if recovered {
                        consecutiveTapFailures = 0
                        currentInterval = baseInterval
                    } else {
                        consecutiveTapFailures = min(consecutiveTapFailures + 1, 4)
                        let multiplier = 1 << consecutiveTapFailures
                        currentInterval = min(baseInterval * multiplier, maxBackoff)
                    }
                } else {
                    consecutiveTapFailures = 0
                    currentInterval = baseInterval
                }
                if self.accessibilityGranted && self.isEventTapActive {
                    break
                }
            }
            if let self, self.permissionWatchGeneration == generation {
                self.permissionWatchTask = nil
            }
        }
    }

    private func stopPermissionWatcher() {
        permissionWatchGeneration &+= 1
        permissionWatchTask?.cancel()
        permissionWatchTask = nil
    }

    public func requestAccessibilityPrompt() {
        _ = permissionChecker.isAccessibilityTrusted(prompt: true)
        refreshStatus()
        if accessibilityGranted && !isEventTapActive {
            _ = recoverEventTapIfNeeded()
        }
    }

    public func requestMicrophoneAccess() async {
        let granted = await permissionChecker.requestMicrophoneAccess()
        refreshStatus()
        if granted || microphoneStatus == .authorized {
            clearVoiceErrorIfNeeded()
        }
    }

    public func setCorrectionMode(_ mode: CorrectionMode) {
        pipelineController.globalCorrectionMode = mode
        settingsStore.globalCorrectionMode = mode
        correctionMode = mode
        effectiveMode = pipelineController.effectiveCorrectionMode
    }

    public func cycleCorrectionMode() {
        let next = pipelineController.cycleCorrectionMode()
        settingsStore.globalCorrectionMode = next
        correctionMode = next
        effectiveMode = pipelineController.effectiveCorrectionMode
    }

    @discardableResult
    public func manualConvert() -> SelectionConversionResult? {
        do {
            let result = try pipelineController.manualConvert()
            currentLanguage = inputSourceController.cachedOrCurrentLanguage() ?? currentLanguage
            return result
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription)
            return nil
        }
    }

    @discardableResult
    public func undoLastCorrection() -> CorrectionRecord? {
        do {
            let record = try pipelineController.undoLastCorrection()
            if record != nil {
                lastCorrectionSummary = nil
                syncUserDictionaryWords()
                let nextLang = inputSourceController.cachedOrCurrentLanguage() ?? currentLanguage
                if currentLanguage != nextLang {
                    currentLanguage = nextLang
                }
            }
            return record
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription)
            return nil
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try launchAtLoginController.setEnabled(enabled)
            statusMessage = nil
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription)
        }
        let nextStatus = launchAtLoginController.status
        if launchAtLoginStatus != nextStatus {
            launchAtLoginStatus = nextStatus
        }
    }

    public func setCorrectionNotificationsEnabled(_ enabled: Bool) {
        settingsStore.correctionNotificationsEnabled = enabled
        if correctionNotificationsEnabled != enabled {
            correctionNotificationsEnabled = enabled
        }
        if enabled {
            notificationController.requestAuthorizationIfNeeded()
        }
    }

    public func setAutoLearnEnabled(_ enabled: Bool) {
        settingsStore.autoLearnEnabled = enabled
        autoLearnEnabled = enabled
        pipelineController.setAutoLearnEnabled(enabled)
    }

    public func updateEngineConfig(_ newConfig: EngineConfig) {
        settingsStore.engineConfig = newConfig
        let sanitized = settingsStore.engineConfig
        engineConfig = sanitized
        allowTypoCorrection = settingsStore.allowTypoCorrection

        let wasRunning = pipelineController.isRunning
        pipelineController.stop()
        voiceCoordinator.cancelPushToTalk()
        syncVoiceStateFromCoordinator(syncErrorStatus: false)

        let freshRuleStore = rebuildPerAppRuleStore()
        let freshHotkeyRegistry = rebuildHotkeyRegistry()
        let freshInputSourceController = rebuildInputSourceController()

        perAppRuleStore = freshRuleStore
        activePerAppStoreBox.set(freshRuleStore)
        hotkeyRegistry = freshHotkeyRegistry
        inputSourceController = freshInputSourceController
        activeInputSourceBox.set(freshInputSourceController)

        let rebuilt = buildPipelineController(config: sanitized)
        wirePipelineCallbacks(for: rebuilt)
        pipelineController = rebuilt

        perAppRules = perAppRuleStore.allRules()
        installedLanguages = inputSourceController.installedRequiredLanguages()
        currentLanguage = inputSourceController.cachedOrCurrentLanguage() ?? currentLanguage

        if wasRunning {
            startPipeline()
        } else {
            syncPipelineFlags()
        }
    }

    public func setAllowTypoCorrection(_ allowed: Bool) {
        settingsStore.allowTypoCorrection = allowed
        updateEngineConfig(settingsStore.engineConfig)
    }

    public func resetEngineConfigToDefaults() {
        settingsStore.resetEngineConfig()
        updateEngineConfig(settingsStore.engineConfig)
    }

    public func setRecordingHotkey(_ recording: Bool) {
        hotkeyRegistry.setRecordingHotkey(recording)
    }

    public func updateHotkey(_ binding: HotkeyBinding, for action: HotkeyAction) {
        var updated = hotkeyBindings
        updated[action] = binding
        settingsStore.hotkeyBindings = updated
        hotkeyBindings = settingsStore.hotkeyBindings
        hotkeyRegistry.setBinding(binding, for: action)
    }

    public func resetHotkeysToDefaults() {
        settingsStore.resetHotkeys()
        let defaults = settingsStore.hotkeyBindings
        hotkeyBindings = defaults
        for action in HotkeyAction.allCases {
            if let binding = defaults[action] {
                hotkeyRegistry.setBinding(binding, for: action)
            }
        }
    }

    public func upsertPerAppRule(_ rule: PerAppRule) {
        perAppRuleStore.setRule(rule)
        do {
            try perAppRuleStore.save()
            statusMessage = nil
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription)
        }
        perAppRules = perAppRuleStore.allRules()
        effectiveMode = pipelineController.effectiveCorrectionMode
    }

    public func removePerAppRule(forBundleIdentifier bundleID: String) {
        perAppRuleStore.removeRule(forBundleIdentifier: bundleID)
        do {
            try perAppRuleStore.save()
            statusMessage = nil
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription)
        }
        perAppRules = perAppRuleStore.allRules()
        effectiveMode = pipelineController.effectiveCorrectionMode
    }

    public func setQuickPerAppMode(_ mode: CorrectionMode?, for bundleID: String) {
        guard !bundleID.isEmpty else { return }
        if var existing = perAppRuleStore.rule(forBundleIdentifier: bundleID) {
            existing.correctionMode = mode
            let defaultPasteboard = PerAppRuleStore.defaultPasteboardOnReleaseBundleIDs.contains(bundleID)
            let defaultPreferAX = PerAppRuleStore.defaultPreferAXRangeReplacement(for: bundleID)
            if existing.correctionMode == nil
                && existing.preferredLanguage == nil
                && existing.pasteboardOnRelease == defaultPasteboard
                && existing.deletionGranularity == nil
                && existing.preferAXRangeReplacement == defaultPreferAX {
                removePerAppRule(forBundleIdentifier: bundleID)
            } else {
                upsertPerAppRule(existing)
            }
        } else if let mode {
            upsertPerAppRule(
                PerAppRule(
                    bundleIdentifier: bundleID,
                    correctionMode: mode,
                    pasteboardOnRelease: perAppRuleStore.resolvedPasteboardOnRelease(for: bundleID),
                    preferAXRangeReplacement: perAppRuleStore.resolvedPreferAXRangeReplacement(for: bundleID)
                )
            )
        }
    }

    @discardableResult
    public func learnUserWord(_ word: String, language: Language) -> Bool {
        do {
            let added: Bool
            switch language {
            case .english:
                added = try englishUserDictionary.learnWord(word)
                if added {
                    _ = pipelineController.wordBuffer.englishFilter.learnWord(word)
                    syncUserDictionaryWords()
                }
            case .thai:
                added = try thaiUserDictionary.learnWord(word)
                if added {
                    _ = pipelineController.wordBuffer.thaiFilter.learnWord(word)
                    syncUserDictionaryWords()
                }
            }
            if added {
                autoLearnManager.clearPendingEntry(word: word, language: language)
            }
            statusMessage = nil
            return added
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    public func unlearnUserWord(_ word: String, language: Language) -> Bool {
        do {
            let removed: Bool
            switch language {
            case .english:
                removed = try englishUserDictionary.unlearnWord(word)
                if removed {
                    _ = pipelineController.wordBuffer.englishFilter.unlearnWord(word)
                    syncUserDictionaryWords()
                }
            case .thai:
                removed = try thaiUserDictionary.unlearnWord(word)
                if removed {
                    _ = pipelineController.wordBuffer.thaiFilter.unlearnWord(word)
                    syncUserDictionaryWords()
                }
            }
            autoLearnManager.handleUndo(word: word, language: language)
            statusMessage = nil
            return removed
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    public func importUserDictionaries(from urls: [URL]) -> UserDictImportReport? {
        guard !urls.isEmpty else { return nil }
        let buffer = pipelineController.wordBuffer
        defer {
            syncUserDictionaryWords()
        }
        do {
            let report = try userDictImporter.importUserDictionaries(
                from: urls,
                englishDictionary: englishUserDictionary,
                thaiDictionary: thaiUserDictionary,
                englishFilter: buffer.englishFilter,
                thaiFilter: buffer.thaiFilter
            )
            statusMessage = report.summaryText
            return report
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription)
            return nil
        }
    }

    @discardableResult
    public func importUserDictionariesAsync(from urls: [URL]) async -> UserDictImportReport? {
        guard !urls.isEmpty else { return nil }
        let importer = userDictImporter
        let englishDict = englishUserDictionary
        let thaiDict = thaiUserDictionary
        let initialBuffer = pipelineController.wordBuffer
        defer {
            let currentBuffer = pipelineController.wordBuffer
            if currentBuffer !== initialBuffer {
                _ = currentBuffer.englishFilter.learnWords(englishDict.allWords())
                _ = currentBuffer.thaiFilter.learnWords(thaiDict.allWords())
            }
            syncUserDictionaryWords()
        }
        do {
            let report = try await Task.detached(priority: .userInitiated) {
                try importer.importUserDictionaries(
                    from: urls,
                    englishDictionary: englishDict,
                    thaiDictionary: thaiDict,
                    englishFilter: initialBuffer.englishFilter,
                    thaiFilter: initialBuffer.thaiFilter
                )
            }.value
            statusMessage = report.summaryText
            return report
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription)
            return nil
        }
    }

    @discardableResult
    public func saveAPIKey(_ rawKey: String) -> Bool {
        do {
            try keychainStore.saveAPIKey(rawKey)
            let nextHasKey = keychainStore.hasAPIKey()
            if hasStoredAPIKey != nextHasKey {
                hasStoredAPIKey = nextHasKey
            }
            clearVoiceErrorIfNeeded()
            statusMessage = hasStoredAPIKey ? "Gemini API key saved to Keychain." : "Keychain entry cleared."
            return true
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription, apiKey: rawKey)
            return false
        }
    }

    @discardableResult
    public func deleteAPIKey() -> Bool {
        do {
            try keychainStore.deleteAPIKey()
            if hasStoredAPIKey {
                hasStoredAPIKey = false
            }
            clearVoiceErrorIfNeeded()
            statusMessage = "Gemini API key removed from Keychain."
            return true
        } catch {
            statusMessage = SecretScrubber.scrub(error.localizedDescription)
            return false
        }
    }

    public func combinedCustomVocabulary(limit: Int = 1000) -> [String] {
        guard limit > 0 else { return [] }
        var combined: [String] = []
        var seen: Set<String> = []
        for word in thaiUserWords + englishUserWords {
            if seen.insert(word).inserted {
                combined.append(word)
                if combined.count >= limit {
                    break
                }
            }
        }
        return combined
    }

    // MARK: - Test & Sleep/Wake Hooks

    public func handleWillSleep() {
        isSystemSleeping = true
        stopPermissionWatcher()
        let running = pipelineController.isRunning
        shouldResumeAfterWake = shouldResumeAfterWake || running
        if running {
            pipelineController.stop()
        }
        voiceCoordinator.cancelPushToTalk()
        syncVoiceStateFromCoordinator(syncErrorStatus: false)
        syncPipelineFlags()
    }

    public func handleDidWake() {
        isSystemSleeping = false
        lastWakeRecoveryDate = Date()
        if shouldResumeAfterWake {
            shouldResumeAfterWake = false
            startPipeline()
        }
        refreshStatus()
    }

    public func recordActivatedBundle(_ bundleID: String?) {
        if activeBundleIdentifier != bundleID {
            activeBundleIdentifier = bundleID
        }
        if let bundleID, !bundleID.isEmpty, bundleID != selfBundleIdentifier {
            if lastExternalBundleIdentifier != bundleID {
                lastExternalBundleIdentifier = bundleID
            }
        }
        hotkeyRegistry.reconcileActivePushToTalkState()
        let nextEffective = pipelineController.effectiveCorrectionMode
        if effectiveMode != nextEffective {
            effectiveMode = nextEffective
        }
    }

    // MARK: - Private Helpers

    private func buildPipelineController(config: EngineConfig) -> KeyPipelineController {
        Self.makePipelineController(
            config: config,
            thaiLexicon: thaiLexicon,
            englishLexicon: englishLexicon,
            thaiUserDictionary: thaiUserDictionary,
            englishUserDictionary: englishUserDictionary,
            prefixWhitelist: prefixWhitelist,
            injector: injector,
            inputSourceController: inputSourceController,
            perAppRuleStore: perAppRuleStore,
            hotkeyRegistry: hotkeyRegistry,
            undoManager: undoManager,
            translator: translator,
            trustChecker: trustChecker,
            secureInputChecker: secureInputChecker,
            globalCorrectionMode: settingsStore.globalCorrectionMode,
            autoLearnEnabled: settingsStore.autoLearnEnabled,
            autoLearnManager: autoLearnManager
        )
    }

    private static func makePipelineController(
        config: EngineConfig,
        thaiLexicon: CompiledLexicon,
        englishLexicon: CompiledLexicon,
        thaiUserDictionary: UserDictionary,
        englishUserDictionary: UserDictionary,
        prefixWhitelist: Set<String>,
        injector: any TextInjecting,
        inputSourceController: any InputSourceControlling,
        perAppRuleStore: PerAppRuleStore,
        hotkeyRegistry: HotkeyRegistry,
        undoManager: CorrectionUndoManager,
        translator: any KeyTranslating,
        trustChecker: any AccessibilityTrustChecking,
        secureInputChecker: any SecureInputChecking,
        globalCorrectionMode: CorrectionMode,
        autoLearnEnabled: Bool,
        autoLearnManager: AutoLearnManager
    ) -> KeyPipelineController {
        let thaiFilter = TrieFilter(
            lexicon: thaiLexicon,
            userWords: thaiUserDictionary.allWords(),
            config: config
        )
        let englishFilter = TrieFilter(
            lexicon: englishLexicon,
            userWords: englishUserDictionary.allWords(),
            config: config
        )
        let decider = CorrectionDecider(config: config)
        return KeyPipelineController(
            injector: injector,
            inputSourceController: inputSourceController,
            perAppRuleStore: perAppRuleStore,
            hotkeyRegistry: hotkeyRegistry,
            undoManager: undoManager,
            selectionConverter: SelectionConverter(secureInputChecker: secureInputChecker),
            translator: translator,
            trustChecker: trustChecker,
            secureInputChecker: secureInputChecker,
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            thaiUserDictionary: thaiUserDictionary,
            englishUserDictionary: englishUserDictionary,
            prefixWhitelist: prefixWhitelist,
            decider: decider,
            globalCorrectionMode: globalCorrectionMode,
            autoLearnEnabled: autoLearnEnabled,
            autoLearnManager: autoLearnManager
        )
    }

    private func rebuildPerAppRuleStore() -> PerAppRuleStore {
        let currentRules = perAppRuleStore.allRules()
        let previousActiveBundle = perAppRuleStore.activeBundleIdentifier
        if let perAppRuleStoreFactory, let custom = try? perAppRuleStoreFactory(currentRules) {
            if let previousActiveBundle {
                custom.simulateApplicationActivation(bundleIdentifier: previousActiveBundle)
            }
            return custom
        }
        guard let fresh = try? PerAppRuleStore(
            rules: currentRules,
            workspaceObserver: perAppRuleStore.workspaceObserver,
            storageURL: perAppRuleStore.storageURL
        ) else {
            let fallback = PerAppRuleStore(
                rules: currentRules,
                workspaceObserver: perAppRuleStore.workspaceObserver
            )
            if let previousActiveBundle {
                fallback.simulateApplicationActivation(bundleIdentifier: previousActiveBundle)
            }
            return fallback
        }
        let desiredIDs = Set(currentRules.map(\.bundleIdentifier))
        for loaded in fresh.allRules() where !desiredIDs.contains(loaded.bundleIdentifier) {
            fresh.removeRule(forBundleIdentifier: loaded.bundleIdentifier)
        }
        for rule in currentRules {
            fresh.setRule(rule)
        }
        if let previousActiveBundle {
            fresh.simulateApplicationActivation(bundleIdentifier: previousActiveBundle)
        }
        return fresh
    }

    private func rebuildHotkeyRegistry() -> HotkeyRegistry {
        if let hotkeyRegistryFactory {
            return hotkeyRegistryFactory(hotkeyBindings)
        }
        var carbonBackend: (any CarbonHotKeyBackend)? = SystemCarbonHotKeyBackend()
        var modifierKeyStateChecker: (any ModifierKeyStateChecking)? = nil
        var modifierHoldThreshold: Duration = .zero
        var wasRecording = false
        for child in Mirror(reflecting: hotkeyRegistry).children {
            if child.label == "carbonBackend",
               let extracted = child.value as? (any CarbonHotKeyBackend)? {
                carbonBackend = extracted
            } else if child.label == "modifierKeyStateChecker",
                      let extracted = child.value as? (any ModifierKeyStateChecking)? {
                modifierKeyStateChecker = extracted
            } else if child.label == "modifierHoldThreshold",
                      let extracted = child.value as? Duration {
                modifierHoldThreshold = extracted
            } else if child.label == "_isRecordingHotkey",
                      let extracted = child.value as? Bool {
                wasRecording = extracted
            }
        }
        let rebuilt = HotkeyRegistry(
            bindings: hotkeyBindings,
            carbonBackend: carbonBackend,
            modifierKeyStateChecker: modifierKeyStateChecker,
            modifierHoldThreshold: modifierHoldThreshold
        )
        if wasRecording {
            rebuilt.setRecordingHotkey(true)
        }
        return rebuilt
    }

    private func rebuildInputSourceController() -> any InputSourceControlling {
        if let inputSourceControllerFactory {
            return inputSourceControllerFactory()
        }
        guard let tis = inputSourceController as? TISInputSourceController else {
            return inputSourceController
        }
        var backend: any TISSystemBackend = SystemTISBackend()
        var selfNotificationWindow: Duration = .milliseconds(400)
        var clock: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
        for child in Mirror(reflecting: tis).children {
            if child.label == "backend", let extracted = child.value as? any TISSystemBackend {
                backend = extracted
            } else if child.label == "selfNotificationWindow", let extracted = child.value as? Duration {
                selfNotificationWindow = extracted
            } else if child.label == "clock",
                      let extracted = child.value as? (@Sendable () -> ContinuousClock.Instant) {
                clock = extracted
            }
        }
        return TISInputSourceController(
            backend: backend,
            selfNotificationWindow: selfNotificationWindow,
            clock: clock
        )
    }

    private func wirePipelineCallbacks(for controller: KeyPipelineController) {
        controller.onModeChanged = { [weak self, weak controller] mode in
            Task { @MainActor in
                guard let self, let controller, self.pipelineController === controller else { return }
                self.settingsStore.globalCorrectionMode = mode
                if self.correctionMode != mode {
                    self.correctionMode = mode
                }
                let nextEffective = controller.effectiveCorrectionMode
                if self.effectiveMode != nextEffective {
                    self.effectiveMode = nextEffective
                }
            }
        }
        controller.onCorrectionApplied = { [weak self, weak controller] record in
            Task { @MainActor in
                guard let self, let controller, self.pipelineController === controller else { return }
                let summary = "\(record.originalRawText) -> \(record.replacementText)"
                if self.lastCorrectionSummary != summary {
                    self.lastCorrectionSummary = summary
                }
                if self.currentLanguage != record.targetLanguage {
                    self.currentLanguage = record.targetLanguage
                }
                if self.settingsStore.correctionNotificationsEnabled {
                    self.notificationController.postCorrectionNotification(
                        original: record.originalRawText,
                        replacement: record.replacementText,
                        targetLanguage: record.targetLanguage
                    )
                }
            }
        }
        controller.onExternalLanguageChange = { [weak self, weak controller] language in
            Task { @MainActor in
                guard let self, let controller, self.pipelineController === controller else { return }
                if self.currentLanguage != language {
                    self.currentLanguage = language
                }
            }
        }
        controller.onEventTapAvailabilityChanged = { [weak self, weak controller] active in
            Task { @MainActor in
                guard let self, let controller, self.pipelineController === controller else { return }
                if self.isEventTapActive != active {
                    self.isEventTapActive = active
                }
                let nextRunning = controller.isRunning
                if self.isPipelineRunning != nextRunning {
                    self.isPipelineRunning = nextRunning
                }
                self.updatePermissionWatcherState()
            }
        }
        controller.onTapDisabledRecovered = { [weak self, weak controller] in
            Task { @MainActor in
                guard let self, let controller, self.pipelineController === controller else { return }
                self.lastTapRecoveryDate = Date()
                let nextTapActive = controller.isEventTapActive
                if self.isEventTapActive != nextTapActive {
                    self.isEventTapActive = nextTapActive
                }
            }
        }
        controller.onUserDictionariesChanged = { [weak self, weak controller] in
            Task { @MainActor in
                guard let self, let controller, self.pipelineController === controller else { return }
                self.syncUserDictionaryWords()
            }
        }
        controller.onPushToTalkDown = { [weak self, weak controller] in
            Task { @MainActor in
                guard let self, let controller, self.pipelineController === controller else { return }
                guard !self.secureInputChecker.isSecureInputActive() else {
                    if self.voiceCoordinator.state != .idle {
                        self.voiceCoordinator.cancelPushToTalk()
                    }
                    self.syncVoiceStateFromCoordinator(syncErrorStatus: false)
                    return
                }
                self.voiceCoordinator.beginPushToTalk(
                    customVocabulary: self.combinedCustomVocabulary(limit: 1000),
                    pasteboardFallback: self.perAppRuleStore.isPasteboardOnReleaseEnabledForActiveApp()
                )
                self.syncVoiceStateFromCoordinator(syncErrorStatus: true)
            }
        }
        controller.onPushToTalkUp = { [weak self, weak controller] in
            Task { @MainActor in
                guard let self, let controller, self.pipelineController === controller else { return }
                self.voiceCoordinator.endPushToTalk()
                self.syncVoiceStateFromCoordinator(syncErrorStatus: false)
            }
        }
        controller.onPushToTalkCancel = { [weak self, weak controller] in
            Task { @MainActor in
                guard let self, let controller, self.pipelineController === controller else { return }
                self.voiceCoordinator.cancelPushToTalk()
                self.syncVoiceStateFromCoordinator(syncErrorStatus: false)
            }
        }
    }

    private func wireVoiceStateCallback() {
        voiceCoordinator.onStateChanged = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.syncVoiceStateFromCoordinator(syncErrorStatus: true)
            }
        }
    }

    private func syncVoiceStateFromCoordinator(syncErrorStatus: Bool) {
        let current = voiceCoordinator.state
        let changed = (voiceState != current)
        if changed {
            voiceState = current
        }
        if (changed || syncErrorStatus), case let .error(message) = current {
            if statusMessage != message {
                statusMessage = message
            }
        }
    }

    private func syncUserDictionaryWords() {
        let nextEnglish = englishUserDictionary.allWords()
        let nextThai = thaiUserDictionary.allWords()
        customVocabularyCount = Self.computeCustomVocabularyCount(
            thaiWords: nextThai,
            englishWords: nextEnglish,
            limit: 1000
        )
        if englishUserWords != nextEnglish {
            englishUserWords = nextEnglish
        }
        if thaiUserWords != nextThai {
            thaiUserWords = nextThai
        }
    }

    private static func computeCustomVocabularyCount(
        thaiWords: [String],
        englishWords: [String],
        limit: Int
    ) -> Int {
        guard limit > 0 else { return 0 }
        var seen: Set<String> = []
        seen.reserveCapacity(min(limit, thaiWords.count + englishWords.count))
        for word in thaiWords {
            seen.insert(word)
            if seen.count >= limit {
                return limit
            }
        }
        for word in englishWords {
            seen.insert(word)
            if seen.count >= limit {
                return limit
            }
        }
        return seen.count
    }

    private func syncPipelineFlags() {
        let nextRunning = pipelineController.isRunning
        if isPipelineRunning != nextRunning {
            isPipelineRunning = nextRunning
        }
        let nextTapActive = pipelineController.isEventTapActive
        if isEventTapActive != nextTapActive {
            isEventTapActive = nextTapActive
        }
        let nextMode = pipelineController.globalCorrectionMode
        if correctionMode != nextMode {
            correctionMode = nextMode
        }
        let nextEffective = pipelineController.effectiveCorrectionMode
        if effectiveMode != nextEffective {
            effectiveMode = nextEffective
        }
    }
}

private final class ActiveInputSourceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: any InputSourceControlling

    init(current: any InputSourceControlling) {
        self.storage = current
    }

    var current: any InputSourceControlling {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ next: any InputSourceControlling) {
        lock.lock()
        storage = next
        lock.unlock()
    }
}

private final class PerAppRuleStoreBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: PerAppRuleStore

    init(current: PerAppRuleStore) {
        self.storage = current
    }

    var current: PerAppRuleStore {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ next: PerAppRuleStore) {
        lock.lock()
        storage = next
        lock.unlock()
    }
}

private struct VoicePermissionCheckerAdapter: MicrophonePermissionChecking {
    private let permissionChecker: any PermissionChecking

    init(_ permissionChecker: any PermissionChecking) {
        self.permissionChecker = permissionChecker
    }

    func authorizationStatus() -> AVAuthorizationStatus {
        permissionChecker.microphoneAuthorizationStatus()
    }

    func requestAccess() async -> Bool {
        await permissionChecker.requestMicrophoneAccess()
    }
}

private final class NotificationTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token: NSObjectProtocol?

    init(token: NSObjectProtocol) {
        self.token = token
    }

    func invalidate() {
        lock.lock()
        let old = token
        token = nil
        lock.unlock()
        if let old {
            NSWorkspace.shared.notificationCenter.removeObserver(old)
        }
    }

    deinit {
        invalidate()
    }
}
