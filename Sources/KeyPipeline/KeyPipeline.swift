import CoreGraphics
import Foundation
import LangEngine
import LayoutKit

public protocol InputSourceControlling: Sendable {
    func currentLanguage() -> Language?
    func cachedOrCurrentLanguage() -> Language?
    func selectLanguage(_ language: Language) throws
    func selectLanguageFromWorker(
        _ language: Language,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws
    @discardableResult
    func waitForPendingWorkerSwitch(
        timeout: Duration,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> Bool
    func installedRequiredLanguages() -> (thai: Bool, english: Bool)
}

public extension InputSourceControlling {
    func cachedOrCurrentLanguage() -> Language? {
        currentLanguage()
    }

    func selectLanguageFromWorker(
        _ language: Language,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws {
        guard !isCancelled() else { return }
        try selectLanguage(language)
    }

    @discardableResult
    func waitForPendingWorkerSwitch(
        timeout: Duration,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> Bool {
        true
    }
}

public enum KeyPipelineError: Error, Equatable, Sendable {
    case accessibilityNotTrusted
    case eventTapCreationFailed
}

public final class KeyPipelineController: @unchecked Sendable {
    private enum LifecyclePhase: Equatable {
        case stopped
        case starting
        case running
    }

    private let stateLock = NSLock()
    private let lifecycleLock = NSLock()
    private var lifecyclePhase: LifecyclePhase = .stopped
    private var lifecycleEpoch: UInt64 = 0
    private var _globalCorrectionMode: CorrectionMode
    private var _isRunning = false
    private var _thaiFilter: TrieFilter?
    private var _englishFilter: TrieFilter?
    private var _prefixWhitelist: Set<String>
    private var _wordBuffer: WordBuffer?
    private var workerThread: KeyWorkerThread?
    private var workerCancellation: CancellationFlag?
    private var eventTapHook: CGEventTapHook?
    private var _fallbackLanguage: Language = .english

    public let injector: any TextInjecting
    public let inputSourceController: (any InputSourceControlling)?
    public let perAppRuleStore: PerAppRuleStore
    public let hotkeyRegistry: HotkeyRegistry
    public let undoManager: CorrectionUndoManager
    public let selectionConverter: SelectionConverter
    public let translator: any KeyTranslating
    public let recoveryCoordinator: ReplacementRecoveryCoordinator
    public let trustChecker: any AccessibilityTrustChecking
    public let secureInputChecker: any SecureInputChecking
    public let recoveryPoster: (any SyntheticEventPosting)?
    public let wakeSignal: WorkerWakeSignal
    public let decider: CorrectionDecider
    public let thaiUserDictionary: UserDictionary?
    public let englishUserDictionary: UserDictionary?
    public let autoLearnManager: AutoLearnManager

    public var onPushToTalkDown: (@Sendable () -> Void)? {
        get { hotkeyRegistry.onPushToTalkDown }
        set { hotkeyRegistry.onPushToTalkDown = newValue }
    }

    public var onPushToTalkUp: (@Sendable () -> Void)? {
        get { hotkeyRegistry.onPushToTalkUp }
        set { hotkeyRegistry.onPushToTalkUp = newValue }
    }

    public var onPushToTalkCancel: (@Sendable () -> Void)? {
        get { hotkeyRegistry.onPushToTalkCancel }
        set { hotkeyRegistry.onPushToTalkCancel = newValue }
    }

    public var onModeChanged: (@Sendable (CorrectionMode) -> Void)?
    public var onCorrectionApplied: (@Sendable (CorrectionRecord) -> Void)?
    public var onEventTapAvailabilityChanged: (@Sendable (Bool) -> Void)?
    public var onTapDisabledRecovered: (@Sendable () -> Void)?
    public var onUserDictionariesChanged: (@Sendable () -> Void)?
    public var onExternalLanguageChange: (@Sendable (Language) -> Void)?

    public convenience init() {
        self.init(
            injector: TaggedCGEventInjector(),
            inputSourceController: TISInputSourceController()
        )
    }

    public init(
        injector: any TextInjecting,
        inputSourceController: (any InputSourceControlling)? = nil,
        perAppRuleStore: PerAppRuleStore = PerAppRuleStore(),
        hotkeyRegistry: HotkeyRegistry = HotkeyRegistry(),
        undoManager: CorrectionUndoManager = CorrectionUndoManager(),
        selectionConverter: SelectionConverter = SelectionConverter(),
        translator: any KeyTranslating = UCKeyTranslator(),
        recoveryCoordinator: ReplacementRecoveryCoordinator = ReplacementRecoveryCoordinator(),
        trustChecker: any AccessibilityTrustChecking = SystemAccessibilityTrustChecker(),
        secureInputChecker: (any SecureInputChecking)? = nil,
        recoveryPoster: (any SyntheticEventPosting)? = nil,
        thaiFilter: TrieFilter? = nil,
        englishFilter: TrieFilter? = nil,
        thaiUserDictionary: UserDictionary? = nil,
        englishUserDictionary: UserDictionary? = nil,
        prefixWhitelist: Set<String> = [],
        decider: CorrectionDecider = CorrectionDecider(),
        globalCorrectionMode: CorrectionMode = .automatic,
        autoLearnEnabled: Bool = true,
        autoLearnManager: AutoLearnManager? = nil
    ) {
        self.injector = injector
        self.inputSourceController = inputSourceController
        self.perAppRuleStore = perAppRuleStore
        self.hotkeyRegistry = hotkeyRegistry
        self.undoManager = undoManager
        self.selectionConverter = selectionConverter
        self.translator = translator
        self.recoveryCoordinator = recoveryCoordinator
        self.trustChecker = trustChecker
        self.secureInputChecker = secureInputChecker ?? SystemSecureInputChecker(axClient: selectionConverter.axClient)
        self.recoveryPoster = recoveryPoster ?? (injector as? TaggedCGEventInjector)?.poster
        self.wakeSignal = WorkerWakeSignal()
        self._thaiFilter = thaiFilter
        self._englishFilter = englishFilter
        self.thaiUserDictionary = thaiUserDictionary
        self.englishUserDictionary = englishUserDictionary
        self._prefixWhitelist = prefixWhitelist
        self.decider = decider
        self._globalCorrectionMode = globalCorrectionMode
        self.autoLearnManager = autoLearnManager ?? AutoLearnManager(isEnabled: autoLearnEnabled)
    }

    public func setAutoLearnEnabled(_ enabled: Bool) {
        autoLearnManager.isEnabled = enabled
    }

    public func makeVoiceTextInjector() -> TaggedCGEventInjector {
        TaggedCGEventInjector(eventTag: SyntheticEventTag.voiceInjection)
    }

    deinit {
        stop()
    }

    public var globalCorrectionMode: CorrectionMode {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _globalCorrectionMode
        }
        set {
            stateLock.lock()
            _globalCorrectionMode = newValue
            stateLock.unlock()
            onModeChanged?(newValue)
        }
    }

    public var effectiveCorrectionMode: CorrectionMode {
        perAppRuleStore.resolvedCorrectionMode(
            for: perAppRuleStore.activeBundleIdentifier,
            globalMode: globalCorrectionMode
        )
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    public var isEventTapActive: Bool {
        stateLock.lock()
        let hook = eventTapHook
        stateLock.unlock()
        return hook?.isActive ?? false
    }

    public var wordBuffer: WordBuffer {
        ensureWordBufferInitialized()
    }

    public func start() throws {
        try start(requireEventTap: false)
    }

    public func start(requireEventTap: Bool) throws {
        let tisSession = UUID()
        let ruleSession = UUID()
        let hotkeySession = UUID()

        lifecycleLock.lock()
        if lifecyclePhase == .running {
            let myEpoch = lifecycleEpoch
            lifecycleLock.unlock()
            if requireEventTap {
                try ensureEventTapActive(forEpoch: myEpoch)
            }
            return
        }
        if lifecyclePhase == .stopped {
            lifecyclePhase = .starting
        }
        let myEpoch = lifecycleEpoch
        lifecycleLock.unlock()

        let cleanupSessions = { [weak self] in
            guard let self else { return }
            self.hotkeyRegistry.stop(sessionID: hotkeySession)
            self.perAppRuleStore.stopObserving(sessionID: ruleSession)
            if let tisController = self.inputSourceController as? TISInputSourceController {
                tisController.stopObserving(sessionID: tisSession)
            }
        }

        _ = ensureWordBufferInitialized()

        if let tisController = inputSourceController as? TISInputSourceController {
            tisController.onLayoutSnapshotChanged = { [weak self] snapshot in
                self?.translator.updateLayoutSnapshot(snapshot)
            }
            tisController.onPreferredLayoutsChanged = { [weak self] thai, english in
                self?.translator.updatePreferredLayouts(thai: thai, english: english)
            }
            tisController.onExternalLanguageChange = { [weak self] lang in
                guard let self else { return }
                guard self.isActiveStartEpoch(myEpoch) else { return }
                if self.isEventTapActive {
                    self.wakeSignal.enqueue(.externalLanguageChanged(lang))
                } else {
                    self.autoLearnManager.discardStaged(resetCycle: true)
                    self.currentWordBufferIfInitialized()?.reset()
                }
                if let lang {
                    self.onExternalLanguageChange?(lang)
                }
            }
            guard isActiveStartEpoch(myEpoch) else {
                cleanupSessions()
                return
            }
            tisController.startObserving(sessionID: tisSession)
            let seededLayouts = tisController.preferredLayouts()
            translator.updatePreferredLayouts(thai: seededLayouts.thai, english: seededLayouts.english)
        }

        guard isActiveStartEpoch(myEpoch) else {
            cleanupSessions()
            return
        }

        perAppRuleStore.onActiveAppChanged = { [weak self] bundleID in
            guard let self else { return }
            if self.isEventTapActive {
                self.wakeSignal.enqueue(.appActivated(bundleID))
            } else {
                self.handleAppActivated(bundleID, isCancelled: { false })
            }
        }
        perAppRuleStore.startObserving(sessionID: ruleSession)

        guard isActiveStartEpoch(myEpoch) else {
            cleanupSessions()
            return
        }

        hotkeyRegistry.onCycleMode = { [weak self] in
            guard let self else { return }
            if self.isRunning {
                self.wakeSignal.enqueue(.cycleMode)
            } else {
                _ = self.cycleCorrectionMode()
            }
        }
        hotkeyRegistry.onManualConvert = { [weak self] in
            guard let self else { return }
            if self.isRunning {
                self.wakeSignal.enqueue(.manualConvert)
            } else {
                _ = try? self.manualConvert()
            }
        }
        hotkeyRegistry.onUndoLastCorrection = { [weak self] in
            guard let self else { return }
            if self.isRunning {
                self.wakeSignal.enqueue(.undoLastCorrection)
            } else {
                _ = try? self.undoLastCorrection()
            }
        }
        hotkeyRegistry.start(sessionID: hotkeySession)

        lifecycleLock.lock()
        guard lifecycleEpoch == myEpoch && lifecyclePhase != .stopped else {
            lifecycleLock.unlock()
            cleanupSessions()
            return
        }
        if lifecyclePhase == .running {
            lifecycleLock.unlock()
            cleanupSessions()
            if requireEventTap {
                try ensureEventTapActive(forEpoch: myEpoch)
            }
            return
        }

        let cancellation = CancellationFlag()
        let coordinator = self.recoveryCoordinator
        let worker = KeyWorkerThread(
            wakeSignal: wakeSignal,
            cancellationFlag: cancellation,
            pollTimeoutInterval: {
                coordinator.isReplacing ? .milliseconds(50) : nil
            },
            onPollTick: { [weak self] in
                self?.handleRecoveryTimeoutPoll(isCancelled: { cancellation.isCancelled })
            }
        ) { [weak self] item in
            self?.handleWorkerItem(item, isCancelled: { cancellation.isCancelled })
        }

        let hook = CGEventTapHook(
            wakeSignal: wakeSignal,
            recoveryCoordinator: recoveryCoordinator,
            hotkeyRegistry: hotkeyRegistry,
            secureInputChecker: secureInputChecker
        )
        hook.onTapDisabledRecovered = { [weak self] in
            self?.onTapDisabledRecovered?()
        }
        hook.onTapTerminated = { [weak self, weak hook] in
            guard let self, let hook else { return }
            self.stateLock.lock()
            let isCurrentHook = (self.eventTapHook === hook) && self._isRunning
            self.stateLock.unlock()
            guard isCurrentHook else { return }
            self.onEventTapAvailabilityChanged?(false)
        }

        _ = wakeSignal.drainWithoutWaiting()

        stateLock.lock()
        self.workerThread = worker
        self.workerCancellation = cancellation
        self.eventTapHook = hook
        self._isRunning = true
        stateLock.unlock()
        self.lifecyclePhase = .running
        lifecycleLock.unlock()

        if isActiveStartEpoch(myEpoch) {
            worker.start()
        } else {
            cancellation.cancel()
            cleanupSessions()
            return
        }

        var tapStarted = false
        if isActiveStartEpoch(myEpoch) && trustChecker.isProcessTrusted(prompt: false) {
            tapStarted = hook.start()
            if !isActiveStartEpoch(myEpoch) {
                hook.stop()
                tapStarted = false
            }
        }

        if requireEventTap && !tapStarted {
            let wasRunning = performStop(matchingEpoch: myEpoch)
            if wasRunning {
                onEventTapAvailabilityChanged?(false)
            }
            if !trustChecker.isProcessTrusted(prompt: false) {
                throw KeyPipelineError.accessibilityNotTrusted
            }
            throw KeyPipelineError.eventTapCreationFailed
        }

        if isActiveStartEpoch(myEpoch) {
            onEventTapAvailabilityChanged?(tapStarted)
        }
    }

    public func stop() {
        let wasRunning = performStop(matchingEpoch: nil)
        if wasRunning {
            onEventTapAvailabilityChanged?(false)
        }
    }

    private func isActiveStartEpoch(_ epoch: UInt64) -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return lifecycleEpoch == epoch && lifecyclePhase != .stopped
    }

    private func ensureEventTapActive(forEpoch epoch: UInt64) throws {
        guard trustChecker.isProcessTrusted(prompt: false) else {
            throw KeyPipelineError.accessibilityNotTrusted
        }
        stateLock.lock()
        let existingHook = eventTapHook
        stateLock.unlock()
        guard let existingHook else {
            throw KeyPipelineError.eventTapCreationFailed
        }
        let wasActive = existingHook.isActive
        let active = wasActive || existingHook.start()
        if !isActiveStartEpoch(epoch) {
            existingHook.stop()
            throw KeyPipelineError.eventTapCreationFailed
        }
        if !active {
            throw KeyPipelineError.eventTapCreationFailed
        }
        if !wasActive {
            onEventTapAvailabilityChanged?(true)
        }
    }

    @discardableResult
    private func performStop(matchingEpoch: UInt64?) -> Bool {
        lifecycleLock.lock()
        if let matchingEpoch, lifecycleEpoch != matchingEpoch {
            lifecycleLock.unlock()
            return false
        }
        lifecycleEpoch &+= 1
        lifecyclePhase = .stopped

        stateLock.lock()
        let wasRunning = _isRunning
        let hook = eventTapHook
        let worker = workerThread
        let cancellation = workerCancellation
        _isRunning = false
        eventTapHook = nil
        workerThread = nil
        workerCancellation = nil
        stateLock.unlock()
        lifecycleLock.unlock()

        cancellation?.cancel()
        hook?.stop()
        worker?.stopAndWait()
        hotkeyRegistry.stop()
        perAppRuleStore.stopObserving()
        if let tisController = inputSourceController as? TISInputSourceController {
            tisController.stopObserving()
        }
        _ = wakeSignal.drainWithoutWaiting()
        _ = recoveryCoordinator.drainAndReset()
        autoLearnManager.discardStaged(resetCycle: true)
        currentWordBufferIfInitialized()?.reset()
        return wasRunning
    }

    @discardableResult
    public func cycleCorrectionMode() -> CorrectionMode {
        stateLock.lock()
        let nextMode: CorrectionMode
        switch _globalCorrectionMode {
        case .automatic:
            nextMode = .manual
        case .manual:
            nextMode = .disabled
        case .disabled:
            nextMode = .automatic
        }
        _globalCorrectionMode = nextMode
        let buffer = _wordBuffer
        stateLock.unlock()

        autoLearnManager.discardStaged(resetCycle: true)
        buffer?.reset()
        onModeChanged?(nextMode)
        return nextMode
    }

    @discardableResult
    public func manualConvert() throws -> SelectionConversionResult? {
        try performManualConvert(isCancelled: { false })
    }

    private func performManualConvert(
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> SelectionConversionResult? {
        guard !isCancelled() else { return nil }
        let buffer = ensureWordBufferInitialized()
        if secureInputChecker.isSecureInputActive() || selectionConverter.axClient.isFocusedElementSecure() {
            autoLearnManager.discardStaged(resetCycle: true)
            buffer.reset()
            return nil
        }
        let currentLang = currentActiveLanguage()
        let activeBundle = perAppRuleStore.activeBundleIdentifier
        let granularity = perAppRuleStore.resolvedDeletionGranularity(for: activeBundle)
        let preferAX = perAppRuleStore.resolvedPreferAXRangeReplacement(for: activeBundle)
        let layouts = activeLayouts()

        if !buffer.isEmpty {
            let previousSnapshot = buffer.lastSwitchableWord
            let outcome = buffer.manualConvert(currentLanguage: currentLang, deletionGranularity: granularity)
            if case let .replace(targetLanguage, original, replacement, trailingText, backspaceCount, _) = outcome {
                let preservedPrefix = buffer.consumeLastPreservedPrefix()
                let lockedClosingUndo = buffer.consumeLastLockedClosingDelimiterUndoContext()
                let cleanReplacement = Self.stripPreservedPrefix(preservedPrefix, from: replacement)
                var committed = false
                let performed: Bool
                do {
                    performed = try performReplacement(
                        targetLanguage: targetLanguage,
                        original: original,
                        replacement: replacement,
                        preservedPrefix: preservedPrefix,
                        lockedClosingUndoContext: lockedClosingUndo,
                        trailingText: trailingText,
                        backspaceCount: backspaceCount,
                        previousLanguage: currentLang,
                        deletionGranularity: granularity,
                        expectedSequence: nil,
                        useRecoveryCoordinator: isEventTapActive,
                        onCommitted: { [self] in
                            committed = true
                            autoLearnManager.discardStaged(resetCycle: true)
                            autoLearnManager.stageFromManualConvert(
                                candidate: cleanReplacement,
                                language: targetLanguage,
                                thaiFilter: buffer.thaiFilter,
                                englishFilter: buffer.englishFilter,
                                thaiUserDictionary: thaiUserDictionary,
                                englishUserDictionary: englishUserDictionary,
                                thaiLayout: layouts.thai,
                                englishLayout: layouts.english
                            )
                        },
                        isCancelled: isCancelled
                    )
                } catch {
                    if !committed {
                        autoLearnManager.discardStaged(resetCycle: true)
                        buffer.restoreSwitchableWord(previousSnapshot)
                    }
                    throw error
                }
                guard performed else {
                    autoLearnManager.discardStaged(resetCycle: true)
                    buffer.restoreSwitchableWord(previousSnapshot)
                    return nil
                }
                return SelectionConversionResult(
                    original: original,
                    converted: replacement,
                    targetLanguage: targetLanguage,
                    method: .accessibility
                )
            }
        }

        if let selected = selectionConverter.axClient.readSelectedText(), !selected.isEmpty {
            autoLearnManager.discardStaged(resetCycle: true)
            buffer.clearSwitchableWord()
            return try selectionConverter.convertActiveSelection(
                currentLanguage: currentLang,
                inputSourceController: inputSourceController,
                isCancelled: isCancelled,
                thaiLayout: layouts.thai,
                englishLayout: layouts.english
            )
        }

        if buffer.hasSwitchableWord {
            let previousSnapshot = buffer.lastSwitchableWord
            let wasExpectingToggleBack = autoLearnManager.isExpectingToggleBack
            let outcome = buffer.manualConvert(currentLanguage: currentLang, deletionGranularity: granularity)
            if case let .replace(targetLanguage, original, replacement, trailingText, backspaceCount, _) = outcome {
                let preservedPrefix = buffer.consumeLastPreservedPrefix()
                let lockedClosingUndo = buffer.consumeLastLockedClosingDelimiterUndoContext()
                let cleanReplacement = Self.stripPreservedPrefix(preservedPrefix, from: replacement)
                var committed = false
                let performed: Bool
                do {
                    performed = try performReplacement(
                        targetLanguage: targetLanguage,
                        original: original,
                        replacement: replacement,
                        preservedPrefix: preservedPrefix,
                        lockedClosingUndoContext: lockedClosingUndo,
                        trailingText: trailingText,
                        backspaceCount: backspaceCount,
                        previousLanguage: currentLang,
                        deletionGranularity: granularity,
                        expectedSequence: nil,
                        useRecoveryCoordinator: isEventTapActive,
                        onCommitted: { [self] in
                            committed = true
                            if wasExpectingToggleBack {
                                autoLearnManager.handleToggleBack()
                            } else {
                                autoLearnManager.stageFromManualConvert(
                                    candidate: cleanReplacement,
                                    language: targetLanguage,
                                    thaiFilter: buffer.thaiFilter,
                                    englishFilter: buffer.englishFilter,
                                    thaiUserDictionary: thaiUserDictionary,
                                    englishUserDictionary: englishUserDictionary,
                                    thaiLayout: layouts.thai,
                                    englishLayout: layouts.english
                                )
                            }
                        },
                        isCancelled: isCancelled
                    )
                } catch {
                    if !committed {
                        autoLearnManager.discardStaged(resetCycle: true)
                        buffer.restoreSwitchableWord(previousSnapshot)
                    }
                    throw error
                }
                guard performed else {
                    autoLearnManager.discardStaged(resetCycle: true)
                    buffer.restoreSwitchableWord(previousSnapshot)
                    return nil
                }
                return SelectionConversionResult(
                    original: original,
                    converted: replacement,
                    targetLanguage: targetLanguage,
                    method: .accessibility
                )
            }
        }

        let wasExpectingToggleBack = autoLearnManager.isExpectingToggleBack
        var handledViaFallback = false
        var handledViaAXReplaced = false
        if let axWordResult = try selectionConverter.convertWordBeforeCaret(
            currentLanguage: currentLang,
            inputSourceController: inputSourceController,
            preferAXRangeReplacement: preferAX,
            fallbackReplace: { [self] match, convertedWord, targetLanguage in
                guard !isCancelled(),
                      perAppRuleStore.activeBundleIdentifier == activeBundle,
                      !secureInputChecker.isSecureInputActive(),
                      !selectionConverter.axClient.isFocusedElementSecure() else {
                    return false
                }
                let bsCount = WordBuffer.backspaceCount(for: match.word, granularity: granularity)
                    + match.trailingSpaces.count
                let performed = try performReplacement(
                    targetLanguage: targetLanguage,
                    original: match.word,
                    replacement: convertedWord,
                    trailingText: match.trailingSpaces,
                    backspaceCount: bsCount,
                    previousLanguage: currentLang,
                    deletionGranularity: granularity,
                    expectedSequence: nil,
                    useRecoveryCoordinator: isEventTapActive,
                    allowAXRangeReplacement: false,
                    onCommitted: {
                        handledViaFallback = true
                        if wasExpectingToggleBack {
                            self.autoLearnManager.handleToggleBack()
                        } else {
                            self.autoLearnManager.stageFromManualConvert(
                                candidate: convertedWord,
                                language: targetLanguage,
                                thaiFilter: buffer.thaiFilter,
                                englishFilter: buffer.englishFilter,
                                thaiUserDictionary: self.thaiUserDictionary,
                                englishUserDictionary: self.englishUserDictionary,
                                thaiLayout: layouts.thai,
                                englishLayout: layouts.english
                            )
                        }
                    },
                    isCancelled: isCancelled
                )
                guard performed else {
                    autoLearnManager.discardStaged(resetCycle: true)
                    return false
                }
                let isSameLanguage = (targetLanguage == currentLang)
                let snapThai: String
                let snapEnglish: String
                if isSameLanguage {
                    snapThai = (currentLang == .thai) ? match.word : convertedWord
                    snapEnglish = (currentLang == .thai) ? convertedWord : match.word
                } else {
                    snapThai = (targetLanguage == .thai) ? convertedWord : match.word
                    snapEnglish = (targetLanguage == .english) ? convertedWord : match.word
                }
                buffer.restoreSwitchableWord(
                    SwitchableWordSnapshot(
                        rawText: convertedWord,
                        thaiText: snapThai,
                        englishText: snapEnglish,
                        currentLanguage: targetLanguage,
                        trailingSpaceCount: match.trailingSpaces.count,
                        wasAutoCorrected: false,
                        autoCorrectedFromText: nil,
                        precedingScalar: nil,
                        isSameLanguageToggle: isSameLanguage
                    )
                )
                return true
            },
            isCancelled: isCancelled,
            thaiLayout: layouts.thai,
            englishLayout: layouts.english,
            onAXReplaced: { [self] match, convertedWord, targetLanguage in
                handledViaAXReplaced = true
                if inputSourceController == nil {
                    stateLock.lock()
                    _fallbackLanguage = targetLanguage
                    stateLock.unlock()
                }
                let record = CorrectionRecord(
                    originalRawText: match.word,
                    replacementText: convertedWord,
                    originalLanguage: currentLang,
                    targetLanguage: targetLanguage,
                    learnedWord: nil,
                    leadingPreservedText: "",
                    trailingText: match.trailingSpaces,
                    deletionGranularity: granularity
                )
                undoManager.recordCorrection(record)
                onCorrectionApplied?(record)
                let isSameLanguage = (targetLanguage == currentLang)
                let snapThai: String
                let snapEnglish: String
                if isSameLanguage {
                    snapThai = (currentLang == .thai) ? match.word : convertedWord
                    snapEnglish = (currentLang == .thai) ? convertedWord : match.word
                } else {
                    snapThai = (targetLanguage == .thai) ? convertedWord : match.word
                    snapEnglish = (targetLanguage == .english) ? convertedWord : match.word
                }
                buffer.restoreSwitchableWord(
                    SwitchableWordSnapshot(
                        rawText: convertedWord,
                        thaiText: snapThai,
                        englishText: snapEnglish,
                        currentLanguage: targetLanguage,
                        trailingSpaceCount: match.trailingSpaces.count,
                        wasAutoCorrected: false,
                        autoCorrectedFromText: nil,
                        precedingScalar: nil,
                        isSameLanguageToggle: isSameLanguage
                    )
                )
                if wasExpectingToggleBack {
                    autoLearnManager.handleToggleBack()
                } else {
                    autoLearnManager.stageFromManualConvert(
                        candidate: convertedWord,
                        language: targetLanguage,
                        thaiFilter: buffer.thaiFilter,
                        englishFilter: buffer.englishFilter,
                        thaiUserDictionary: thaiUserDictionary,
                        englishUserDictionary: englishUserDictionary,
                        thaiLayout: layouts.thai,
                        englishLayout: layouts.english
                    )
                }
            }
        ) {
            if !handledViaFallback && !handledViaAXReplaced {
                if wasExpectingToggleBack {
                    autoLearnManager.handleToggleBack()
                } else {
                    autoLearnManager.stageFromManualConvert(
                        candidate: axWordResult.converted,
                        language: axWordResult.targetLanguage,
                        thaiFilter: buffer.thaiFilter,
                        englishFilter: buffer.englishFilter,
                        thaiUserDictionary: thaiUserDictionary,
                        englishUserDictionary: englishUserDictionary,
                        thaiLayout: layouts.thai,
                        englishLayout: layouts.english
                    )
                }
            }
            return axWordResult
        }

        autoLearnManager.discardStaged(resetCycle: true)
        return try selectionConverter.convertActiveSelection(
            currentLanguage: currentLang,
            inputSourceController: inputSourceController,
            isCancelled: isCancelled,
            thaiLayout: layouts.thai,
            englishLayout: layouts.english
        )
    }

    @discardableResult
    public func undoLastCorrection() throws -> CorrectionRecord? {
        try performUndoLastCorrection(isCancelled: { false })
    }

    private func performUndoLastCorrection(
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> CorrectionRecord? {
        guard !isCancelled() else { return nil }
        autoLearnManager.discardStaged(resetCycle: true)
        let buffer = ensureWordBufferInitialized()
        buffer.reset()
        if secureInputChecker.isSecureInputActive() {
            return nil
        }
        let activeBundle = perAppRuleStore.activeBundleIdentifier
        guard let record = try undoManager.undoLastCorrection(
            injector: injector,
            inputSourceController: inputSourceController,
            thaiFilter: buffer.thaiFilter,
            englishFilter: buffer.englishFilter,
            thaiUserDictionary: thaiUserDictionary,
            englishUserDictionary: englishUserDictionary,
            axClient: selectionConverter.axClient,
            preferAXRangeReplacement: perAppRuleStore.resolvedPreferAXRangeReplacement(for: activeBundle),
            deletionGranularity: perAppRuleStore.resolvedDeletionGranularity(for: activeBundle),
            recoveryCoordinator: isEventTapActive ? recoveryCoordinator : nil,
            isCancelled: isCancelled,
            onAbandonedBufferedEvents: { [self] events in
                for event in events where event.kind == .keyDown {
                    repostConsumedPhysicalKeyEvent(event)
                }
            }
        ) else {
            return nil
        }
        if inputSourceController == nil {
            stateLock.lock()
            _fallbackLanguage = record.originalLanguage
            stateLock.unlock()
        }
        let coreWord = record.learnedWord ?? AutoLearnValidator.extractCoreWord(from: record.replacementText)
        if !coreWord.isEmpty {
            autoLearnManager.handleUndo(word: coreWord, language: record.targetLanguage)
        }
        onUserDictionariesChanged?()
        return record
    }

    @discardableResult
    public func processSimulatedKeyEvent(_ event: RawKeyEvent) throws -> WordBufferOutcome {
        let buffer = ensureWordBufferInitialized()
        if secureInputChecker.isSecureInputActive() {
            autoLearnManager.discardStaged(resetCycle: true)
            buffer.reset()
            return .none
        }
        let currentLang = currentActiveLanguage()
        let granularity = perAppRuleStore.resolvedDeletionGranularity(for: perAppRuleStore.activeBundleIdentifier)
        let layouts = activeLayouts()
        let translated = (event.kind == .keyDown)
            ? translator.translate(keyCode: event.keyCode, modifiers: event.modifiers, currentLanguage: currentLang)
            : nil

        handleKeyEventForAutoLearn(event, translated: translated, buffer: buffer)

        let outcome = buffer.processKeyEvent(
            event,
            translated: translated,
            currentLanguage: currentLang,
            correctionMode: effectiveCorrectionMode,
            deletionGranularity: granularity,
            thaiLayout: layouts.thai,
            englishLayout: layouts.english
        )

        if case let .replace(targetLanguage, original, replacement, trailingText, backspaceCount, _) = outcome {
            let preservedPrefix = buffer.consumeLastPreservedPrefix()
            let lockedClosingUndo = buffer.consumeLastLockedClosingDelimiterUndoContext()
            try performReplacement(
                targetLanguage: targetLanguage,
                original: original,
                replacement: replacement,
                preservedPrefix: preservedPrefix,
                lockedClosingUndoContext: lockedClosingUndo,
                trailingText: trailingText,
                backspaceCount: backspaceCount,
                previousLanguage: currentLang,
                deletionGranularity: granularity,
                expectedSequence: nil,
                useRecoveryCoordinator: false,
                isCancelled: { false }
            )
        }

        return outcome
    }

    private func handleWorkerItem(
        _ item: WorkerWorkItem,
        isCancelled: @escaping @Sendable () -> Bool
    ) {
        guard !isCancelled() else { return }

        switch item {
        case .stop:
            return

        case .tapReset:
            autoLearnManager.discardStaged(resetCycle: true)
            ensureWordBufferInitialized().reset()

        case let .appActivated(bundleID):
            handleAppActivated(bundleID, isCancelled: isCancelled)

        case .externalLanguageChanged:
            autoLearnManager.discardStaged(resetCycle: true)
            ensureWordBufferInitialized().reset()

        case .cycleMode:
            _ = cycleCorrectionMode()

        case .manualConvert:
            _ = try? performManualConvert(isCancelled: isCancelled)

        case .undoLastCorrection:
            _ = try? performUndoLastCorrection(isCancelled: isCancelled)

        case let .keyEvent(event, sequence):
            processWorkerKeyEvent(event, sequence: sequence, isCancelled: isCancelled)

        case let .replayEvents(events, resetBufferFirst):
            let switchReady = inputSourceController?.waitForPendingWorkerSwitch(
                timeout: .milliseconds(120),
                isCancelled: isCancelled
            ) ?? true
            guard !isCancelled() else {
                return
            }
            let buffer = ensureWordBufferInitialized()
            if resetBufferFirst {
                buffer.reset()
            }
            for event in events {
                if isCancelled() {
                    return
                }
                if event.kind == .keyDown {
                    repostConsumedPhysicalKeyEvent(event, preferUnicodeForCurrentLanguage: !switchReady)
                }
                processWorkerKeyEvent(event, sequence: nil, isCancelled: isCancelled)
            }
        }
    }

    private func handleRecoveryTimeoutPoll(isCancelled: @escaping @Sendable () -> Bool) {
        guard !isCancelled() else { return }
        guard let timedOut = recoveryCoordinator.pollTimeout() else {
            return
        }
        autoLearnManager.discardStaged(resetCycle: true)
        let buffer = ensureWordBufferInitialized()
        buffer.reset()
        for event in timedOut {
            if isCancelled() {
                return
            }
            if event.kind == .keyDown {
                repostConsumedPhysicalKeyEvent(event)
            }
            processWorkerKeyEvent(event, sequence: nil, isCancelled: isCancelled)
        }
    }

    private func repostConsumedPhysicalKeyEvent(
        _ event: RawKeyEvent,
        preferUnicodeForCurrentLanguage: Bool = false
    ) {
        guard let recoveryPoster else { return }
        let isSystemPoster = recoveryPoster is SystemSyntheticEventPoster
        if preferUnicodeForCurrentLanguage,
           event.modifiers.intersection([.command, .control, .option]).isEmpty,
           let translated = translator.translate(
               keyCode: event.keyCode,
               modifiers: event.modifiers,
               currentLanguage: currentActiveLanguage()
           ),
           KeyClassifier.classify(event, translatedScalar: translated.rawScalar) == .text {
            let units = Array(String(translated.rawScalar).utf16)
            if !units.isEmpty {
                do {
                    try recoveryPoster.postUnicodeEvent(
                        utf16Units: units,
                        keyDown: true,
                        userData: SyntheticEventTag.recoveryReplay
                    )
                    if isSystemPoster {
                        Thread.sleep(forTimeInterval: 0.001)
                    }
                    do {
                        try recoveryPoster.postUnicodeEvent(
                            utf16Units: units,
                            keyDown: false,
                            userData: SyntheticEventTag.recoveryReplay
                        )
                    } catch {
                        try? recoveryPoster.postKeyEvent(
                            virtualKey: 0,
                            keyDown: false,
                            flags: [],
                            userData: SyntheticEventTag.recoveryReplay
                        )
                    }
                    if isSystemPoster {
                        Thread.sleep(forTimeInterval: 0.001)
                    }
                    return
                } catch {
                    // Fall through to physical key repost if Unicode event posting fails.
                }
            }
        }
        let flags = event.modifiers.cgEventFlags
        try? recoveryPoster.postKeyEvent(
            virtualKey: CGKeyCode(event.keyCode),
            keyDown: true,
            flags: flags,
            userData: SyntheticEventTag.recoveryReplay
        )
        if isSystemPoster {
            Thread.sleep(forTimeInterval: 0.001)
        }
        try? recoveryPoster.postKeyEvent(
            virtualKey: CGKeyCode(event.keyCode),
            keyDown: false,
            flags: flags,
            userData: SyntheticEventTag.recoveryReplay
        )
        if isSystemPoster {
            Thread.sleep(forTimeInterval: 0.001)
        }
    }

    private func activeLayouts() -> (thai: KeyboardLayoutID, english: KeyboardLayoutID) {
        let translatorLayouts = translator.preferredLayouts()
        if !isRunning, let tis = inputSourceController as? TISInputSourceController {
            let tisLayouts = tis.preferredLayouts()
            let thai = (translatorLayouts.thai != .thaiKedmanee) ? translatorLayouts.thai : tisLayouts.thai
            let english = (translatorLayouts.english != .usQwerty) ? translatorLayouts.english : tisLayouts.english
            return (thai: thai, english: english)
        }
        return translatorLayouts
    }

    private static func stripPreservedPrefix(_ preservedPrefix: String, from replacement: String) -> String {
        if !preservedPrefix.isEmpty && replacement.hasPrefix(preservedPrefix) {
            return String(replacement.dropFirst(preservedPrefix.count))
        }
        return replacement
    }

    private static func isAutoLearnWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if (value >= 0x41 && value <= 0x5A)
            || (value >= 0x61 && value <= 0x7A)
            || (value >= 0x30 && value <= 0x39) {
            return true
        }
        return value >= 0x0E01 && value <= 0x0E5B
    }

    private func finalizeAutoLearnIfReady(buffer: WordBuffer? = nil) {
        let activeBuffer = buffer ?? ensureWordBufferInitialized()
        if autoLearnManager.finalizeStagedIfReady(
            thaiFilter: activeBuffer.thaiFilter,
            englishFilter: activeBuffer.englishFilter,
            thaiUserDictionary: thaiUserDictionary,
            englishUserDictionary: englishUserDictionary
        ) != nil {
            onUserDictionariesChanged?()
        }
    }

    private func handleKeyEventForAutoLearn(
        _ event: RawKeyEvent,
        translated: TranslatedKey?,
        buffer: WordBuffer
    ) {
        guard autoLearnManager.hasActiveCycleOrStaged else { return }
        if event.kind == .keyUp || event.kind == .flagsChanged {
            return
        }
        if event.kind == .leftMouseDown || event.kind == .rightMouseDown {
            finalizeAutoLearnIfReady(buffer: buffer)
            return
        }
        switch KeyClassifier.classify(event, translatedScalar: translated?.rawScalar) {
        case .space, .otherWhitespace:
            finalizeAutoLearnIfReady(buffer: buffer)
        case .backspace, .editingControl, .shortcutSuppressed, .otherControl:
            autoLearnManager.discardStaged(resetCycle: true)
        case .text:
            if let scalar = translated?.rawScalar, !Self.isAutoLearnWordScalar(scalar) {
                finalizeAutoLearnIfReady(buffer: buffer)
            } else if buffer.isEmpty && (buffer.lastSwitchableWord?.trailingSpaceCount ?? 0) > 0 {
                finalizeAutoLearnIfReady(buffer: buffer)
            } else {
                autoLearnManager.discardStaged(resetCycle: true)
            }
        }
    }

    private func handleAppActivated(
        _ bundleID: String?,
        isCancelled: @escaping @Sendable () -> Bool
    ) {
        guard !isCancelled() else { return }
        let buffer = ensureWordBufferInitialized()
        if !secureInputChecker.isSecureInputActive() {
            finalizeAutoLearnIfReady(buffer: buffer)
        } else {
            autoLearnManager.discardStaged(resetCycle: true)
        }
        buffer.reset()
        currentEventTapHook()?.refreshSecureInputCacheAsync()

        guard let preferred = perAppRuleStore.resolvedPreferredLanguage(for: bundleID) else {
            return
        }
        let currentLang = currentActiveLanguage()
        guard preferred != currentLang else {
            return
        }

        if let inputSourceController {
            if Thread.isMainThread {
                try? inputSourceController.selectLanguage(preferred)
            } else {
                try? inputSourceController.selectLanguageFromWorker(preferred, isCancelled: isCancelled)
            }
        } else {
            stateLock.lock()
            _fallbackLanguage = preferred
            stateLock.unlock()
        }
    }

    private func processWorkerKeyEvent(
        _ event: RawKeyEvent,
        sequence: UInt64?,
        isCancelled: @escaping @Sendable () -> Bool
    ) {
        guard !isCancelled() else { return }

        let buffer = ensureWordBufferInitialized()
        if secureInputChecker.isSecureInputActive() {
            autoLearnManager.discardStaged(resetCycle: true)
            buffer.reset()
            return
        }

        let currentLang = currentActiveLanguage()
        let granularity = perAppRuleStore.resolvedDeletionGranularity(for: perAppRuleStore.activeBundleIdentifier)
        let layouts = activeLayouts()
        let translated = (event.kind == .keyDown)
            ? translator.translate(keyCode: event.keyCode, modifiers: event.modifiers, currentLanguage: currentLang)
            : nil

        handleKeyEventForAutoLearn(event, translated: translated, buffer: buffer)

        let outcome = buffer.processKeyEvent(
            event,
            translated: translated,
            currentLanguage: currentLang,
            correctionMode: effectiveCorrectionMode,
            deletionGranularity: granularity,
            thaiLayout: layouts.thai,
            englishLayout: layouts.english
        )

        if case let .replace(targetLanguage, original, replacement, trailingText, backspaceCount, _) = outcome {
            guard !isCancelled() else { return }
            let preservedPrefix = buffer.consumeLastPreservedPrefix()
            let lockedClosingUndo = buffer.consumeLastLockedClosingDelimiterUndoContext()
            _ = try? performReplacement(
                targetLanguage: targetLanguage,
                original: original,
                replacement: replacement,
                preservedPrefix: preservedPrefix,
                lockedClosingUndoContext: lockedClosingUndo,
                trailingText: trailingText,
                backspaceCount: backspaceCount,
                previousLanguage: currentLang,
                deletionGranularity: granularity,
                expectedSequence: sequence,
                useRecoveryCoordinator: isEventTapActive,
                isCancelled: isCancelled
            )
        }
    }

    @discardableResult
    private func performReplacement(
        targetLanguage: Language,
        original: String,
        replacement: String,
        preservedPrefix: String = "",
        lockedClosingUndoContext: LockedClosingDelimiterUndoContext? = nil,
        trailingText: String,
        backspaceCount: Int,
        previousLanguage: Language,
        deletionGranularity: DeletionGranularity,
        expectedSequence: UInt64?,
        useRecoveryCoordinator: Bool,
        allowAXRangeReplacement: Bool = true,
        onCommitted: (() -> Void)? = nil,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> Bool {
        guard !isCancelled() else { return false }
        if let expectedSequence, recoveryCoordinator.currentEventSequence != expectedSequence {
            ensureWordBufferInitialized().reset()
            return false
        }

        let finalText = replacement + trailingText
        let axOriginal = preservedPrefix + original + trailingText
        let preferAX = allowAXRangeReplacement
            && perAppRuleStore.resolvedPreferAXRangeReplacement(for: perAppRuleStore.activeBundleIdentifier)
        let axOutcome: AXRangeReplacementOutcome
        if preferAX {
            axOutcome = selectionConverter.axClient.tryReplaceTrailingTextOutcome(
                axOriginal,
                with: finalText
            )
        } else {
            axOutcome = .unchangedFallbackSafe
        }

        var replayedEventsForBuffer: [RawKeyEvent] = []
        var replaySequence: UInt64? = nil
        func repostConsumedBufferedEvents(_ events: [RawKeyEvent]) {
            for event in events where event.kind == .keyDown {
                repostConsumedPhysicalKeyEvent(event)
            }
        }
        func recordCommittedCorrection() {
            let cleanReplacement: String
            if !preservedPrefix.isEmpty && replacement.hasPrefix(preservedPrefix) {
                cleanReplacement = String(replacement.dropFirst(preservedPrefix.count))
            } else {
                cleanReplacement = replacement
            }

            let record: CorrectionRecord
            if let lockedClosingUndoContext {
                record = CorrectionRecord(
                    originalRawText: lockedClosingUndoContext.fullOriginalRawText,
                    replacementText: lockedClosingUndoContext.fullReplacementText,
                    originalLanguage: lockedClosingUndoContext.originalLanguage,
                    targetLanguage: targetLanguage,
                    learnedWord: nil,
                    leadingPreservedText: lockedClosingUndoContext.preservedPrefix,
                    trailingText: trailingText,
                    deletionGranularity: deletionGranularity
                )
            } else {
                record = CorrectionRecord(
                    originalRawText: original,
                    replacementText: cleanReplacement,
                    originalLanguage: previousLanguage,
                    targetLanguage: targetLanguage,
                    learnedWord: nil,
                    leadingPreservedText: preservedPrefix,
                    trailingText: trailingText,
                    deletionGranularity: deletionGranularity
                )
            }
            undoManager.recordCorrection(record)
            onCorrectionApplied?(record)
        }

        switch axOutcome {
        case .abortedDoNotFallback:
            ensureWordBufferInitialized().reset()
            return false
        case .replaced:
            recordCommittedCorrection()
            onCommitted?()
            if targetLanguage != previousLanguage {
                if let inputSourceController {
                    if isCancelled() {
                        return true
                    }
                    if Thread.isMainThread {
                        try inputSourceController.selectLanguage(targetLanguage)
                    } else {
                        try inputSourceController.selectLanguageFromWorker(targetLanguage, isCancelled: isCancelled)
                        _ = inputSourceController.waitForPendingWorkerSwitch(
                            timeout: .milliseconds(40),
                            isCancelled: isCancelled
                        )
                    }
                } else {
                    stateLock.lock()
                    _fallbackLanguage = targetLanguage
                    stateLock.unlock()
                }
            }
            return true
        case .unchangedFallbackSafe:
            if secureInputChecker.isSecureInputActive() || selectionConverter.axClient.isFocusedElementSecure() {
                ensureWordBufferInitialized().reset()
                return false
            }
            if useRecoveryCoordinator {
                let expectedAcks = TaggedCGEventInjector.expectedAckCount(
                    backspaceCount: backspaceCount,
                    text: finalText
                )
                let timeoutOverride: Duration? = (injector as? TaggedCGEventInjector).map {
                    $0.estimatedDuration(backspaceCount: backspaceCount, text: finalText) + recoveryCoordinator.timeout
                }
                guard recoveryCoordinator.tryBeginReplacement(
                    expectedSequence: expectedSequence,
                    expectedAcks: expectedAcks,
                    targetLanguage: targetLanguage,
                    timeoutOverride: timeoutOverride,
                    holdUntilWorkerReleases: true
                ) else {
                    ensureWordBufferInitialized().reset()
                    return false
                }
                replaySequence = recoveryCoordinator.currentEventSequence
            }

            guard !isCancelled() else {
                if useRecoveryCoordinator {
                    repostConsumedBufferedEvents(recoveryCoordinator.finishReplacementEarly())
                }
                return false
            }

            let needsLanguageSwitch = (targetLanguage != previousLanguage)

            // Post synthetic backspaces and Unicode text BEFORE switching TIS so macOS TSM/NSTextView
            // does not drop Backspace #1 during an in-flight cross-process input-source transition,
            // then trigger TIS switch right after text posting so it overlaps with postTextSettleDelay
            // while the replacement barrier stays held until buffered keys replay in order.
            func triggerTargetLanguageSwitch() throws {
                guard needsLanguageSwitch else { return }
                if let inputSourceController {
                    if Thread.isMainThread {
                        try inputSourceController.selectLanguage(targetLanguage)
                    } else {
                        try inputSourceController.selectLanguageFromWorker(targetLanguage, isCancelled: isCancelled)
                    }
                } else {
                    stateLock.lock()
                    _fallbackLanguage = targetLanguage
                    stateLock.unlock()
                }
            }

            if let taggedInjector = injector as? TaggedCGEventInjector {
                var postedText = false
                do {
                    try taggedInjector.replaceWord(backspaceCount: backspaceCount, text: finalText) {
                        postedText = true
                        try triggerTargetLanguageSwitch()
                    }
                } catch {
                    if postedText {
                        recordCommittedCorrection()
                        onCommitted?()
                    }
                    if useRecoveryCoordinator {
                        repostConsumedBufferedEvents(recoveryCoordinator.finishReplacementEarly())
                    }
                    throw error
                }
                if needsLanguageSwitch, let inputSourceController, !Thread.isMainThread {
                    _ = inputSourceController.waitForPendingWorkerSwitch(
                        timeout: .milliseconds(120),
                        isCancelled: isCancelled
                    )
                }
            } else {
                do {
                    try triggerTargetLanguageSwitch()
                    if needsLanguageSwitch, let inputSourceController, !Thread.isMainThread {
                        let switchReady = inputSourceController.waitForPendingWorkerSwitch(
                            timeout: .milliseconds(120),
                            isCancelled: isCancelled
                        )
                        guard switchReady else {
                            if useRecoveryCoordinator {
                                repostConsumedBufferedEvents(recoveryCoordinator.finishReplacementEarly())
                            }
                            if previousLanguage != targetLanguage {
                                try? inputSourceController.selectLanguageFromWorker(previousLanguage, isCancelled: { false })
                            }
                            ensureWordBufferInitialized().reset()
                            return false
                        }
                    }
                } catch {
                    if useRecoveryCoordinator {
                        repostConsumedBufferedEvents(recoveryCoordinator.finishReplacementEarly())
                    }
                    throw error
                }

                do {
                    try injector.replaceWord(backspaceCount: backspaceCount, text: finalText)
                } catch {
                    if useRecoveryCoordinator {
                        repostConsumedBufferedEvents(recoveryCoordinator.finishReplacementEarly())
                    }
                    if previousLanguage != targetLanguage {
                        if let inputSourceController {
                            if Thread.isMainThread {
                                try? inputSourceController.selectLanguage(previousLanguage)
                            } else {
                                try? inputSourceController.selectLanguageFromWorker(previousLanguage, isCancelled: { false })
                            }
                        } else {
                            stateLock.lock()
                            _fallbackLanguage = previousLanguage
                            stateLock.unlock()
                        }
                    }
                    throw error
                }
            }

            recordCommittedCorrection()
            onCommitted?()

            if useRecoveryCoordinator {
                if isCancelled() {
                    repostConsumedBufferedEvents(recoveryCoordinator.finishReplacementEarly())
                    return true
                }
                let drained = recoveryCoordinator.drainBufferedForWorkerReplay(
                    maxWait: .milliseconds(25),
                    isCancelled: isCancelled
                )
                if isCancelled() {
                    if let drained {
                        repostConsumedBufferedEvents(drained)
                    }
                    repostConsumedBufferedEvents(recoveryCoordinator.finishReplacementEarly())
                    return true
                }
                if let initialBuffered = drained {
                    let buffer = ensureWordBufferInitialized()
                    var absorbThaiLaughInBatch = (targetLanguage == .thai && currentActiveLanguage() == .thai && buffer.isInThaiLaughRun)
                    var switchReady: Bool?
                    func repostBatch(_ batch: [RawKeyEvent]) -> Bool {
                        guard !batch.isEmpty else { return true }
                        let ready: Bool
                        if let cached = switchReady {
                            ready = cached
                        } else {
                            ready = inputSourceController?.waitForPendingWorkerSwitch(
                                timeout: .milliseconds(120),
                                isCancelled: isCancelled
                            ) ?? true
                            switchReady = ready
                        }
                        if isCancelled() {
                            repostConsumedBufferedEvents(batch)
                            return false
                        }
                        if recoveryPoster is SystemSyntheticEventPoster {
                            let keyDownCount = batch.reduce(0) { $0 + ($1.kind == .keyDown ? 1 : 0) }
                            recoveryCoordinator.expectReplayAcks(keyDownCount)
                        }
                        for (idx, event) in batch.enumerated() {
                            if isCancelled() {
                                repostConsumedBufferedEvents(Array(batch[idx...]))
                                return false
                            }
                            if event.kind == .keyDown {
                                if absorbThaiLaughInBatch,
                                   tryAbsorbReplayedThaiLaughKey(
                                       event,
                                       buffer: buffer,
                                       deletionGranularity: deletionGranularity
                                   ) {
                                    continue
                                }
                                absorbThaiLaughInBatch = false
                                repostConsumedPhysicalKeyEvent(
                                    event,
                                    preferUnicodeForCurrentLanguage: !ready || previousLanguage != targetLanguage
                                )
                            }
                            replayedEventsForBuffer.append(event)
                        }
                        return true
                    }

                    if !repostBatch(initialBuffered) {
                        repostConsumedBufferedEvents(recoveryCoordinator.finishReplacementEarly())
                        return true
                    }
                    while let more = recoveryCoordinator.finishWorkerBarrierIfEmpty(
                        isCancelled: isCancelled
                    ) {
                        if !repostBatch(more) {
                            repostConsumedBufferedEvents(recoveryCoordinator.finishReplacementEarly())
                            return true
                        }
                    }
                }
            }
        }

        for replayedEvent in replayedEventsForBuffer {
            if isCancelled() {
                break
            }
            processWorkerKeyEvent(replayedEvent, sequence: replaySequence, isCancelled: isCancelled)
        }
        return true
    }

    private func postReplayedUnicodeScalar(_ scalar: Unicode.Scalar) -> Bool {
        let units = Array(String(scalar).utf16)
        guard let poster = recoveryPoster, !units.isEmpty else { return false }
        let isSystemPoster = poster is SystemSyntheticEventPoster
        do {
            try poster.postUnicodeEvent(
                utf16Units: units,
                keyDown: true,
                userData: SyntheticEventTag.recoveryReplay
            )
        } catch {
            return false
        }
        if isSystemPoster {
            Thread.sleep(forTimeInterval: 0.001)
        }
        do {
            try poster.postUnicodeEvent(
                utf16Units: units,
                keyDown: false,
                userData: SyntheticEventTag.recoveryReplay
            )
        } catch {
            try? poster.postKeyEvent(
                virtualKey: 0,
                keyDown: false,
                flags: [],
                userData: SyntheticEventTag.recoveryReplay
            )
        }
        if isSystemPoster {
            Thread.sleep(forTimeInterval: 0.001)
        }
        return true
    }

    private func tryAbsorbReplayedThaiLaughKey(
        _ event: RawKeyEvent,
        buffer: WordBuffer,
        deletionGranularity: DeletionGranularity
    ) -> Bool {
        guard event.modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
              let translated = translator.translate(
                  keyCode: event.keyCode,
                  modifiers: event.modifiers,
                  currentLanguage: .thai
              ),
              translated.rawScalar.value == 0x0E16,
              translated.englishScalar.value == 0x35,
              let updatedLaugh = buffer.recordReplayedThaiLaughDigit() else {
            return false
        }
        guard postReplayedUnicodeScalar("5") else {
            buffer.rollbackReplayedThaiLaughDigit()
            return false
        }
        let updatedRecord = CorrectionRecord(
            originalRawText: updatedLaugh.original,
            replacementText: updatedLaugh.replacement,
            originalLanguage: .thai,
            targetLanguage: .thai,
            learnedWord: nil,
            leadingPreservedText: "",
            trailingText: "",
            deletionGranularity: deletionGranularity
        )
        undoManager.recordCorrection(updatedRecord)
        return true
    }

    private func currentEventTapHook() -> CGEventTapHook? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return eventTapHook
    }

    private func currentActiveLanguage() -> Language {
        if let lang = inputSourceController?.cachedOrCurrentLanguage() {
            return lang
        }
        stateLock.lock()
        let fallback = _fallbackLanguage
        stateLock.unlock()
        return fallback
    }

    private func currentWordBufferIfInitialized() -> WordBuffer? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _wordBuffer
    }

    private func ensureWordBufferInitialized() -> WordBuffer {
        stateLock.lock()
        if let existing = _wordBuffer {
            stateLock.unlock()
            return existing
        }
        let existingThai = _thaiFilter
        let existingEnglish = _englishFilter
        let existingPrefixes = _prefixWhitelist
        stateLock.unlock()

        let thaiFilter = existingThai ?? TrieFilter(
            words: (try? WordlistLoader.loadDefaultThaiWords()) ?? [],
            userWords: thaiUserDictionary?.allWords() ?? [],
            config: decider.config
        )
        let englishFilter = existingEnglish ?? TrieFilter(
            words: (try? WordlistLoader.loadDefaultEnglishWords()) ?? [],
            userWords: englishUserDictionary?.allWords() ?? [],
            config: decider.config
        )
        let prefixes = existingPrefixes.isEmpty
            ? ((try? WordlistLoader.loadDefaultEnglishPrefixes()) ?? [])
            : existingPrefixes

        stateLock.lock()
        if let existing = _wordBuffer {
            stateLock.unlock()
            return existing
        }
        _thaiFilter = thaiFilter
        _englishFilter = englishFilter
        _prefixWhitelist = prefixes
        let buffer = WordBuffer(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            decider: decider,
            prefixWhitelist: prefixes
        )
        _wordBuffer = buffer
        stateLock.unlock()
        return buffer
    }
}

public struct StubTextInjector: TextInjecting {
    public init() {}
    public func replaceWord(backspaceCount: Int, text: String) throws {}
    public func typeDiff(backspaceCount: Int, appendText: String) throws {}
    public func pasteText(_ text: String) throws {}
}
