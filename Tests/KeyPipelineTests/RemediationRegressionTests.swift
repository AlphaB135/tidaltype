import Carbon
import CoreGraphics
import Foundation
import Testing
@testable import KeyPipeline
import LangEngine
import LayoutKit

private func waitUntil(
    timeout: Duration = .seconds(1),
    condition: () -> Bool
) -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() {
            return true
        }
        Thread.sleep(forTimeInterval: 0.002)
    }
    return condition()
}

private final class MainQueueDrainFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func mark() {
        lock.withLock { done = true }
    }

    var isDone: Bool {
        lock.withLock { done }
    }
}

private func drainMainQueue(timeout: Duration = .seconds(1)) async {
    let deadline = ContinuousClock.now + timeout
    let drained = MainQueueDrainFlag()
    DispatchQueue.main.async {
        drained.mark()
    }
    while !drained.isDone && ContinuousClock.now < deadline {
        await MainActor.run {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
        }
    }
}

private func makeLoadedWordBuffer() throws -> WordBuffer {
    let thWords = try WordlistLoader.loadDefaultThaiWords()
    let enWords = try WordlistLoader.loadDefaultEnglishWords()
    let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
    return WordBuffer(
        thaiFilter: TrieFilter(words: thWords),
        englishFilter: TrieFilter(words: enWords),
        decider: CorrectionDecider(),
        prefixWhitelist: prefixes
    )
}

@Suite("M2 Iteration 2 Security and Lifecycle Tests")
struct M2SecurityAndLifecycleTests {
    @Test("H-01: Secure input and AXSecureTextField fail closed in EventTapHook, KeyPipelineController, and SelectionConverter")
    func secureInputAndPasswordFieldFailClosed() throws {
        let secureChecker = MockSecureInputChecker(isSecure: true)
        let wake = WorkerWakeSignal()
        let recovery = ReplacementRecoveryCoordinator()
        recovery.beginReplacement(expectedAcks: 3, targetLanguage: .thai)
        _ = recovery.evaluateTapEvent(RawKeyEvent(kind: .keyDown, keyCode: 4))

        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: recovery,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: secureChecker
        )

        let tapAction = hook.processTapCGEvent(
            type: .keyDown,
            keyCode: 37,
            flags: [],
            isRepeat: false,
            userData: 0
        )
        #expect(tapAction == .passThrough)
        #expect(!recovery.isReplacing)
        let drainedItems = wake.drainWithoutWaiting()
        #expect(drainedItems.contains(.tapReset))
        #expect(!drainedItems.contains { item in
            if case .keyEvent = item { return true }
            return false
        })

        // KeyPipelineController clears WordBuffer on secure focus and skips auto-replace + manualConvert
        let spy = SpyTextInjector()
        let secureToggle = MockSecureInputChecker(isSecure: false)
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: MockInputSourceController(initialLanguage: .english),
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: secureToggle,
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        let mapper = LayoutMapper()
        for scalar in "l;ylf".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode))
        }
        #expect(controller.wordBuffer.rawText == "l;ylf")

        secureToggle.isSecure = true
        let kcU = mapper.keyCode(for: "u", in: .usQwerty)!
        let outcomeDuringSecure = try controller.processSimulatedKeyEvent(
            RawKeyEvent(kind: .keyDown, keyCode: kcU.keyCode)
        )
        #expect(outcomeDuringSecure == .none)
        #expect(controller.wordBuffer.isEmpty)
        #expect(try controller.manualConvert() == nil)
        #expect(spy.recordedCalls().isEmpty)

        // SelectionConverter aborts immediately when focused AXSubrole is AXSecureTextField or secure input is active
        let axSecure = MockRangeAccessibilitySelector(
            selectedText: "l;ylfu",
            writeShouldSucceed: true,
            secureFocused: true
        )
        let pb = MockPasteboardAccessor(initialClipboard: "keep")
        let tis = MockInputSourceController(initialLanguage: .english)
        let converter = SelectionConverter(
            axClient: axSecure,
            pasteboard: pb,
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            pollInterval: .zero,
            pollTimeout: .zero,
            restoreDelay: .zero
        )
        #expect(try converter.convertActiveSelection(currentLanguage: .english, inputSourceController: tis) == nil)
        #expect(axSecure.readCount == 0)
        #expect(axSecure.writeCount == 0)
        #expect(pb.copyCount == 0)
        #expect(pb.pasteCount == 0)
        #expect(tis.currentLanguage() == .english)

        let axNonSecure = MockRangeAccessibilitySelector(selectedText: "l;ylfu", writeShouldSucceed: true, secureFocused: false)
        let converterWithSecureChecker = SelectionConverter(
            axClient: axNonSecure,
            pasteboard: pb,
            secureInputChecker: MockSecureInputChecker(isSecure: true),
            pollInterval: .zero,
            pollTimeout: .zero,
            restoreDelay: .zero
        )
        #expect(try converterWithSecureChecker.convertActiveSelection(currentLanguage: .english, inputSourceController: tis) == nil)
        #expect(axNonSecure.readCount == 0)
    }

    @Test("H-02 and Challenger 3: HotkeyRegistry and tap recovery execute asynchronously off tap thread")
    func offloadsCallbacksOffTapThread() {
        let registry = HotkeyRegistry(carbonBackend: nil)
        let sem = DispatchSemaphore(value: 0)
        registry.onManualConvert = {
            Thread.sleep(forTimeInterval: 0.15)
            sem.signal()
        }

        let downDisp = registry.processTapEvent(
            type: .keyDown,
            keyCode: 51,
            flags: [.maskShift],
            isARepeat: false
        )
        #expect(downDisp == .consume)

        let start = ContinuousClock.now
        let disp = registry.processTapEvent(
            type: .keyUp,
            keyCode: 51,
            flags: [.maskShift],
            isARepeat: false
        )
        let elapsed = ContinuousClock.now - start
        #expect(disp == .consume)
        #if !DEBUG
        #expect(elapsed < .milliseconds(50))
        #else
        #expect(elapsed < .milliseconds(100))
        #endif
        #expect(sem.wait(timeout: .now() + .seconds(1)) == .success)

        // Tap-disabled recovery callback must also run off the tap thread
        let hook = CGEventTapHook(
            wakeSignal: WorkerWakeSignal(),
            recoveryCoordinator: ReplacementRecoveryCoordinator(),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: MockSecureInputChecker(isSecure: false)
        )
        let recoverySem = DispatchSemaphore(value: 0)
        hook.onTapDisabledRecovered = {
            Thread.sleep(forTimeInterval: 0.12)
            recoverySem.signal()
        }
        let tapStart = ContinuousClock.now
        _ = hook.processTapCGEvent(type: .tapDisabledByTimeout, keyCode: 0, flags: [], isRepeat: false, userData: 0)
        let tapElapsed = ContinuousClock.now - tapStart
        #if !DEBUG
        #expect(tapElapsed < .milliseconds(50))
        #else
        #expect(tapElapsed < .milliseconds(100))
        #endif
        #expect(recoverySem.wait(timeout: .now() + .seconds(1)) == .success)
    }

    @Test("H-05 and Minor 1: Concurrent CGEventTapHook start/stop lifecycle does not leak or crash")
    func eventTapStartStopLifecycleConcurrency() async {
        let hook = CGEventTapHook(
            wakeSignal: WorkerWakeSignal(),
            recoveryCoordinator: ReplacementRecoveryCoordinator(),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil)
        )

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<8 {
                group.addTask {
                    if idx % 2 == 0 {
                        _ = hook.start()
                    } else {
                        hook.stop()
                    }
                }
            }
        }
        hook.stop()
        #expect(!hook.isActive)
    }

    @Test("Challenger 1 (Probe 3E): KeyPipelineController.stop() on Main Thread never deadlocks with DispatchQueue.main.sync TIS backend")
    func stopDoesNotDeadlockWithMainSyncTISBackend() async throws {
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let mainSyncBackend = MockMainSyncTISBackend(sources: [kedmanee, us], current: us)
        let tis = TISInputSourceController(backend: mainSyncBackend)
        let spy = SpyTextInjector()

        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: tis,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        try controller.start()
        let initialQueries = mainSyncBackend.currentSourceQueryCount

        // Enqueue multiple keyEvents (including replacement trigger) onto KeyWorkerThread
        let mapper = LayoutMapper()
        for scalar in "l;ylfu".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            controller.wakeSignal.enqueue(.keyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode), sequence: nil))
        }

        // Give worker thread a moment to process keystrokes
        #expect(waitUntil(timeout: .seconds(1)) { !spy.recordedCalls().isEmpty })

        // KeyWorkerThread must NOT have called currentSourceDescriptor() per keystroke!
        #expect(mainSyncBackend.currentSourceQueryCount == initialQueries)

        // Call stop() specifically on the Main Thread and verify < 50 ms (no 500ms deadlock!)
        let stopDuration: Duration = await MainActor.run {
            let t0 = ContinuousClock.now
            controller.stop()
            return ContinuousClock.now - t0
        }
        #if !DEBUG
        #expect(stopDuration < .milliseconds(50))
        #else
        #expect(stopDuration < .milliseconds(250))
        #endif
        #expect(!controller.isRunning)
    }
}

@Suite("M2 Iteration 2 Recovery and Barrier Tests")
struct M2RecoveryAndBarrierTests {
    @Test("H-03: Sequence barrier aborts stale replacement when newer physical keys passed through tap")
    func sequenceBarrierAbortsStaleReplacement() throws {
        let spy = SpyTextInjector()
        let recovery = ReplacementRecoveryCoordinator()
        let wake = WorkerWakeSignal()
        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: recovery,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: MockSecureInputChecker(isSecure: false)
        )

        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: MockInputSourceController(initialLanguage: .english),
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            recoveryCoordinator: recovery,
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["ขอ"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        let mapper = LayoutMapper()
        for scalar in "-v".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            #expect(hook.processTapCGEvent(type: .keyDown, keyCode: kc.keyCode, flags: [], isRepeat: false, userData: 0) == .passThrough)
        }
        let spaceSeqDecision = recovery.evaluateTapEvent(RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode))
        let spaceSeq = spaceSeqDecision.eventSequence

        // Simulate another physical key arriving at tap before worker executes replacement
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
        #expect(recovery.currentEventSequence != spaceSeq)

        // Attempting to begin replacement for stale spaceSeq must fail atomically!
        let began = recovery.tryBeginReplacement(expectedSequence: spaceSeq, expectedAcks: 3, targetLanguage: .thai)
        #expect(!began)
        #expect(!recovery.isReplacing)

        // Full controller worker check: start controller, pass stale sequence directly via wakeSignal
        try controller.start()
        defer { controller.stop() }
        for scalar in "-v".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            let seq = recovery.evaluateTapEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode)).eventSequence
            controller.wakeSignal.enqueue(.keyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode), sequence: seq))
        }
        let staleSpaceSeq = recovery.evaluateTapEvent(RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)).eventSequence
        // Extra physical key increments currentEventSequence before worker picks up staleSpaceSeq
        _ = recovery.evaluateTapEvent(RawKeyEvent(kind: .keyDown, keyCode: 4))
        controller.wakeSignal.enqueue(.keyEvent(RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode), sequence: staleSpaceSeq))

        #expect(waitUntil(timeout: .seconds(1)) { controller.wordBuffer.isEmpty })
        #expect(spy.recordedCalls().isEmpty)
    }

    @Test("H-06 and Challenger 8.1/8.3/8.4: Distinct tags, mouse ordering, real recoveryReplay re-post, and worker timeout poll")
    func recoveryReplayTagsOrderingAndTimeoutPolling() throws {
        // 1. Distinct SyntheticEventTag isolation (Challenger 8.1)
        let clock = TestManualClock()
        let recovery = ReplacementRecoveryCoordinator(timeout: .milliseconds(300), clock: { clock.now() })
        let wake = WorkerWakeSignal()
        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: recovery,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: MockSecureInputChecker(isSecure: false)
        )

        recovery.beginReplacement(expectedAcks: 4, targetLanguage: .thai)
        for _ in 0..<4 {
            #expect(hook.processTapCGEvent(
                type: .keyDown,
                keyCode: 0,
                flags: [],
                isRepeat: false,
                userData: SyntheticEventTag.voiceInjection
            ) == .passThrough)
            #expect(hook.processTapCGEvent(
                type: .keyDown,
                keyCode: 0,
                flags: [],
                isRepeat: false,
                userData: SyntheticEventTag.recoveryReplay
            ) == .passThrough)
            #expect(hook.processTapCGEvent(
                type: .keyDown,
                keyCode: 0,
                flags: [],
                isRepeat: false,
                userData: SyntheticEventTag.selectionClipboard
            ) == .passThrough)
        }
        // None of those tags should have counted as keyReplacement acks!
        #expect(recovery.state == .replacing(targetLanguage: .thai, expectedAcks: 4, receivedAcks: 0, bufferedCount: 0))

        // 2. Event ordering on leftMouseDown during .replacing (Challenger 8.3)
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 4, flags: [], isRepeat: false, userData: 0) == .consume)
        #expect(hook.processTapCGEvent(type: .leftMouseDown, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
        let orderedItems = wake.drainWithoutWaiting()
        #expect(orderedItems.count == 2)
        if case let .replayEvents(evts, reset) = orderedItems[0] {
            #expect(evts.map(\.keyCode) == [4])
            #expect(!reset)
        } else {
            Issue.record("Expected .replayEvents before .leftMouseDown, got \(orderedItems)")
        }
        if case let .keyEvent(mouseEvt, _) = orderedItems[1] {
            #expect(mouseEvt.kind == .leftMouseDown)
        } else {
            Issue.record("Expected .keyEvent(.leftMouseDown) second, got \(orderedItems)")
        }
        recovery.reset()

        // 3. H-06 + Challenger 8.4: Worker timeout poll drains and re-posts buffered keys with SyntheticEventTag.recoveryReplay
        let poster = SpySyntheticEventPoster()
        let injector = TaggedCGEventInjector(poster: poster, clipboard: MockClipboardProvider(), pasteRestoreDelay: .zero)
        let fastTimeoutRecovery = ReplacementRecoveryCoordinator(timeout: .milliseconds(80))
        let controller = KeyPipelineController(
            injector: injector,
            inputSourceController: MockInputSourceController(initialLanguage: .english),
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            recoveryCoordinator: fastTimeoutRecovery,
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        try controller.start()
        defer { controller.stop() }

        fastTimeoutRecovery.beginReplacement(expectedAcks: 5, targetLanguage: .thai)
        let bufferedDecision = fastTimeoutRecovery.evaluateTapEvent(RawKeyEvent(kind: .keyDown, keyCode: 4, modifiers: [.shift]))
        #expect(bufferedDecision.shouldBuffer)

        // Do NOT send any acks or new events; KeyWorkerThread must pollTimeout() and re-post keyCode 4!
        #expect(waitUntil(timeout: .seconds(1)) {
            !fastTimeoutRecovery.isReplacing && !poster.postedEvents().isEmpty
        })
        let replayed = poster.postedEvents()
        #expect(replayed.contains(.key(
            virtualKey: 4,
            keyDown: true,
            flagsRaw: CGEventFlags.maskShift.rawValue,
            userData: SyntheticEventTag.recoveryReplay
        )))
        #expect(replayed.contains(.key(
            virtualKey: 4,
            keyDown: false,
            flagsRaw: CGEventFlags.maskShift.rawValue,
            userData: SyntheticEventTag.recoveryReplay
        )))
    }
}

@Suite("M2 Iteration 2 Backspace, WordBuffer, and Integration Tests")
struct M2BackspaceWordBufferAndIntegrationTests {
    @Test("H-04: PerAppRule DeletionGranularity defaults, grapheme vs scalar backspaces, and AX range replacement")
    func deletionGranularityAndAXRangeReplacement() throws {
        let workspace = MockWorkspaceObserver(frontmost: "com.apple.Terminal")
        let store = PerAppRuleStore(workspaceObserver: workspace)
        // All apps default to .unicodeScalar (matching AppKit, Blink, WebKit, Monaco, and terminal TUI apps);
        // .graphemeCluster remains available via explicit PerAppRule override.
        #expect(store.resolvedDeletionGranularity(for: "com.apple.Terminal") == .unicodeScalar)
        #expect(store.resolvedDeletionGranularity(for: "com.googlecode.iterm2") == .unicodeScalar)
        #expect(store.resolvedDeletionGranularity(for: "com.microsoft.VSCode") == .unicodeScalar)
        #expect(store.resolvedDeletionGranularity(for: "com.google.Chrome") == .unicodeScalar)
        #expect(store.resolvedDeletionGranularity(for: "com.brave.Browser") == .unicodeScalar)
        #expect(store.resolvedDeletionGranularity(for: "com.apple.TextEdit") == .unicodeScalar)
        #expect(store.resolvedDeletionGranularity(for: nil) == .unicodeScalar)

        // Explicit per-app grapheme-cluster override still resolves cleanly
        store.setRule(PerAppRule(bundleIdentifier: "com.apple.Terminal", deletionGranularity: .graphemeCluster))
        #expect(store.resolvedDeletionGranularity(for: "com.apple.Terminal") == .graphemeCluster)

        // AX range replacement is opt-in / native AppKit allowlist only so Chromium/Electron/WebKit never highlight without replacing.
        #expect(store.resolvedPreferAXRangeReplacement(for: "com.apple.TextEdit") == true)
        #expect(store.resolvedPreferAXRangeReplacement(for: "com.apple.Stickies") == true)
        #expect(store.resolvedPreferAXRangeReplacement(for: "com.brave.Browser") == false)
        #expect(store.resolvedPreferAXRangeReplacement(for: "com.google.Chrome") == false)
        #expect(store.resolvedPreferAXRangeReplacement(for: "com.microsoft.VSCode") == false)
        #expect(store.resolvedPreferAXRangeReplacement(for: "com.apple.Notes") == false)
        #expect(store.resolvedPreferAXRangeReplacement(for: nil) == false)

        // Backward-compatible JSON decoding without new keys
        let legacyJSON = Data("""
        [
          {"bundleIdentifier":"com.legacy.App","correctionMode":"manual","pasteboardOnRelease":true},
          {"bundleIdentifier":"com.apple.TextEdit","correctionMode":"automatic"}
        ]
        """.utf8)
        let decoded = try JSONDecoder().decode([PerAppRule].self, from: legacyJSON)
        #expect(decoded.count == 2)
        #expect(decoded[0].deletionGranularity == nil)
        #expect(decoded[0].preferAXRangeReplacement == false)
        #expect(decoded[1].preferAXRangeReplacement == true)

        // Terminal grapheme deletion: "้ำสสน" (5 scalars, 4 grapheme clusters) -> 4 backspaces, NOT 5!
        let spyTerminal = SpyTextInjector()
        let tisTerminal = MockInputSourceController(initialLanguage: .thai)
        let controllerTerminal = KeyPipelineController(
            injector: spyTerminal,
            inputSourceController: tisTerminal,
            perAppRuleStore: store,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                pasteboard: MockPasteboardAccessor(),
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )
        store.simulateApplicationActivation(bundleIdentifier: "com.apple.Terminal")

        let mapper = LayoutMapper()
        for scalar in "้ำสสน".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .thaiKedmanee)!
            let mods: KeyModifiers = kc.isShifted ? [.shift] : []
            _ = try controllerTerminal.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods))
        }
        #expect(spyTerminal.recordedCalls() == [.replaceWord(backspaceCount: 4, text: "hello")])

        // Switch to TextEdit (scalar) and verify "สวัสดี" undo uses 6 backspaces vs 4 in grapheme-cluster mode
        let undoGrapheme = CorrectionUndoManager()
        undoGrapheme.recordCorrection(CorrectionRecord(
            originalRawText: "l;ylfu",
            replacementText: "สวัสดี",
            originalLanguage: .english,
            targetLanguage: .thai,
            deletionGranularity: .graphemeCluster
        ))
        let spyUndo = SpyTextInjector()
        _ = try undoGrapheme.undoLastCorrection(injector: spyUndo, inputSourceController: nil)
        #expect(spyUndo.recordedCalls() == [.replaceWord(backspaceCount: 4, text: "l;ylfu")])

        // AX range replacement first on TextEdit -> 0 backspaces posted via TextInjecting!
        let axRange = MockRangeAccessibilitySelector(
            fullText: "prefix l;ylfu",
            supportsRangeReplacement: true
        )
        let spyUnused = SpyTextInjector()
        let tisAX = MockInputSourceController(initialLanguage: .english)
        let textEditStore = PerAppRuleStore(workspaceObserver: MockWorkspaceObserver(frontmost: "com.apple.TextEdit"))
        textEditStore.startObserving()
        defer { textEditStore.stopObserving() }
        let axController = KeyPipelineController(
            injector: spyUnused,
            inputSourceController: tisAX,
            perAppRuleStore: textEditStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: axRange,
                pasteboard: MockPasteboardAccessor(),
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )
        for scalar in "l;ylfu".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            _ = try axController.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode))
        }
        #expect(axRange.fullText == "prefix สวัสดี")
        #expect(spyUnused.recordedCalls().isEmpty)
        #expect(tisAX.currentLanguage() == .thai)

        // AX range undo also uses 0 backspaces
        _ = try axController.undoLastCorrection()
        #expect(axRange.fullText == "prefix l;ylfu")
        #expect(spyUnused.recordedCalls().isEmpty)
        #expect(tisAX.currentLanguage() == .english)
    }

    @Test("Challenger 2 (Probe 2D): Mid-word Thai compound tails never corrupt back into English")
    func thaiCompoundTailsStayThaiAfterMidWordSwitch() throws {
        let buffer = try makeLoadedWordBuffer()
        let translator = UCKeyTranslator()
        let mapper = LayoutMapper()

        let compounds: [(rawASCII: String, expectedThai: String)] = [
            ("dEs,kpits;jk'xitgmL", "กฎหมายระหว่างประเทศ"),
            ("ditf^doeglup'", "กระดูกนำเสียง"),
            ("d[g9hod]k'lit[y;", "กบเต้นกลางสระบัว"),
            ("difavlavibd", "กรดฟอสฟอริก"),
            ("dit0kpot,IR]", "กระจายนะมณฑล"),
            ("ditfkorb'", "กระดานพิง"),
            ("dit9bdoeihvo", "กระติกนำร้อน"),
            ("dit96hog9nvo", "กระตุ้นเตือน"),
            ("l;ylfu;yoouh", "สวัสดีวันนี้"),
        ]

        for (rawASCII, expectedThai) in compounds {
            buffer.reset()
            var lang: Language = .english
            var rendered = ""

            for scalar in rawASCII.unicodeScalars {
                let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: lang)!
                rendered.append(Character(translated.rawScalar))
                let outcome = buffer.processKeyEvent(
                    RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods),
                    translated: translated,
                    currentLanguage: lang,
                    correctionMode: .automatic
                )
                if case let .replace(target, _, replacement, trailing, bsCount, _) = outcome {
                    #expect(target == .thai, "Compound tail flipped back to English for \(expectedThai)")
                    rendered.removeLast(bsCount)
                    rendered += replacement + trailing
                    lang = target
                }
            }

            let spaceTranslated = translator.translate(keyCode: KeyClassifier.spaceKeyCode, modifiers: [], currentLanguage: lang)
            rendered.append(" ")
            let spaceOutcome = buffer.processKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode),
                translated: spaceTranslated,
                currentLanguage: lang,
                correctionMode: .automatic
            )
            if case let .replace(target, _, replacement, trailing, bsCount, _) = spaceOutcome {
                #expect(target == .thai)
                rendered.removeLast(bsCount)
                rendered += replacement + trailing
                lang = target
            }

            #expect(lang == .thai)
            #expect(rendered == expectedThai + " ")
        }
    }

    @Test("Challenger 7: Leading quotes/parens and \"hello\" in Thai mode convert cleanly without tail corruption")
    func quotesAndParensAcrossLayouts() throws {
        let buffer = try makeLoadedWordBuffer()
        let translator = UCKeyTranslator()
        let mapper = LayoutMapper()

        func runWord(
            _ asciiKeys: String,
            startLang: Language,
            granularity: DeletionGranularity = .graphemeCluster
        ) -> (output: String, endLang: Language) {
            buffer.reset()
            var lang = startLang
            var out = ""
            var outScalars = String.UnicodeScalarView()

            func applyReplace(replacement: String, trailing: String, bsCount: Int) {
                switch granularity {
                case .graphemeCluster:
                    out.removeLast(bsCount)
                    out += replacement + trailing
                case .unicodeScalar:
                    outScalars.removeLast(bsCount)
                    outScalars.append(contentsOf: (replacement + trailing).unicodeScalars)
                }
            }

            for scalar in asciiKeys.unicodeScalars {
                let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: lang)!
                out.append(Character(translated.rawScalar))
                outScalars.append(translated.rawScalar)
                let outcome = buffer.processKeyEvent(
                    RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods),
                    translated: translated,
                    currentLanguage: lang,
                    correctionMode: .automatic,
                    deletionGranularity: granularity
                )
                if case let .replace(target, _, replacement, trailing, bsCount, _) = outcome {
                    applyReplace(replacement: replacement, trailing: trailing, bsCount: bsCount)
                    lang = target
                }
            }
            let spaceTrans = translator.translate(keyCode: KeyClassifier.spaceKeyCode, modifiers: [], currentLanguage: lang)
            out.append(" ")
            outScalars.append(" ")
            let spaceOutcome = buffer.processKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode),
                translated: spaceTrans,
                currentLanguage: lang,
                correctionMode: .automatic,
                deletionGranularity: granularity
            )
            if case let .replace(target, _, replacement, trailing, bsCount, _) = spaceOutcome {
                applyReplace(replacement: replacement, trailing: trailing, bsCount: bsCount)
                lang = target
            }
            return (granularity == .graphemeCluster ? out : String(outScalars), lang)
        }

        for granularity in [DeletionGranularity.graphemeCluster, DeletionGranularity.unicodeScalar] {
            let quotedThai = runWord("\"l;ylfu", startLang: .english, granularity: granularity)
            #expect(quotedThai.output == "\"สวัสดี ")
            #expect(quotedThai.endLang == .thai)

            let parenThai = runWord("(l;ylfu", startLang: .english, granularity: granularity)
            #expect(parenThai.output == "(สวัสดี ")
            #expect(parenThai.endLang == .thai)

            let quotedHello = runWord("\"hello\"", startLang: .thai, granularity: granularity)
            #expect(quotedHello.output == "\"hello\" ")
            #expect(quotedHello.endLang == .english)

            let parenHi = runWord("(hi)", startLang: .thai, granularity: granularity)
            #expect(parenHi.output == "(hi) ")
            #expect(parenHi.endLang == .english)
        }
    }

    @Test("Challenger 4 (Probe 4A) & Challenger 5 (Probe 2E): TIS same-language no-op and PerApp preferredLanguage")
    func tisNoOpTrapAndPerAppPreferredLanguage() throws {
        // Probe 4A
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let backend = MockTISSystemBackend(sources: [kedmanee, us], current: kedmanee)
        let clock = TestManualClock()
        let tis = TISInputSourceController(backend: backend, selfNotificationWindow: .milliseconds(400), clock: { clock.now() })
        final class ObservedList: @unchecked Sendable {
            private let lock = NSLock()
            var values: [Language?] = []
            func append(_ lang: Language?) { lock.lock(); values.append(lang); lock.unlock() }
            func all() -> [Language?] { lock.lock(); defer { lock.unlock() }; return values }
        }
        let observed = ObservedList()
        tis.onExternalLanguageChange = { observed.append($0) }
        tis.startObserving()
        defer { tis.stopObserving() }

        // No-op selectLanguage(.thai) when already .thai must NOT arm self-notification suppression
        try tis.selectLanguage(.thai)
        #expect(backend.selectedIDs.isEmpty)

        clock.advance(by: .milliseconds(100))
        backend.triggerSourceChangeNotification(newCurrent: us)
        clock.advance(by: .milliseconds(50))
        backend.triggerSourceChangeNotification(newCurrent: kedmanee)
        #expect(observed.all() == [.english, .thai])

        // Probe 2E
        let workspace = MockWorkspaceObserver(frontmost: "com.apple.TextEdit")
        let store = PerAppRuleStore(
            rules: [PerAppRule(bundleIdentifier: "com.apple.Xcode", correctionMode: .automatic, preferredLanguage: .english)],
            workspaceObserver: workspace
        )
        let mockTIS = MockInputSourceController(initialLanguage: .thai)
        let controller = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: mockTIS,
            perAppRuleStore: store,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )
        try controller.start()
        defer { controller.stop() }

        store.simulateApplicationActivation(bundleIdentifier: "com.apple.Xcode")
        #expect(mockTIS.selectCalls == [.english])
        #expect(mockTIS.currentLanguage() == .english)
    }

    @Test("Challenger 6 (Probe 4B), M-05, and Minor 2: Modifier-only PTT multi-key release, stop/tap-disable cancel, and repeat consume")
    func pttEdgeCases() {
        final class Log: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
            func all() -> [String] { lock.lock(); defer { lock.unlock() }; return items }
            func clear() { lock.lock(); items.removeAll(); lock.unlock() }
        }
        let log = Log()

        // 1. Modifier-only Right Option (61) release while Left Option (58) held
        let registry = HotkeyRegistry(
            bindings: [.pushToTalk: HotkeyBinding(keyCode: 61, modifiers: [.option], isModifierOnly: true)],
            carbonBackend: nil
        )
        registry.onPushToTalkDown = { log.append("down") }
        registry.onPushToTalkUp = { log.append("up") }
        registry.onPushToTalkCancel = { log.append("cancel") }

        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 58, flags: [.maskAlternate], isARepeat: false)
        #expect(registry.pushToTalkActive)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        #expect(!registry.pushToTalkActive)
        #expect(waitUntil { log.all() == ["down", "up"] })

        // 2. Injectable ModifierKeyStateChecking
        log.clear()
        let keyState = MockModifierKeyStateChecker()
        let hwRegistry = HotkeyRegistry(
            bindings: [.pushToTalk: HotkeyBinding(keyCode: 61, modifiers: [.option], isModifierOnly: true)],
            carbonBackend: nil,
            modifierKeyStateChecker: keyState
        )
        hwRegistry.onPushToTalkDown = { log.append("down") }
        hwRegistry.onPushToTalkUp = { log.append("up") }
        keyState.setPressed(61, isPressed: true)
        _ = hwRegistry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        #expect(hwRegistry.pushToTalkActive)
        keyState.setPressed(61, isPressed: false)
        _ = hwRegistry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        #expect(!hwRegistry.pushToTalkActive)
        #expect(waitUntil { log.all() == ["down", "up"] })

        // 3. Minor 2: Repeat Space consumed even after Option released while PTT active
        log.clear()
        let spaceRegistry = HotkeyRegistry(
            bindings: [.pushToTalk: HotkeyBinding(keyCode: 49, modifiers: [.option], isModifierOnly: false)],
            carbonBackend: nil
        )
        spaceRegistry.onPushToTalkDown = { log.append("down") }
        spaceRegistry.onPushToTalkUp = { log.append("up") }
        spaceRegistry.onPushToTalkCancel = { log.append("cancel") }

        #expect(spaceRegistry.processTapEvent(type: .keyDown, keyCode: 49, flags: [.maskAlternate], isARepeat: false) == .consume)
        #expect(spaceRegistry.processTapEvent(type: .keyDown, keyCode: 49, flags: [], isARepeat: true) == .consume)

        // 4. M-05: stop() and tapDisabledByTimeout cancel active PTT
        spaceRegistry.stop()
        #expect(!spaceRegistry.pushToTalkActive)
        #expect(waitUntil { log.all() == ["down", "cancel"] })

        log.clear()
        let hook = CGEventTapHook(
            wakeSignal: WorkerWakeSignal(),
            recoveryCoordinator: ReplacementRecoveryCoordinator(),
            hotkeyRegistry: spaceRegistry,
            secureInputChecker: MockSecureInputChecker(isSecure: false)
        )
        _ = spaceRegistry.processTapEvent(type: .keyDown, keyCode: 49, flags: [.maskAlternate], isARepeat: false)
        #expect(spaceRegistry.pushToTalkActive)
        _ = hook.processTapCGEvent(type: .tapDisabledByTimeout, keyCode: 0, flags: [], isRepeat: false, userData: 0)
        #expect(!spaceRegistry.pushToTalkActive)
        #expect(waitUntil { log.all() == ["down", "cancel"] })
    }

    @Test("M-03 and M-04: SelectionConverter defer clipboard restore and CorrectionUndoManager error preservation")
    func selectionRestoreOnErrorAndUndoRecordPreservation() throws {
        // M-03 Path 1: Copy succeeds with empty string -> restores original clipboard
        let pbEmpty = MockPasteboardAccessor(initialClipboard: "user-secret-clip")
        pbEmpty.copiedTextToSimulate = ""
        let convEmpty = SelectionConverter(
            axClient: MockAccessibilitySelector(selectedText: nil, writeShouldSucceed: false),
            pasteboard: pbEmpty,
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            pollInterval: .zero,
            pollTimeout: .milliseconds(10),
            restoreDelay: .zero
        )
        #expect(try convEmpty.convertActiveSelection(currentLanguage: .english, inputSourceController: nil) == nil)
        #expect(pbEmpty.restoreAttempted)
        #expect(pbEmpty.readString() == "user-secret-clip")

        // M-03 Path 2: postTaggedPaste throws -> defer STILL restores original clipboard
        final class PasteThrowPasteboard: PasteboardAccessing, @unchecked Sendable {
            private let base = MockPasteboardAccessor(initialClipboard: "saved-before-paste-throw")
            init() { base.copiedTextToSimulate = "l;ylfu" }
            var changeCount: Int { base.changeCount }
            func snapshot() -> [[String: Data]] { base.snapshot() }
            func restore(_ snapshot: [[String: Data]], expectedChangeCount: Int) { base.restore(snapshot, expectedChangeCount: expectedChangeCount) }
            func readString() -> String? { base.readString() }
            func writeString(_ text: String) { base.writeString(text) }
            func postTaggedCopy() throws { try base.postTaggedCopy() }
            func postTaggedPaste() throws { throw MockTestError() }
            func currentString() -> String? { base.readString() }
        }
        let pbThrow = PasteThrowPasteboard()
        let convThrow = SelectionConverter(
            axClient: MockAccessibilitySelector(selectedText: nil, writeShouldSucceed: false),
            pasteboard: pbThrow,
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            pollInterval: .zero,
            pollTimeout: .milliseconds(10),
            restoreDelay: .zero
        )
        #expect(throws: MockTestError.self) {
            try convThrow.convertActiveSelection(currentLanguage: .english, inputSourceController: nil)
        }
        #expect(pbThrow.currentString() == "saved-before-paste-throw")

        // M-04: Undo preserves lastCorrection if injector or selectLanguage throws
        let undo = CorrectionUndoManager()
        let record = CorrectionRecord(
            originalRawText: "l;ylfu",
            replacementText: "สวัสดี",
            originalLanguage: .english,
            targetLanguage: .thai
        )
        undo.recordCorrection(record)

        let throwingInjector = ThrowingTextInjector()
        #expect(throws: MockTestError.self) {
            try undo.undoLastCorrection(injector: throwingInjector, inputSourceController: nil)
        }
        #expect(undo.peekLastCorrection() == record)

        let throwingTIS = ThrowingInputSourceController()
        let spyOK = SpyTextInjector()
        #expect(throws: MockTestError.self) {
            try undo.undoLastCorrection(injector: spyOK, inputSourceController: throwingTIS)
        }
        #expect(undo.peekLastCorrection() == record)

        // Retry succeeds once dependencies succeed
        throwingTIS.shouldThrowOnSelect = false
        let retried = try undo.undoLastCorrection(injector: spyOK, inputSourceController: throwingTIS)
        #expect(retried == record)
        #expect(undo.peekLastCorrection() == nil)
    }
}

@Suite("M2 Iteration 3 Challenger and Reviewer Remediation Tests")
struct M2Iteration3RemediationTests {
    @Test("Finding 1 (Probe 3E-manualConvert & 3E-undo): KeyPipelineController.stop() on Main Thread finishes < 50ms")
    func stopDoesNotDeadlockOnManualConvertOrUndo() async throws {
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")

        // 1. Probe 3E-manualConvert (AX selection path)
        let backend1 = MockMainSyncTISBackend(sources: [kedmanee, us], current: us)
        let tis1 = TISInputSourceController(backend: backend1)
        let ax1 = MockRangeAccessibilitySelector(selectedText: "l;ylfu", writeShouldSucceed: true)
        let controller1 = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: tis1,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: ax1,
                pasteboard: MockPasteboardAccessor(),
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        try controller1.start()
        controller1.wakeSignal.enqueue(.manualConvert)
        try await Task.sleep(for: .milliseconds(10))

        let manualStopDuration: Duration = await MainActor.run {
            let t0 = ContinuousClock.now
            controller1.stop()
            return ContinuousClock.now - t0
        }
        #if !DEBUG
        #expect(manualStopDuration < .milliseconds(50))
        #else
        #expect(manualStopDuration < .milliseconds(250))
        #endif
        #expect(!controller1.isRunning)

        // 2. Probe 3E-undo
        let backend2 = MockMainSyncTISBackend(sources: [kedmanee, us], current: kedmanee)
        let tis2 = TISInputSourceController(backend: backend2)
        let spy2 = SpyTextInjector()
        let controller2 = KeyPipelineController(
            injector: spy2,
            inputSourceController: tis2,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                pasteboard: MockPasteboardAccessor(),
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        controller2.undoManager.recordCorrection(CorrectionRecord(
            originalRawText: "l;ylfu",
            replacementText: "สวัสดี",
            originalLanguage: .english,
            targetLanguage: .thai
        ))
        try controller2.start()
        controller2.wakeSignal.enqueue(.undoLastCorrection)
        try await Task.sleep(for: .milliseconds(10))

        let undoStopDuration: Duration = await MainActor.run {
            let t0 = ContinuousClock.now
            controller2.stop()
            return ContinuousClock.now - t0
        }
        #if !DEBUG
        #expect(undoStopDuration < .milliseconds(50))
        #else
        #expect(undoStopDuration < .milliseconds(250))
        #endif
        #expect(!controller2.isRunning)
    }

    @Test("Finding 2 (H-05): Multi-waiter CGEventTapHook start/stop completes < 250ms with zero 2s semaphore stalls")
    func multiWaiterEventTapHammerIsFast() {
        let hook = CGEventTapHook(
            wakeSignal: WorkerWakeSignal(),
            recoveryCoordinator: ReplacementRecoveryCoordinator(),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil)
        )

        // Warm up CGEvent.tapCreate Mach port once, then hammer with 4 concurrent OS threads
        _ = hook.start()
        hook.stop()

        let start4Group = DispatchGroup()
        let start4Clock = ContinuousClock.now
        for _ in 0..<4 {
            start4Group.enter()
            let t = Thread {
                _ = hook.start()
                start4Group.leave()
            }
            t.qualityOfService = .userInteractive
            t.start()
        }
        #expect(start4Group.wait(timeout: .now() + .seconds(2)) == .success)
        let start4Elapsed = ContinuousClock.now - start4Clock
        #if !DEBUG
        #expect(start4Elapsed < .milliseconds(250))
        #else
        #expect(start4Elapsed < .seconds(1))
        #endif

        // 20 concurrent start()/stop() hammer (5 iterations each)
        let hammerGroup = DispatchGroup()
        let hammerClock = ContinuousClock.now
        for threadIdx in 0..<20 {
            hammerGroup.enter()
            let t = Thread {
                for iter in 0..<5 {
                    if (threadIdx + iter) % 2 == 0 {
                        _ = hook.start()
                    } else {
                        hook.stop()
                    }
                }
                hammerGroup.leave()
            }
            t.qualityOfService = .userInteractive
            t.start()
        }
        #expect(hammerGroup.wait(timeout: .now() + .seconds(2)) == .success)
        hook.stop()
        let hammerElapsed = ContinuousClock.now - hammerClock
        #if !DEBUG
        #expect(hammerElapsed < .milliseconds(500))
        #else
        #expect(hammerElapsed < .seconds(2))
        #endif
        #expect(!hook.isActive)
    }

    @Test("Finding 3 (Probe 4A-workerFail): selectLanguageFromWorker rolls back cache on async selectSource failure")
    func workerSelectLanguageRollbackOnAsyncFailure() async throws {
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let backend = MockMainSyncTISBackend(sources: [kedmanee, us], current: us)
        backend.selectSourceError = InputSourceError.selectionFailed(-50)

        let tis = TISInputSourceController(backend: backend)
        tis.startObserving()
        defer { tis.stopObserving() }
        #expect(tis.cachedOrCurrentLanguage() == .english)

        let workerTask = Task.detached {
            try tis.selectLanguageFromWorker(.thai, isCancelled: { false })
        }
        try await workerTask.value

        await drainMainQueue()

        // Must NOT remain poisoned as .thai!
        #expect(tis.cachedOrCurrentLanguage() == .english)

        // Once backend recovers, a subsequent switch to .thai must NOT be suppressed as a cached no-op!
        backend.selectSourceError = nil
        let retryTask = Task.detached {
            try tis.selectLanguageFromWorker(.thai, isCancelled: { false })
        }
        try await retryTask.value

        await drainMainQueue()
        #expect(tis.cachedOrCurrentLanguage() == .thai)
    }

    @Test("Finding 4: Grapheme-cluster backspace preserves preceding space before Thai leading combining marks")
    func graphemeClusterPreservesSpaceBeforeLeadingCombiningMark() throws {
        let mapper = LayoutMapper()

        func simulateGraphemeEditor(
            _ text: inout String,
            backspaceCount: Int,
            insert: String
        ) {
            text.removeLast(backspaceCount)
            text += insert
        }

        // 1. WordBuffer direct test in .graphemeCluster mode
        let buffer = try makeLoadedWordBuffer()
        let translator = UCKeyTranslator()
        var editor = ""
        var lang: Language = .thai

        func typeString(_ ascii: String) {
            for scalar in ascii.unicodeScalars {
                let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: lang)!
                editor.append(Character(translated.rawScalar))
                let outcome = buffer.processKeyEvent(
                    RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods),
                    translated: translated,
                    currentLanguage: lang,
                    correctionMode: .automatic,
                    deletionGranularity: .graphemeCluster
                )
                if case let .replace(target, _, replacement, trailing, bsCount, _) = outcome {
                    simulateGraphemeEditor(&editor, backspaceCount: bsCount, insert: replacement + trailing)
                    lang = target
                }
            }
        }

        func typeSpace() {
            let spaceTrans = translator.translate(keyCode: KeyClassifier.spaceKeyCode, modifiers: [], currentLanguage: lang)
            editor.append(" ")
            let outcome = buffer.processKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode),
                translated: spaceTrans,
                currentLanguage: lang,
                correctionMode: .automatic,
                deletionGranularity: .graphemeCluster
            )
            if case let .replace(target, _, replacement, trailing, bsCount, _) = outcome {
                simulateGraphemeEditor(&editor, backspaceCount: bsCount, insert: replacement + trailing)
                lang = target
            }
        }

        // Type "ครับ " in Thai mode (8iy[ + Space), then "hello" ("้ำสส" + "o")
        typeString("8iy[")
        typeSpace()
        #expect(editor == "ครับ ")
        typeString("hell")
        #expect(editor == "ครับ hell")
        #expect(lang == .english)
        typeString("o")
        typeSpace()
        #expect(editor == "ครับ hello ")

        // At start of field (no preceding space): must NOT invent a leading space!
        buffer.reset()
        editor = ""
        lang = .thai
        typeString("hello")
        #expect(editor == "hello")

        // 2. Full KeyPipelineController with explicit .graphemeCluster rule (AX range disabled & explicitly enabled)
        let store = PerAppRuleStore(
            rules: [
                PerAppRule(
                    bundleIdentifier: "com.apple.Terminal",
                    deletionGranularity: .graphemeCluster,
                    preferAXRangeReplacement: false
                ),
            ],
            workspaceObserver: MockWorkspaceObserver(frontmost: "com.apple.Terminal")
        )
        store.startObserving()
        defer { store.stopObserving() }
        let spy = SpyTextInjector()
        let tis = MockInputSourceController(initialLanguage: .thai)
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: tis,
            perAppRuleStore: store,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                pasteboard: MockPasteboardAccessor(),
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["ครับ", "สวัสดี"]),
            englishFilter: TrieFilter(words: ["hell", "hello"])
        )

        var controllerEditor = ""
        for scalar in "8iy[".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            let t = translator.translate(keyCode: kc.keyCode, modifiers: [], currentLanguage: tis.currentLanguage()!)!
            controllerEditor.append(Character(t.rawScalar))
            _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode))
        }
        controllerEditor.append(" ")
        _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode))
        #expect(controllerEditor == "ครับ ")

        for scalar in "hello".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            let t = translator.translate(keyCode: kc.keyCode, modifiers: [], currentLanguage: tis.currentLanguage()!)!
            controllerEditor.append(Character(t.rawScalar))
            let out = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode))
            if case let .replace(_, _, replacement, trailing, bsCount, _) = out {
                simulateGraphemeEditor(&controllerEditor, backspaceCount: bsCount, insert: replacement + trailing)
            }
        }
        #expect(controllerEditor == "ครับ hello")
        #expect(spy.recordedCalls() == [.replaceWord(backspaceCount: 3, text: " hell")])
        #expect(tis.currentLanguage() == .english)

        // AX range replacement path when explicitly enabled on a graphemeCluster app must NOT double-insert space
        let axStore = PerAppRuleStore(
            rules: [
                PerAppRule(
                    bundleIdentifier: "com.apple.Terminal",
                    deletionGranularity: .graphemeCluster,
                    preferAXRangeReplacement: true
                ),
            ],
            workspaceObserver: MockWorkspaceObserver(frontmost: "com.apple.Terminal")
        )
        axStore.startObserving()
        defer { axStore.stopObserving() }
        let axRange = MockRangeAccessibilitySelector(fullText: "ครับ ้ำสส", supportsRangeReplacement: true)
        let axTIS = MockInputSourceController(initialLanguage: .thai)
        let axController = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: axTIS,
            perAppRuleStore: axStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: axRange,
                pasteboard: MockPasteboardAccessor(),
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["ครับ", "สวัสดี"]),
            englishFilter: TrieFilter(words: ["hell", "hello"])
        )
        // Simulate typing "ครับ " then "้ำสส" (on a buffer whose preceding scalar is " ")
        axController.wordBuffer.reset()
        _ = try axController.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode))
        for scalar in "hell".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            _ = try axController.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode))
        }
        #expect(axRange.fullText == "ครับ hell")
    }

    @Test("Finding 5: Paired delimiters (quotes, parens, brackets) and post-mid-word-switch <BS> + manualConvert")
    func pairedDelimitersAndPostSwitchBackspace() throws {
        let buffer = try makeLoadedWordBuffer()
        let translator = UCKeyTranslator()
        let mapper = LayoutMapper()

        func runWord(
            _ asciiKeys: String,
            startLang: Language,
            granularity: DeletionGranularity
        ) -> (output: String, endLang: Language) {
            buffer.reset()
            var lang = startLang
            var out = ""
            var outScalars = String.UnicodeScalarView()

            func applyReplace(replacement: String, trailing: String, bsCount: Int) {
                switch granularity {
                case .graphemeCluster:
                    out.removeLast(bsCount)
                    out += replacement + trailing
                case .unicodeScalar:
                    outScalars.removeLast(bsCount)
                    outScalars.append(contentsOf: (replacement + trailing).unicodeScalars)
                }
            }

            for scalar in asciiKeys.unicodeScalars {
                let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: lang)!
                out.append(Character(translated.rawScalar))
                outScalars.append(translated.rawScalar)
                let outcome = buffer.processKeyEvent(
                    RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods),
                    translated: translated,
                    currentLanguage: lang,
                    correctionMode: .automatic,
                    deletionGranularity: granularity
                )
                if case let .replace(target, _, replacement, trailing, bsCount, _) = outcome {
                    applyReplace(replacement: replacement, trailing: trailing, bsCount: bsCount)
                    lang = target
                }
            }
            let spaceTrans = translator.translate(keyCode: KeyClassifier.spaceKeyCode, modifiers: [], currentLanguage: lang)
            out.append(" ")
            outScalars.append(" ")
            let spaceOutcome = buffer.processKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode),
                translated: spaceTrans,
                currentLanguage: lang,
                correctionMode: .automatic,
                deletionGranularity: granularity
            )
            if case let .replace(target, _, replacement, trailing, bsCount, _) = spaceOutcome {
                applyReplace(replacement: replacement, trailing: trailing, bsCount: bsCount)
                lang = target
            }
            return (granularity == .graphemeCluster ? out : String(outScalars), lang)
        }

        for granularity in [DeletionGranularity.unicodeScalar, DeletionGranularity.graphemeCluster] {
            let quotedPair = runWord("\"l;ylfu\"", startLang: .english, granularity: granularity)
            #expect(quotedPair.output == "\"สวัสดี\" ")
            #expect(quotedPair.endLang == .thai)

            let parenPair = runWord("(l;ylfu)", startLang: .english, granularity: granularity)
            #expect(parenPair.output == "(สวัสดี) ")
            #expect(parenPair.endLang == .thai)

            let bracketOpen = runWord("[l;ylfu", startLang: .english, granularity: granularity)
            #expect(bracketOpen.output == "[สวัสดี ")
            #expect(bracketOpen.endLang == .thai)

            let bracketPair = runWord("[l;ylfu]", startLang: .english, granularity: granularity)
            #expect(bracketPair.output == "[สวัสดี] ")
            #expect(bracketPair.endLang == .thai)
        }

        // Post-mid-word-switch <BS> must stay synced with thaiFilter & manualConvert
        buffer.reset()
        var lang: Language = .english
        for scalar in "l;ylfu".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            let t = translator.translate(keyCode: kc.keyCode, modifiers: [], currentLanguage: lang)!
            let out = buffer.processKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode),
                translated: t,
                currentLanguage: lang,
                correctionMode: .automatic
            )
            if case let .replace(target, _, _, _, _, _) = out {
                lang = target
            }
        }
        #expect(lang == .thai)
        #expect(!buffer.isEmpty)
        #expect(buffer.rawText == "สวัสดี")

        // Press <BS>, then 'u' ('ี') -> thaiFilter must still match "สวัสดี" (not "สวัสดีี"!)
        _ = buffer.processKeyEvent(
            RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.backspaceKeyCode),
            translated: nil,
            currentLanguage: .thai,
            correctionMode: .automatic
        )
        #expect(buffer.rawText == "สวัสด")

        let kcU = mapper.keyCode(for: "u", in: .usQwerty)!
        let uTranslated = translator.translate(keyCode: kcU.keyCode, modifiers: [], currentLanguage: .thai)!
        _ = buffer.processKeyEvent(
            RawKeyEvent(kind: .keyDown, keyCode: kcU.keyCode),
            translated: uTranslated,
            currentLanguage: .thai,
            correctionMode: .automatic
        )
        #expect(buffer.rawText == "สวัสดี")
        #expect(buffer.thaiFilter.isExactMatch)

        // Immediate manualConvert after mid-word switch reverts "สวัสดี" -> "l;ylfu"
        let manual = buffer.manualConvert(currentLanguage: .thai)
        #expect(manual == .replace(
            targetLanguage: .english,
            original: "สวัสดี",
            replacement: "l;ylfu",
            trailingText: "",
            backspaceCount: 6,
            atWordBoundary: true
        ))
    }

    @Test("Finding 6 & Reviewer Minors 1-2: Non-blocking CGEventTapHook secure check, serialized start(), and undo secure guard")
    func tapSecureCheckOffloadedAndControllerStartSerialized() async throws {
        // 1. Slow AX secure check (250ms) must NOT block CGEventTapHook.processTapCGEvent!
        let slowChecker = SlowSecureInputChecker(delay: 0.25, isSecure: true)
        let wake = WorkerWakeSignal()
        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: ReplacementRecoveryCoordinator(),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: slowChecker
        )

        let t0 = ContinuousClock.now
        let action = hook.processTapCGEvent(
            type: .keyDown,
            keyCode: 37,
            flags: [],
            isRepeat: false,
            userData: 0
        )
        let tapElapsed1 = ContinuousClock.now - t0
        #expect(action == .passThrough)
        #expect(tapElapsed1 < .milliseconds(100))

        // Cold-cache call on a fresh hook with 250ms AX stall waits at most the 2.5ms micro-budget (never 250ms)
        let slowChecker2 = SlowSecureInputChecker(delay: 0.25, isSecure: false)
        let wake2 = WorkerWakeSignal()
        let hook2 = CGEventTapHook(
            wakeSignal: wake2,
            recoveryCoordinator: ReplacementRecoveryCoordinator(),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: slowChecker2
        )
        let t1 = ContinuousClock.now
        _ = hook2.processTapCGEvent(
            type: .keyDown,
            keyCode: 37,
            flags: [],
            isRepeat: false,
            userData: 0
        )
        let tapElapsed2 = ContinuousClock.now - t1
        #if !DEBUG
        #expect(tapElapsed2 < .milliseconds(15))
        #else
        #expect(tapElapsed2 < .milliseconds(150))
        #endif

        // Background probes update cache without ever blocking the tap thread
        #expect(waitUntil(timeout: .seconds(1)) {
            slowChecker.callCount >= 1 && wake.drainWithoutWaiting().contains(.tapReset)
        })
        #expect(waitUntil(timeout: .seconds(1)) {
            slowChecker2.callCount >= 1
        })

        // Steady-state warm-cache call on hook2 completes without waiting on slowChecker2
        let t2 = ContinuousClock.now
        let warmAction = hook2.processTapCGEvent(
            type: .keyDown,
            keyCode: 38,
            flags: [],
            isRepeat: false,
            userData: 0
        )
        let tapElapsedWarm = ContinuousClock.now - t2
        #expect(warmAction == .passThrough)
        #expect(slowChecker2.callCount == 1)
        #if !DEBUG
        #expect(tapElapsedWarm < .milliseconds(5))
        #else
        #expect(tapElapsedWarm < .milliseconds(50))
        #endif

        // 2. Concurrent KeyPipelineController.start() calls serialize cleanly
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let controller = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: TISInputSourceController(backend: MockMainSyncTISBackend(sources: [kedmanee, us], current: us)),
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try? controller.start()
                }
            }
        }
        #expect(controller.isRunning)
        controller.stop()
        #expect(!controller.isRunning)

        // 3. Reviewer Minor 2: undoLastCorrection() fails closed during secure input
        let secureToggle = MockSecureInputChecker(isSecure: false)
        let undoSpy = SpyTextInjector()
        let undoController = KeyPipelineController(
            injector: undoSpy,
            inputSourceController: MockInputSourceController(initialLanguage: .thai),
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: secureToggle,
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )
        let rec = CorrectionRecord(
            originalRawText: "l;ylfu",
            replacementText: "สวัสดี",
            originalLanguage: .english,
            targetLanguage: .thai
        )
        undoController.undoManager.recordCorrection(rec)
        secureToggle.isSecure = true
        #expect(try undoController.undoLastCorrection() == nil)
        #expect(undoSpy.recordedCalls().isEmpty)
        #expect(undoController.undoManager.peekLastCorrection() == rec)
    }
}

@Suite("M2 Iteration 4 Concurrency Remediation Tests", .serialized)
struct M2Iteration4RemediationTests {
    @Test("Finding 1: 20-thread KeyPipelineController start/stop hammer with Main-Sync backends completes < 500ms without ABBA deadlock")
    func concurrentStartStopHammerWithMainSyncBackendsHasNoDeadlock() async throws {
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let tisBackend = MockMainSyncTISBackend(sources: [kedmanee, us], current: us)
        let workspaceObserver = MockMainSyncWorkspaceObserver(frontmost: "com.apple.TextEdit")
        let carbonBackend = MockMainSyncCarbonHotKeyBackend()

        let controller = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: TISInputSourceController(backend: tisBackend),
            perAppRuleStore: PerAppRuleStore(workspaceObserver: workspaceObserver),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: carbonBackend),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        // Warm up once before measuring the 20-thread concurrency hammer
        try controller.start()
        controller.stop()

        final class RemainingCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int

            init(_ initial: Int) {
                self.value = initial
            }

            func decrement() {
                lock.lock()
                value -= 1
                lock.unlock()
            }

            var isDone: Bool {
                lock.lock()
                defer { lock.unlock() }
                return value <= 0
            }
        }

        let remaining = RemainingCounter(20)
        let elapsed: Duration = await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                let t0 = ContinuousClock.now

                for threadIdx in 0..<20 {
                    let t = Thread {
                        for iter in 0..<5 {
                            if (threadIdx + iter) % 2 == 0 {
                                try? controller.start()
                            } else {
                                controller.stop()
                            }
                        }
                        remaining.decrement()
                    }
                    t.qualityOfService = .userInteractive
                    t.start()
                }

                @Sendable func pumpMain() {
                    controller.stop()
                    try? controller.start()
                    if remaining.isDone || ContinuousClock.now - t0 > .seconds(2) {
                        let total = ContinuousClock.now - t0
                        controller.stop()
                        continuation.resume(returning: total)
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1), execute: pumpMain)
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1), execute: pumpMain)
            }
        }

        #expect(remaining.isDone)
        #if !DEBUG
        #expect(elapsed < .milliseconds(500))
        #else
        #expect(elapsed < .seconds(2))
        #endif
        #expect(!controller.isRunning)
    }

    @Test("Finding 2 (Probe 3E-nilCache-keyEvent): stop() finishes < 50ms when current source is nil or Japanese")
    func nilAndNonThaiEnglishCachedLanguageNeverCallsMainSyncOnWorker() async throws {
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let japanese = TISInputSourceDescriptor(
            sourceID: "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese",
            primaryLanguage: "ja"
        )

        // Subcase A: currentSourceDescriptor() == nil
        let backendNil = MockMainSyncTISBackend(sources: [kedmanee, us], current: nil)
        let tisNil = TISInputSourceController(backend: backendNil)
        let controllerNil = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: tisNil,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        try controllerNil.start()
        let queriesAfterStartNil = backendNil.queryCount()
        controllerNil.wakeSignal.enqueue(.keyEvent(RawKeyEvent(kind: .keyDown, keyCode: 37), sequence: nil))
        try await Task.sleep(for: .milliseconds(15))

        let stopNilDuration: Duration = await MainActor.run {
            let t0 = ContinuousClock.now
            controllerNil.stop()
            return ContinuousClock.now - t0
        }
        #if !DEBUG
        #expect(stopNilDuration < .milliseconds(50))
        #else
        #expect(stopNilDuration < .milliseconds(250))
        #endif
        #expect(backendNil.queryCount() == queriesAfterStartNil)
        #expect(!controllerNil.isRunning)

        // Subcase B: Japanese input source (classifyLanguage == nil)
        let backendJa = MockMainSyncTISBackend(sources: [kedmanee, us, japanese], current: japanese)
        let tisJa = TISInputSourceController(backend: backendJa)
        let controllerJa = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: tisJa,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        try controllerJa.start()
        let queriesAfterStartJa = backendJa.queryCount()
        controllerJa.wakeSignal.enqueue(.keyEvent(RawKeyEvent(kind: .keyDown, keyCode: 37), sequence: nil))
        try await Task.sleep(for: .milliseconds(15))

        let stopJaDuration: Duration = await MainActor.run {
            let t0 = ContinuousClock.now
            controllerJa.stop()
            return ContinuousClock.now - t0
        }
        #if !DEBUG
        #expect(stopJaDuration < .milliseconds(50))
        #else
        #expect(stopJaDuration < .milliseconds(250))
        #endif
        #expect(backendJa.queryCount() == queriesAfterStartJa)
        #expect(!controllerJa.isRunning)
    }

    @Test("Finding 3 (Probe 4A-workerFail cancel1+valid2): cancelled first worker request does not drop or roll back second valid switch")
    func cancelledWorkerRequestDoesNotSuppressOrRollBackSubsequentValidSwitch() async throws {
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let backend = MockMainSyncTISBackend(sources: [kedmanee, us], current: us)
        let tis = TISInputSourceController(backend: backend)

        tis.startObserving()
        defer { tis.stopObserving() }
        #expect(tis.cachedOrCurrentLanguage() == .english)

        let flag1 = CancellationFlag()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread {
                try? tis.selectLanguageFromWorker(.thai, isCancelled: { flag1.isCancelled })
                flag1.cancel()
                try? tis.selectLanguageFromWorker(.thai, isCancelled: { false })
                continuation.resume()
            }.start()
        }

        await drainMainQueue()

        #expect(tis.cachedOrCurrentLanguage() == .thai)
        #expect(backend.selectCallCount() == 1)
    }
}

@Suite("M2 Iteration 5 Remediation Tests", .serialized)
struct M2Iteration5RemediationTests {
    @Test("KeyWorkerThread hammer: 2,000 rapid start() + stopAndWait() iterations complete with maxStop < 50ms")
    func keyWorkerThreadRapidStartStopNeverHits500msTimeout() {
        var maxStop: Duration = .zero

        for _ in 0..<2_000 {
            let signal = WorkerWakeSignal()
            let worker = KeyWorkerThread(wakeSignal: signal) { _ in }
            worker.start()
            let t0 = ContinuousClock.now
            worker.stopAndWait(timeout: .milliseconds(500))
            let elapsed = ContinuousClock.now - t0
            if elapsed > maxStop {
                maxStop = elapsed
            }
            #expect(worker.isStopped)
        }

        #if !DEBUG
        #expect(maxStop < .milliseconds(50))
        #else
        #expect(maxStop < .milliseconds(250))
        #endif
    }

    @Test("External TIS input source change supersedes older queued selectLanguageFromWorker request")
    func externalInputSourceChangeSupersedesQueuedWorkerSwitch() async throws {
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let backend = MockMainSyncTISBackend(sources: [kedmanee, us], current: us)
        let tis = TISInputSourceController(backend: backend)

        tis.startObserving()
        defer { tis.stopObserving() }
        #expect(tis.cachedOrCurrentLanguage() == .english)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread {
                // Queue an async worker switch to Thai on DispatchQueue.main.async
                try? tis.selectLanguageFromWorker(.thai, isCancelled: { false })
                // External user/OS switch back to English arrives before the queued main block runs
                let forwarded = tis.handleObservedInputSourceChange(.english)
                #expect(forwarded == true)
                // Subsequent worker request for English should see English cached/confirmed
                // without allowing the older queued Thai block to execute
                try? tis.selectLanguageFromWorker(.english, isCancelled: { false })
                continuation.resume()
            }.start()
        }

        await drainMainQueue()

        #expect(tis.cachedOrCurrentLanguage() == .english)
        #expect(backend.selectCallCount() == 0)
        #expect(backend.currentSourceDescriptor()?.sourceID == "com.apple.keylayout.US")
    }

    @Test("Worker-held replacement barrier keeps buffering physical keys after synthetic acks until synchronous replay finishes")
    func workerHeldBarrierPreventsOutOfOrderReplay() {
        let clock = TestManualClock()
        let coordinator = ReplacementRecoveryCoordinator(
            timeout: .milliseconds(300),
            clock: { clock.now() }
        )

        #expect(coordinator.tryBeginReplacement(
            expectedSequence: nil,
            expectedAcks: 2,
            targetLanguage: .thai,
            holdUntilWorkerReleases: true
        ))

        let keyC = RawKeyEvent(kind: .keyDown, keyCode: 8)
        let keyD = RawKeyEvent(kind: .keyDown, keyCode: 2)
        let keyH = RawKeyEvent(kind: .keyDown, keyCode: 4)

        // First physical key arrives while replacement is posting
        #expect(coordinator.evaluateTapEvent(keyC).shouldBuffer == true)

        // Both synthetic acks arrive before worker finishes postTextSettleDelay / waitForPendingWorkerSwitch
        #expect(coordinator.acknowledgeSyntheticEvent() == .none)
        #expect(coordinator.acknowledgeSyntheticEvent() == .none)
        #expect(coordinator.isReplacing == true)

        // Second physical key arrives during postTextSettleDelay / TIS settle — MUST still buffer!
        #expect(coordinator.evaluateTapEvent(keyD).shouldBuffer == true)

        // Worker drains buffered events for synchronous replay while barrier remains held
        let initial = coordinator.drainBufferedForWorkerReplay()
        #expect(initial == [keyC, keyD])
        #expect(coordinator.isReplacing == true)

        // Third physical key arrives during reposting — caught by finishWorkerBarrierIfEmpty
        #expect(coordinator.evaluateTapEvent(keyH).shouldBuffer == true)
        #expect(coordinator.finishWorkerBarrierIfEmpty() == [keyH])
        #expect(coordinator.isReplacing == true)

        // Even after >4 consecutive replay batches, barrier stays held until empty (or timeout)
        for _ in 0..<6 {
            #expect(coordinator.evaluateTapEvent(keyH).shouldBuffer == true)
            #expect(coordinator.finishWorkerBarrierIfEmpty() == [keyH])
            #expect(coordinator.isReplacing == true)
        }

        // Once empty, finishWorkerBarrierIfEmpty closes the barrier
        #expect(coordinator.finishWorkerBarrierIfEmpty() == nil)
        #expect(coordinator.isReplacing == false)

        // Timeout fallback closes the barrier while still returning the final buffered batch
        #expect(coordinator.tryBeginReplacement(
            expectedSequence: nil,
            expectedAcks: 1,
            targetLanguage: .thai,
            holdUntilWorkerReleases: true
        ))
        #expect(coordinator.acknowledgeSyntheticEvent() == .none)
        #expect(coordinator.drainBufferedForWorkerReplay() == [])
        #expect(coordinator.evaluateTapEvent(keyC).shouldBuffer == true)
        clock.advance(by: .milliseconds(300))
        #expect(coordinator.finishWorkerBarrierIfEmpty() == [keyC])
        #expect(coordinator.isReplacing == false)
        #expect(coordinator.finishWorkerBarrierIfEmpty() == nil)

        // Fallback when worker finishes before all acks land: releases hold so final ack completes normally
        #expect(coordinator.tryBeginReplacement(
            expectedSequence: nil,
            expectedAcks: 2,
            targetLanguage: .english,
            holdUntilWorkerReleases: true
        ))
        #expect(coordinator.acknowledgeSyntheticEvent() == .none)
        #expect(coordinator.drainBufferedForWorkerReplay() == nil)
        #expect(coordinator.evaluateTapEvent(keyC).shouldBuffer == true)
        #expect(coordinator.acknowledgeSyntheticEvent() == .completed(targetLanguage: .english, bufferedEvents: [keyC]))
        #expect(coordinator.isReplacing == false)
    }

    @Test("drainBufferedForWorkerReplay waits for delayed final synthetic ack without dropping worker barrier prematurely")
    func drainBufferedForWorkerReplayWaitsForDelayedAckWhileHoldingBarrier() async {
        let clock = TestManualClock()
        let coordinator = ReplacementRecoveryCoordinator(
            timeout: .milliseconds(300),
            clock: { clock.now() }
        )
        #expect(coordinator.tryBeginReplacement(
            expectedSequence: nil,
            expectedAcks: 2,
            targetLanguage: .thai,
            holdUntilWorkerReleases: true
        ))

        let keyC = RawKeyEvent(kind: .keyDown, keyCode: 8)
        let keyD = RawKeyEvent(kind: .keyDown, keyCode: 2)
        let keyH = RawKeyEvent(kind: .keyDown, keyCode: 4)

        #expect(coordinator.acknowledgeSyntheticEvent() == .none)
        #expect(coordinator.evaluateTapEvent(keyC).shouldBuffer == true)

        let ackThread = Thread {
            Thread.sleep(forTimeInterval: 0.005)
            let completion = coordinator.acknowledgeSyntheticEvent()
            #expect(completion == .none)
        }
        ackThread.start()

        let drained = coordinator.drainBufferedForWorkerReplay(maxWait: .milliseconds(50))
        #expect(drained == [keyC])
        // Barrier MUST still be held after draining so keys arriving during replay cannot overtake!
        #expect(coordinator.isReplacing == true)
        #expect(coordinator.evaluateTapEvent(keyD).shouldBuffer == true)
        #expect(coordinator.finishWorkerBarrierIfEmpty() == [keyD])
        #expect(coordinator.isReplacing == true)
        #expect(coordinator.evaluateTapEvent(keyH).shouldBuffer == true)
        #expect(coordinator.finishWorkerBarrierIfEmpty() == [keyH])
        #expect(coordinator.finishWorkerBarrierIfEmpty() == nil)
        #expect(coordinator.isReplacing == false)
    }

    @Test("finishWorkerBarrierIfEmpty holds barrier until recoveryReplay ack arrives or new buffered event arrives")
    func finishWorkerBarrierWaitsForReplayAckBeforeClosing() {
        let clock = TestManualClock()
        let coordinator = ReplacementRecoveryCoordinator(
            timeout: .milliseconds(300),
            clock: { clock.now() }
        )
        #expect(coordinator.tryBeginReplacement(
            expectedSequence: nil,
            expectedAcks: 1,
            targetLanguage: .english,
            holdUntilWorkerReleases: true
        ))

        let keyR = RawKeyEvent(kind: .keyDown, keyCode: 15)
        let keySpace = RawKeyEvent(kind: .keyDown, keyCode: 49)

        #expect(coordinator.evaluateTapEvent(keyR).shouldBuffer == true)
        #expect(coordinator.acknowledgeSyntheticEvent() == .none)
        #expect(coordinator.drainBufferedForWorkerReplay(maxWait: .milliseconds(25)) == [keyR])

        coordinator.expectReplayAcks(1)

        // While waiting for keyR's replay ack, keySpace arrives and MUST buffer instead of passing through!
        let arrivalThread = Thread {
            Thread.sleep(forTimeInterval: 0.005)
            #expect(coordinator.evaluateTapEvent(keySpace).shouldBuffer == true)
        }
        arrivalThread.start()

        let trailing = coordinator.finishWorkerBarrierIfEmpty(maxReplayWait: .milliseconds(50))
        #expect(trailing == [keySpace])
        #expect(coordinator.isReplacing == true)

        coordinator.expectReplayAcks(1)
        let ackThread = Thread {
            Thread.sleep(forTimeInterval: 0.005)
            coordinator.acknowledgeReplayEvent()
            coordinator.acknowledgeReplayEvent()
        }
        ackThread.start()

        #expect(coordinator.finishWorkerBarrierIfEmpty(maxReplayWait: .milliseconds(50)) == nil)
        #expect(coordinator.isReplacing == false)

        // Barrier must remain held past 25ms until replay ack arrives (when maxReplayWait is nil / overall timeout)
        #expect(coordinator.tryBeginReplacement(
            expectedSequence: nil,
            expectedAcks: 1,
            targetLanguage: .english,
            holdUntilWorkerReleases: true
        ))
        #expect(coordinator.evaluateTapEvent(keyR).shouldBuffer == true)
        #expect(coordinator.acknowledgeSyntheticEvent() == .none)
        #expect(coordinator.drainBufferedForWorkerReplay(maxWait: .milliseconds(25)) == [keyR])
        coordinator.expectReplayAcks(1)

        let delayedAckThread = Thread {
            Thread.sleep(forTimeInterval: 0.04)
            #expect(coordinator.isReplacing == true)
            #expect(coordinator.evaluateTapEvent(keySpace).shouldBuffer == true)
            coordinator.acknowledgeReplayEvent()
        }
        delayedAckThread.start()

        let delayedTrailing = coordinator.finishWorkerBarrierIfEmpty()
        #expect(delayedTrailing == [keySpace])
        #expect(coordinator.isReplacing == true)
        #expect(coordinator.finishWorkerBarrierIfEmpty() == nil)
        #expect(coordinator.isReplacing == false)
    }

    @Test("Replay reposts control/whitespace/editing keys via physical keyCode rather than Unicode control scalars")
    func replayControlAndEditingKeysUsePhysicalKeyEventsNotUnicode() throws {
        final class ControlScalarTranslator: KeyTranslating, @unchecked Sendable {
            func updateLayoutSnapshot(_ snapshot: KeyboardLayoutSnapshot) {}
            func currentSnapshot() -> KeyboardLayoutSnapshot {
                KeyboardLayoutSnapshot(layoutID: .usQwerty, language: .english)
            }
            func translate(keyCode: UInt16, modifiers: KeyModifiers, currentLanguage: Language) -> TranslatedKey? {
                switch keyCode {
                case KeyClassifier.backspaceKeyCode:
                    return TranslatedKey(rawScalar: "\u{08}", thaiScalar: "\u{08}", englishScalar: "\u{08}")
                case KeyClassifier.returnKeyCode:
                    return TranslatedKey(rawScalar: "\r", thaiScalar: "\r", englishScalar: "\r")
                case KeyClassifier.tabKeyCode:
                    return TranslatedKey(rawScalar: "\t", thaiScalar: "\t", englishScalar: "\t")
                case 123: // Left Arrow
                    return TranslatedKey(rawScalar: "\u{1C}", thaiScalar: "\u{1C}", englishScalar: "\u{1C}")
                case KeyClassifier.spaceKeyCode:
                    return TranslatedKey(rawScalar: " ", thaiScalar: " ", englishScalar: " ")
                case 0: // ANSI A
                    return TranslatedKey(rawScalar: "a", thaiScalar: "ฟ", englishScalar: "a")
                default:
                    return nil
                }
            }
        }

        final class SlowSwitchInputSourceController: InputSourceControlling, @unchecked Sendable {
            func currentLanguage() -> Language? { .english }
            func cachedOrCurrentLanguage() -> Language? { .english }
            func selectLanguage(_ language: Language) throws {}
            func selectLanguageFromWorker(_ language: Language, isCancelled: @escaping @Sendable () -> Bool) throws {}
            func waitForPendingWorkerSwitch(timeout: Duration, isCancelled: @escaping @Sendable () -> Bool) -> Bool {
                false
            }
            func installedRequiredLanguages() -> (thai: Bool, english: Bool) { (true, true) }
        }

        let poster = SpySyntheticEventPoster()
        let injector = TaggedCGEventInjector(poster: poster, clipboard: MockClipboardProvider(), pasteRestoreDelay: .zero)
        let controller = KeyPipelineController(
            injector: injector,
            inputSourceController: SlowSwitchInputSourceController(),
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            translator: ControlScalarTranslator(),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        try controller.start()
        defer { controller.stop() }

        let replayBatch: [RawKeyEvent] = [
            RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.backspaceKeyCode),
            RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.returnKeyCode),
            RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.tabKeyCode),
            RawKeyEvent(kind: .keyDown, keyCode: 123),
            RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode),
            RawKeyEvent(kind: .keyDown, keyCode: 0),
        ]
        controller.wakeSignal.enqueue(.replayEvents(replayBatch, resetBufferFirst: false))

        #expect(waitUntil(timeout: .seconds(1)) {
            poster.postedEvents().count == replayBatch.count * 2
        })

        let posted = poster.postedEvents()
        for expectedKeyCode in [
            KeyClassifier.backspaceKeyCode,
            KeyClassifier.returnKeyCode,
            KeyClassifier.tabKeyCode,
            UInt16(123),
            KeyClassifier.spaceKeyCode,
        ] {
            #expect(posted.contains(.key(
                virtualKey: CGKeyCode(expectedKeyCode),
                keyDown: true,
                flagsRaw: 0,
                userData: SyntheticEventTag.recoveryReplay
            )))
            #expect(posted.contains(.key(
                virtualKey: CGKeyCode(expectedKeyCode),
                keyDown: false,
                flagsRaw: 0,
                userData: SyntheticEventTag.recoveryReplay
            )))
        }
        #expect(posted.contains(.unicode(
            text: "a",
            unitsCount: 1,
            keyDown: true,
            userData: SyntheticEventTag.recoveryReplay
        )))
        #expect(!posted.contains {
            if case let .unicode(text, _, _, _) = $0 {
                return text != "a"
            }
            return false
        })
    }
}
