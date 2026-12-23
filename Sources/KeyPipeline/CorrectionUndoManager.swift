import Foundation
import LangEngine
import LayoutKit

public struct CorrectionRecord: Equatable, Sendable {
    public let originalRawText: String
    public let replacementText: String
    public let originalLanguage: Language
    public let targetLanguage: Language
    public let learnedWord: String?
    public let leadingPreservedText: String
    public let trailingText: String
    public let deletionGranularity: DeletionGranularity
    public let timestamp: Date

    public init(
        originalRawText: String,
        replacementText: String,
        originalLanguage: Language,
        targetLanguage: Language,
        learnedWord: String? = nil,
        leadingPreservedText: String = "",
        trailingText: String = "",
        deletionGranularity: DeletionGranularity = .unicodeScalar,
        timestamp: Date = Date()
    ) {
        self.originalRawText = originalRawText
        self.replacementText = replacementText
        self.originalLanguage = originalLanguage
        self.targetLanguage = targetLanguage
        self.learnedWord = learnedWord
        self.leadingPreservedText = leadingPreservedText
        self.trailingText = trailingText
        self.deletionGranularity = deletionGranularity
        self.timestamp = timestamp
    }
}

public final class CorrectionUndoManager: @unchecked Sendable {
    private let lock = NSLock()
    private var lastCorrection: CorrectionRecord?
    private var stateGeneration: UInt64 = 0

    public init() {}

    public func recordCorrection(_ record: CorrectionRecord) {
        lock.lock()
        stateGeneration &+= 1
        lastCorrection = record
        lock.unlock()
    }

    public func peekLastCorrection() -> CorrectionRecord? {
        lock.lock()
        defer { lock.unlock() }
        return lastCorrection
    }

    public func clear() {
        lock.lock()
        stateGeneration &+= 1
        lastCorrection = nil
        lock.unlock()
    }

    @discardableResult
    public func undoLastCorrection(
        injector: any TextInjecting,
        inputSourceController: (any InputSourceControlling)?,
        thaiFilter: TrieFilter? = nil,
        englishFilter: TrieFilter? = nil,
        thaiUserDictionary: UserDictionary? = nil,
        englishUserDictionary: UserDictionary? = nil,
        axClient: (any AccessibilitySelecting)? = nil,
        preferAXRangeReplacement: Bool = false,
        deletionGranularity: DeletionGranularity? = nil,
        recoveryCoordinator: ReplacementRecoveryCoordinator? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil,
        onAbandonedBufferedEvents: (([RawKeyEvent]) -> Void)? = nil
    ) throws -> CorrectionRecord? {
        if isCancelled?() == true {
            return nil
        }

        lock.lock()
        guard let record = lastCorrection else {
            lock.unlock()
            return nil
        }
        stateGeneration &+= 1
        let capturedGeneration = stateGeneration
        lastCorrection = nil
        lock.unlock()

        let currentText = record.leadingPreservedText + record.replacementText + record.trailingText
        let restoreText = record.leadingPreservedText + record.originalRawText + record.trailingText

        var textRestored = false

        do {
            let axOutcome: AXRangeReplacementOutcome
            if preferAXRangeReplacement, let axClient {
                axOutcome = axClient.tryReplaceTrailingTextOutcome(currentText, with: restoreText)
            } else {
                axOutcome = .unchangedFallbackSafe
            }

            let observedLanguage = inputSourceController?.cachedOrCurrentLanguage()
            let needsLanguageSwitch = (observedLanguage != record.originalLanguage)

            switch axOutcome {
            case .abortedDoNotFallback:
                lock.lock()
                if lastCorrection == nil && stateGeneration == capturedGeneration {
                    lastCorrection = record
                }
                lock.unlock()
                return nil
            case .replaced:
                textRestored = true
                if needsLanguageSwitch, let inputSourceController {
                    let cancelled = isCancelled ?? { false }
                    if Thread.isMainThread {
                        try inputSourceController.selectLanguage(record.originalLanguage)
                    } else {
                        try inputSourceController.selectLanguageFromWorker(record.originalLanguage, isCancelled: cancelled)
                        _ = inputSourceController.waitForPendingWorkerSwitch(
                            timeout: .milliseconds(40),
                            isCancelled: cancelled
                        )
                    }
                }
            case .unchangedFallbackSafe:
                if axClient?.isFocusedElementSecure() == true {
                    lock.lock()
                    if lastCorrection == nil && stateGeneration == capturedGeneration {
                        lastCorrection = record
                    }
                    lock.unlock()
                    return nil
                }
                let effectiveGranularity = deletionGranularity ?? record.deletionGranularity
                let backspaceCount = WordBuffer.backspaceCount(
                    for: record.leadingPreservedText + record.replacementText,
                    granularity: effectiveGranularity
                ) + WordBuffer.backspaceCount(
                    for: record.trailingText,
                    granularity: effectiveGranularity
                )
                if let recoveryCoordinator {
                    let expectedAcks = TaggedCGEventInjector.expectedAckCount(
                        backspaceCount: backspaceCount,
                        text: restoreText
                    )
                    let timeoutOverride: Duration? = (injector as? TaggedCGEventInjector).map {
                        $0.estimatedDuration(backspaceCount: backspaceCount, text: restoreText) + recoveryCoordinator.timeout
                    }
                    recoveryCoordinator.beginReplacement(
                        expectedAcks: expectedAcks,
                        targetLanguage: record.originalLanguage,
                        timeoutOverride: timeoutOverride
                    )
                }
                func switchToOriginalLanguage() throws {
                    guard needsLanguageSwitch, let inputSourceController else { return }
                    let cancelled = isCancelled ?? { false }
                    if Thread.isMainThread {
                        try inputSourceController.selectLanguage(record.originalLanguage)
                    } else {
                        try inputSourceController.selectLanguageFromWorker(record.originalLanguage, isCancelled: cancelled)
                    }
                }

                func finishEarlyAndReplayBuffered() {
                    guard let recoveryCoordinator else { return }
                    let drained = recoveryCoordinator.finishReplacementEarly()
                    if !drained.isEmpty {
                        onAbandonedBufferedEvents?(drained)
                    }
                }

                if let taggedInjector = injector as? TaggedCGEventInjector {
                    do {
                        try taggedInjector.replaceWord(
                            backspaceCount: backspaceCount,
                            text: restoreText,
                            afterTextPosted: {
                                textRestored = true
                                try switchToOriginalLanguage()
                            }
                        )
                    } catch {
                        finishEarlyAndReplayBuffered()
                        throw error
                    }
                    if needsLanguageSwitch, !Thread.isMainThread {
                        _ = inputSourceController?.waitForPendingWorkerSwitch(
                            timeout: .milliseconds(120),
                            isCancelled: isCancelled ?? { false }
                        )
                    }
                } else {
                    do {
                        try switchToOriginalLanguage()
                    } catch {
                        finishEarlyAndReplayBuffered()
                        throw error
                    }
                    do {
                        try injector.replaceWord(
                            backspaceCount: backspaceCount,
                            text: restoreText
                        )
                        textRestored = true
                    } catch {
                        finishEarlyAndReplayBuffered()
                        if let previousLanguage = observedLanguage,
                           previousLanguage != record.originalLanguage,
                           let inputSourceController {
                            if Thread.isMainThread {
                                try? inputSourceController.selectLanguage(previousLanguage)
                            } else {
                                try? inputSourceController.selectLanguageFromWorker(previousLanguage, isCancelled: { false })
                            }
                        }
                        throw error
                    }
                    if needsLanguageSwitch, !Thread.isMainThread {
                        _ = inputSourceController?.waitForPendingWorkerSwitch(
                            timeout: .milliseconds(40),
                            isCancelled: isCancelled ?? { false }
                        )
                    }
                }
            }
        } catch {
            if !textRestored {
                lock.lock()
                if lastCorrection == nil && stateGeneration == capturedGeneration {
                    lastCorrection = record
                }
                lock.unlock()
            }
            throw error
        }

        let targetFilter: TrieFilter?
        let targetUserDict: UserDictionary?
        switch record.targetLanguage {
        case .thai:
            targetFilter = thaiFilter
            targetUserDict = thaiUserDictionary
        case .english:
            targetFilter = englishFilter
            targetUserDict = englishUserDictionary
        }

        let wordToUnlearn: String
        if let learned = record.learnedWord {
            wordToUnlearn = learned
        } else {
            wordToUnlearn = AutoLearnValidator.extractCoreWord(from: record.replacementText)
        }
        if !wordToUnlearn.isEmpty {
            targetFilter?.unlearnWord(wordToUnlearn)
        }
        if let learned = record.learnedWord {
            try targetUserDict?.unlearnWord(learned)
        } else if !wordToUnlearn.isEmpty, targetUserDict?.contains(wordToUnlearn) == true {
            try targetUserDict?.unlearnWord(wordToUnlearn)
        }

        return record
    }
}
