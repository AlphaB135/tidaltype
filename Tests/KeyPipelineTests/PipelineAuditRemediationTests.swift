import Carbon
import CoreGraphics
import Foundation
import Testing
@testable import KeyPipeline
import LangEngine
import LayoutKit

@Suite("Pipeline Audit Remediation Tests")
struct PipelineAuditRemediationTests {
    private func waitUntil(
        timeout: Duration = .seconds(1),
        _ predicate: () -> Bool
    ) -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !predicate() && ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        return predicate()
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    // MARK: - Finding 1: Stale wakeSignal queue drained on stop() and start()

    @Test("Finding 1: stop() and start() drain stale wakeSignal items so pre-stop events never replay on restart")
    func staleWakeSignalDrainedAcrossStopAndStart() throws {
        let modeChanges = LockedRecorder<CorrectionMode>()
        let controller = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: MockInputSourceController(initialLanguage: .english),
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"]),
            globalCorrectionMode: .automatic
        )
        controller.onModeChanged = { modeChanges.append($0) }

        try controller.start()
        controller.stop()

        // Enqueue stale items while stopped (simulating items left behind across sleep/stop)
        controller.wakeSignal.enqueue(.cycleMode)
        controller.wakeSignal.enqueue(.stop)

        // Restarting must drain stale items rather than cycling mode or killing the new worker
        try controller.start()
        defer { controller.stop() }
        Thread.sleep(forTimeInterval: 0.05)

        #expect(controller.isRunning)
        #expect(controller.globalCorrectionMode == .automatic)
        #expect(modeChanges.all().isEmpty)

        // New worker must still be alive and process fresh work items
        controller.wakeSignal.enqueue(.cycleMode)
        #expect(waitUntil { controller.globalCorrectionMode == .manual })
        #expect(modeChanges.all() == [.manual])

        // stop() itself must drain any queued items left in wakeSignal
        controller.stop()
        #expect(controller.wakeSignal.drainWithoutWaiting().isEmpty)
    }

    // MARK: - Finding 2: CGEventTapHook stop guard, failed re-enablement, isActive, onTapTerminated

    @Test("Finding 2: CGEventTapHook ignores disable events while stopping, handles failed re-enablement, and fires onTapTerminated")
    func eventTapHookStopGuardAndTermination() {
        let wake = WorkerWakeSignal()
        let recovery = ReplacementRecoveryCoordinator()
        let hotkeys = HotkeyRegistry(
            bindings: [.pushToTalk: HotkeyBinding.legacyDefaultPushToTalk],
            carbonBackend: nil
        )
        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: recovery,
            hotkeyRegistry: hotkeys,
            secureInputChecker: MockSecureInputChecker(isSecure: false)
        )

        let recoveredCount = LockedCounter()
        let terminatedCount = LockedCounter()
        hook.onTapDisabledRecovered = { recoveredCount.increment() }
        hook.onTapTerminated = { terminatedCount.increment() }

        // (a) While stopping, .tapDisabledByUserInput must not re-enable, reset, or fire onTapDisabledRecovered
        hook.setStoppingStateForTesting(generation: 1)
        var reenableCalled = false
        var invalidateCalled = false
        let stoppingHandled = hook.handleTapDisabled(
            type: .tapDisabledByUserInput,
            timestampNanos: 1,
            reenablePort: { _ in reenableCalled = true; return true },
            invalidateAndStop: { _, _ in invalidateCalled = true }
        )
        #expect(!stoppingHandled)
        #expect(!reenableCalled)
        #expect(!invalidateCalled)
        #expect(wake.drainWithoutWaiting().isEmpty)
        #expect(recoveredCount.value() == 0)

        // Normal stopping exit must NOT fire onTapTerminated
        hook.completeRunTapThread(generation: 1)
        Thread.sleep(forTimeInterval: 0.03)
        #expect(terminatedCount.value() == 0)

        // (b) Running without a valid machPort must report isActive == false
        hook.setRunningStateForTesting(generation: 2)
        #expect(!hook.isActive)

        // Activate PTT and buffer an event during replacement so failure cleans up both
        _ = hotkeys.processTapEvent(type: .keyDown, keyCode: 49, flags: [.maskAlternate], isARepeat: false)
        #expect(hotkeys.pushToTalkActive)
        recovery.beginReplacement(expectedAcks: 2, targetLanguage: .thai)
        _ = recovery.evaluateTapEvent(RawKeyEvent(kind: .keyDown, keyCode: 0))

        // Failed re-enablement must invalidate/stop, NOT fire onTapDisabledRecovered, and clean up recovery/PTT
        let failedReenable = hook.handleTapDisabled(
            type: .tapDisabledByTimeout,
            timestampNanos: 2,
            reenablePort: { _ in false },
            invalidateAndStop: { _, _ in invalidateCalled = true }
        )
        #expect(!failedReenable)
        #expect(invalidateCalled)
        #expect(!hotkeys.pushToTalkActive)
        let queued = wake.drainWithoutWaiting()
        #expect(queued.contains(.tapReset))
        #expect(queued.contains {
            if case let .replayEvents(events, resetBufferFirst) = $0 {
                return resetBufferFirst && events.count == 1
            }
            return false
        })

        // Unexpected run-loop exit while .running must fire onTapTerminated (and never onTapDisabledRecovered)
        hook.completeRunTapThread(generation: 2)
        #expect(waitUntil { terminatedCount.value() == 1 })
        #expect(recoveredCount.value() == 0)

        // (c) Successful re-enablement while running fires onTapDisabledRecovered without invalidating
        hook.setRunningStateForTesting(generation: 3)
        invalidateCalled = false
        let succeededReenable = hook.handleTapDisabled(
            type: .tapDisabledByTimeout,
            timestampNanos: 3,
            reenablePort: { _ in true },
            invalidateAndStop: { _, _ in invalidateCalled = true }
        )
        #expect(succeededReenable)
        #expect(!invalidateCalled)
        #expect(waitUntil { recoveredCount.value() == 1 })
        _ = wake.drainWithoutWaiting()
        hook.setStoppingStateForTesting(generation: 3)
        hook.completeRunTapThread(generation: 3)
    }

    // MARK: - Finding 3: Non-modifier PTT watchdog + suppressedModifierUntilRelease recovery

    @Test("Finding 3: Non-modifier PTT watchdog ends stuck session and suppressedModifierUntilRelease clears on missed flagsChanged")
    func pttWatchdogAndSuppressedModifierRecovery() {
        let keyState = MockModifierKeyStateChecker()
        let events = LockedRecorder<String>()

        // (a) Non-modifier PTT (Option+Space) recovers automatically when .keyUp is missed
        keyState.setPressed(49, isPressed: true)
        let nonModRegistry = HotkeyRegistry(
            bindings: [.pushToTalk: HotkeyBinding.legacyDefaultPushToTalk],
            carbonBackend: nil,
            modifierKeyStateChecker: keyState
        )
        nonModRegistry.onPushToTalkDown = { events.append("down") }
        nonModRegistry.onPushToTalkUp = { events.append("up") }

        #expect(nonModRegistry.processTapEvent(type: .keyDown, keyCode: 49, flags: [.maskAlternate], isARepeat: false) == .consume)
        #expect(nonModRegistry.pushToTalkActive)
        #expect(waitUntil { events.all() == ["down"] })

        // Simulate key released while Secure Input / Spotlight swallows .keyUp
        keyState.setPressed(49, isPressed: false)
        #expect(waitUntil(timeout: .seconds(1)) { !nonModRegistry.pushToTalkActive && events.all() == ["down", "up"] })

        // (b) Modifier-only PTT clears suppressedModifierUntilRelease when .flagsChanged release is missed
        let modEvents = LockedRecorder<String>()
        keyState.setPressed(61, isPressed: false)
        keyState.setPressed(58, isPressed: false)
        let modRegistry = HotkeyRegistry(
            bindings: [.pushToTalk: HotkeyBinding.defaultPushToTalk],
            carbonBackend: nil,
            modifierKeyStateChecker: keyState,
            modifierHoldThreshold: .milliseconds(40)
        )
        modRegistry.onPushToTalkDown = { modEvents.append("down") }
        modRegistry.onPushToTalkUp = { modEvents.append("up") }

        // User Option-clicks menu bar: pending hold cancelled while Option held -> suppressedModifierUntilRelease = true
        keyState.setPressed(61, isPressed: true)
        _ = modRegistry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        modRegistry.reconcileActivePushToTalkState(cancelPendingIfAny: true)

        // User releases Right Option while menu swallows .flagsChanged
        keyState.setPressed(61, isPressed: false)
        // Reconcile (or watchdog tick) clears suppressedModifierUntilRelease
        modRegistry.reconcileActivePushToTalkState()

        // Next Right Option hold must activate PTT cleanly instead of being silently eaten
        keyState.setPressed(61, isPressed: true)
        _ = modRegistry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        #expect(waitUntil(timeout: .seconds(1)) { modRegistry.pushToTalkActive && modEvents.all() == ["down"] })
        keyState.setPressed(61, isPressed: false)
        _ = modRegistry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false)
        #expect(waitUntil { !modRegistry.pushToTalkActive && modEvents.all() == ["down", "up"] })
    }

    // MARK: - Finding 4: Clean Auto-Learn in <word><Space><Shift+Delete><next word>

    @Test("Finding 4: Clean Auto-Learn promotes custom word in <word><Space><Shift+Delete><next word> workflow")
    func autoLearnPromotesAfterTrailingSpaceManualConvertAndNextWord() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let thDict = try UserDictionary(fileURL: tmpDir.appendingPathComponent("user_th.txt"))
        let enDict = try UserDictionary(fileURL: tmpDir.appendingPathComponent("user_en.txt"))
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let thFilter = TrieFilter(words: ["สวัสดี"])
        let enFilter = TrieFilter(words: ["hello"])
        let tis = MockInputSourceController(initialLanguage: .thai)
        let mapper = LayoutMapper()
        let dictChanges = LockedCounter()

        let controller = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: tis,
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
            thaiFilter: thFilter,
            englishFilter: enFilter,
            thaiUserDictionary: thDict,
            englishUserDictionary: enDict
        )
        controller.onUserDictionariesChanged = { dictChanges.increment() }

        func typeText(_ text: String) throws {
            let lang = tis.currentLanguage() ?? .english
            let layout: KeyboardLayoutID = (lang == .thai) ? .thaiKedmanee : .usQwerty
            for scalar in text.unicodeScalars {
                if scalar == " " {
                    _ = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)
                    )
                } else {
                    let kc = mapper.keyCode(for: scalar, in: layout)!
                    _ = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: kc.isShifted ? [.shift] : [])
                    )
                }
            }
        }

        let wrongZorba = mapper.translateString("zorba", from: .usQwerty, to: .thaiKedmanee)

        // 1st occurrence: <word><Space><Shift+Delete><next word>
        try tis.selectLanguage(.thai)
        try typeText(wrongZorba + " ")
        _ = try controller.manualConvert()
        #expect(controller.wordBuffer.lastSwitchableWord?.trailingSpaceCount == 1)
        #expect(controller.autoLearnManager.pendingCandidate?.word == "zorba")
        try typeText("h")
        #expect(controller.autoLearnManager.confirmationCount(for: "zorba", language: .english) == 1)
        #expect(!enDict.contains("zorba"))

        // Clear buffer with space, then 2nd occurrence promotes to UserDictionary + TrieFilter
        try typeText(" ")
        try tis.selectLanguage(.thai)
        try typeText(wrongZorba + " ")
        _ = try controller.manualConvert()
        try typeText("w")
        #expect(enDict.contains("zorba"))
        #expect(enFilter.containsExactSingleWord("zorba"))
        #expect(dictChanges.value() >= 1)

        // Editing immediately WITHOUT a trailing space must still discard (never learn partial word)
        let wrongPluto = mapper.translateString("pluto", from: .usQwerty, to: .thaiKedmanee)
        try typeText(" ")
        try tis.selectLanguage(.thai)
        try typeText(wrongPluto)
        _ = try controller.manualConvert()
        #expect(controller.wordBuffer.lastSwitchableWord?.trailingSpaceCount == 0)
        try typeText("s")
        #expect(controller.autoLearnManager.confirmationCount(for: "pluto", language: .english) == 0)
        #expect(!enDict.contains("pluto"))
    }

    // MARK: - Finding 5: TISInputSourceController stale cachedSources recovery

    @Test("Finding 5: TISInputSourceController refreshes stale cachedSources when layouts are added or swapped")
    func tisStaleCachedSourcesRecovery() async throws {
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let pattachote = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai-PattaChote", primaryLanguage: "th")

        // (a) Start observing with only US enabled -> add Thai later -> worker switch succeeds without throwing
        let backend = DynamicTISBackend(sources: [us], current: us)
        let tis = TISInputSourceController(backend: backend)
        tis.startObserving()
        defer { tis.stopObserving() }
        #expect(tis.installedRequiredLanguages() == (thai: false, english: true))

        // User adds Thai in System Settings
        backend.setSources([us, kedmanee])
        let workerSwitch1 = Task.detached {
            try tis.selectLanguageFromWorker(.thai, isCancelled: { false })
        }
        try await workerSwitch1.value
        await drainMainQueue()
        #expect(tis.cachedOrCurrentLanguage() == .thai)
        #expect(backend.currentDescriptor()?.sourceID == "com.apple.keylayout.Thai")

        // (b) Swap Thai Kedmanee -> Thai Pattachote while cachedSources still holds Kedmanee
        try tis.selectLanguage(.english)
        backend.setSources([us, pattachote])
        backend.setFailingSourceIDs(["com.apple.keylayout.Thai"])

        let workerSwitch2 = Task.detached {
            try tis.selectLanguageFromWorker(.thai, isCancelled: { false })
        }
        try await workerSwitch2.value
        await drainMainQueue()
        #expect(tis.cachedOrCurrentLanguage() == .thai)
        #expect(backend.currentDescriptor()?.sourceID == "com.apple.keylayout.Thai-PattaChote")
    }

    // MARK: - Finding 6: Pattachote & Dvorak layouts across opposite language

    @Test("Finding 6: Tracks Thai Pattachote and English Dvorak independently across opposite-language conversions")
    func pattachoteAndDvorakTracking() throws {
        let mapper = LayoutMapper()
        let dvorak = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Dvorak", primaryLanguage: "en")
        let pattachote = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai-PattaChote", primaryLanguage: "th")

        // (a) TIS seeds both Dvorak and Pattachote from enabled sources even when starting on Dvorak
        let backend = DynamicTISBackend(sources: [dvorak, pattachote], current: dvorak)
        let tis = TISInputSourceController(backend: backend)
        let translator = UCKeyTranslator()
        let spy = SpyTextInjector()

        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: tis,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            translator: translator,
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )
        try controller.start()
        defer { controller.stop() }

        #expect(translator.preferredLayouts() == (thai: .thaiPattachote, english: .dvorak))

        // Typing "สวัสดี" physically on Pattachote while macOS is on Dvorak must map to "สวัสดี"
        for scalar in "สวัสดี".unicodeScalars {
            let patKey = mapper.keyCode(for: scalar, in: .thaiPattachote)!
            let mods: KeyModifiers = patKey.isShifted ? [.shift] : []
            let translated = translator.translate(keyCode: patKey.keyCode, modifiers: mods, currentLanguage: .english)
            #expect(translated?.thaiScalar == scalar)
            _ = try controller.processSimulatedKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: patKey.keyCode, modifiers: mods)
            )
        }
        #expect(spy.recordedCalls().contains {
            if case let .replaceWord(_, text) = $0 { return text == "สวัสดี" }
            return false
        })

        // Switching to Thai Pattachote must preserve Dvorak as preferred English layout
        translator.updateLayoutSnapshot(KeyboardLayoutSnapshot(layoutID: .thaiPattachote, language: .thai))
        #expect(translator.preferredLayouts() == (thai: .thaiPattachote, english: .dvorak))
        for scalar in "hello".unicodeScalars {
            let dvKey = mapper.keyCode(for: scalar, in: .dvorak)!
            let translated = translator.translate(keyCode: dvKey.keyCode, modifiers: dvKey.isShifted ? [.shift] : [], currentLanguage: .thai)
            #expect(translated?.englishScalar == scalar)
        }

        // SelectionConverter.convertText respects explicit Pattachote + Dvorak layouts
        let wrongOnDvorak = mapper.translateString("สวัสดี", from: .thaiPattachote, to: .dvorak)
        let conv = SelectionConverter.convertText(
            wrongOnDvorak,
            currentLanguage: .english,
            thaiLayout: .thaiPattachote,
            englishLayout: .dvorak
        )
        #expect(conv.converted == "สวัสดี")
        #expect(conv.targetLanguage == .thai)
    }

    // MARK: - Finding 7: AX direct range replacement in performManualConvert records Undo, onCorrectionApplied, and switchable word

    @Test("Finding 7: performManualConvert via AX direct range replacement records Undo, notifies onCorrectionApplied, and restores switchable word")
    func manualConvertAXDirectReplacementRecordsUndoAndSwitchableWord() throws {
        let axClient = MockWordBeforeCaretAXSelector(fullText: "l;ylfu ")
        let workspace = MockWorkspaceObserver(frontmost: "com.apple.TextEdit")
        let ruleStore = PerAppRuleStore(workspaceObserver: workspace)
        ruleStore.startObserving()
        defer { ruleStore.stopObserving() }
        let spy = SpyTextInjector()
        let tis = MockInputSourceController(initialLanguage: .english)
        let appliedRecords = LockedRecorder<CorrectionRecord>()

        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: tis,
            perAppRuleStore: ruleStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: axClient,
                pasteboard: MockPasteboardAccessor(),
                secureInputChecker: MockSecureInputChecker(isSecure: false),
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )
        controller.onCorrectionApplied = { appliedRecords.append($0) }

        // Empty WordBuffer -> Path 4 AX direct range replacement on TextEdit
        let result = try controller.manualConvert()
        #expect(result?.original == "l;ylfu")
        #expect(result?.converted == "สวัสดี")
        #expect(result?.targetLanguage == .thai)
        #expect(axClient.currentText() == "สวัสดี ")
        #expect(spy.recordedCalls().isEmpty)

        // Undo record + onCorrectionApplied + restoreSwitchableWord (with trailingSpaceCount == 1) must all be populated
        let records = appliedRecords.all()
        #expect(records.count == 1)
        #expect(records.first?.originalRawText == "l;ylfu")
        #expect(records.first?.replacementText == "สวัสดี")
        #expect(records.first?.trailingText == " ")
        #expect(controller.undoManager.peekLastCorrection()?.replacementText == "สวัสดี")
        #expect(controller.wordBuffer.lastSwitchableWord?.trailingSpaceCount == 1)
        #expect(controller.wordBuffer.lastSwitchableWord?.rawText == "สวัสดี")

        // Ctrl+Opt+Z Undo must cleanly revert the AX direct conversion
        let undone = try controller.undoLastCorrection()
        #expect(undone?.originalRawText == "l;ylfu")
        #expect(axClient.currentText() == "l;ylfu ")
        #expect(tis.currentLanguage() == .english)
    }

    // MARK: - Finding 8: Bounded WordBuffer scalar cap

    @Test("Finding 8: WordBuffer caps accumulation past maxBufferScalars and recovers cleanly on Space")
    func wordBufferEnforcesMaxScalarCap() {
        let thaiFilter = TrieFilter(words: ["สวัสดี", "กข"])
        let englishFilter = TrieFilter(words: ["hello"])
        let buffer = WordBuffer(
            thaiFilter: thaiFilter,
            englishFilter: englishFilter,
            maxBufferScalars: 128
        )

        // Feed 260 continuous Thai scalars without spaces
        for i in 0..<260 {
            let scalar: Unicode.Scalar = (i % 2 == 0) ? "ก" : "ข"
            let enScalar: Unicode.Scalar = (i % 2 == 0) ? "d" : "-"
            let out = buffer.processKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: 2),
                translated: TranslatedKey(rawScalar: scalar, thaiScalar: scalar, englishScalar: enScalar),
                currentLanguage: .thai,
                correctionMode: .automatic
            )
            #expect(out == .none)
            #expect(buffer.scalarCount <= 128)
        }

        #expect(buffer.isOverflowed)
        #expect(buffer.scalarCount == 0)

        // Backspace and manualConvert while overflowed must be O(1) no-ops (never emit 260 backspaces)
        #expect(buffer.processKeyEvent(
            RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.backspaceKeyCode),
            translated: nil,
            currentLanguage: .thai,
            correctionMode: .automatic
        ) == .none)
        #expect(buffer.manualConvert(currentLanguage: .thai) == .none)

        // Space resets overflow state so the next word converts normally
        #expect(buffer.processKeyEvent(
            RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode),
            translated: TranslatedKey(rawScalar: " ", thaiScalar: " ", englishScalar: " "),
            currentLanguage: .thai,
            correctionMode: .automatic
        ) == .none)
        #expect(!buffer.isOverflowed)

        let mapper = LayoutMapper()
        var triggered: WordBufferOutcome = .none
        for scalar in "l;ylfu".unicodeScalars {
            let thScalar = mapper.map(scalar, from: .usQwerty, to: .thaiKedmanee)!
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            let out = buffer.processKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode),
                translated: TranslatedKey(rawScalar: scalar, thaiScalar: thScalar, englishScalar: scalar),
                currentLanguage: .english,
                correctionMode: .automatic
            )
            if out != .none { triggered = out }
        }
        if case let .replace(target, _, replacement, _, _, _) = triggered {
            #expect(target == .thai)
            #expect(replacement == "สวัสดี")
        } else {
            Issue.record("Expected normal word conversion after Space cleared overflow")
        }
    }

    // MARK: - Finding 9: CorrectionUndoManager TIS ordering & abandoned buffered event replay

    @Test("Finding 9: CorrectionUndoManager switches TIS after posting backspaces/text and replays buffered events on error")
    func undoOrdersTISAfterTextAndReplaysAbandonedBufferedEvents() throws {
        // (a) Verify TaggedCGEventInjector posts backspaces + restore text BEFORE TIS switch
        let timeline = LockedRecorder<String>()
        let orderingPoster = TimelineEventPoster(timeline: timeline)
        let orderingTIS = TimelineInputSourceController(timeline: timeline, initial: .thai)
        let taggedInjector = TaggedCGEventInjector(
            poster: orderingPoster,
            clipboard: MockClipboardProvider(),
            pasteRestoreDelay: .zero,
            preBackspaceSettleDelay: .zero,
            keyHoldDelay: .zero,
            interBackspaceDelay: .zero,
            postBackspaceSettleDelay: .zero,
            postTextSettleDelay: .zero
        )
        let undo = CorrectionUndoManager()
        undo.recordCorrection(CorrectionRecord(
            originalRawText: "l;ylfu",
            replacementText: "สวัสดี",
            originalLanguage: .english,
            targetLanguage: .thai
        ))
        let undone = try undo.undoLastCorrection(
            injector: taggedInjector,
            inputSourceController: orderingTIS
        )
        #expect(undone?.originalRawText == "l;ylfu")

        let seq = timeline.all()
        let lastDeleteIdx = seq.lastIndex(of: "keyDown:51")
        let textIdx = seq.firstIndex(of: "unicode:l;ylfu")
        let tisIdx = seq.firstIndex(of: "tis:english")
        #expect(lastDeleteIdx != nil)
        #expect(textIdx != nil)
        #expect(tisIdx != nil)
        if let d = lastDeleteIdx, let t = textIdx, let s = tisIdx {
            #expect(d < t)
            #expect(t < s)
        }

        // (b) On error during undo with active recoveryCoordinator, buffered physical keys are delivered to replay handler
        let failingPoster = FailingOnSecondEventPoster()
        let failingInjector = TaggedCGEventInjector(
            poster: failingPoster,
            clipboard: MockClipboardProvider(),
            pasteRestoreDelay: .zero,
            preBackspaceSettleDelay: .zero,
            keyHoldDelay: .zero,
            interBackspaceDelay: .zero,
            postBackspaceSettleDelay: .zero,
            postTextSettleDelay: .zero
        )
        let recovery = ReplacementRecoveryCoordinator()
        let bufferedKey = RawKeyEvent(kind: .keyDown, keyCode: 0)
        failingPoster.onFirstPost = {
            _ = recovery.evaluateTapEvent(bufferedKey)
        }

        let replayed = LockedRecorder<RawKeyEvent>()
        let undo2 = CorrectionUndoManager()
        undo2.recordCorrection(CorrectionRecord(
            originalRawText: "l;ylfu",
            replacementText: "สวัสดี",
            originalLanguage: .english,
            targetLanguage: .thai
        ))
        #expect(throws: MockTestError.self) {
            try undo2.undoLastCorrection(
                injector: failingInjector,
                inputSourceController: nil,
                recoveryCoordinator: recovery,
                onAbandonedBufferedEvents: { events in
                    for ev in events { replayed.append(ev) }
                }
            )
        }
        #expect(replayed.all() == [bufferedKey])
        #expect(!recovery.isReplacing)
    }

    // MARK: - Finding 10: SystemTISBackend double-stop guard & TaggedCGEventInjector.pasteText defer restore

    @Test("Finding 10: pasteText restores clipboard via defer on throw and SystemTISBackend double-stop is idempotent")
    func pasteTextDeferRestoreAndSystemTISDoubleStop() {
        // (a) pasteText restores clipboard even if posting Cmd+V throws
        let clipboard = MockClipboardProvider(initialString: "precious-user-clipboard")
        let throwingPoster = AlwaysThrowingEventPoster()
        let injector = TaggedCGEventInjector(
            poster: throwingPoster,
            clipboard: clipboard,
            pasteRestoreDelay: .zero
        )
        #expect(throws: MockTestError.self) {
            try injector.pasteText("temporary-payload")
        }
        #expect(clipboard.currentString() == "precious-user-clipboard")

        // (b) SystemTISBackend.stopObservingSourceChanges called twice on same token must not crash or over-release
        let backend = SystemTISBackend()
        if let token = backend.startObservingSourceChanges({}) {
            backend.stopObservingSourceChanges(token)
            backend.stopObservingSourceChanges(token)
        }
    }

    // MARK: - Brief #7-9: KeyPipelineController.onExternalLanguageChange forwarding

    @Test("Brief #7-9: KeyPipelineController forwards external TIS language changes via onExternalLanguageChange")
    func controllerForwardsExternalLanguageChanges() throws {
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let thai = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let jp = TISInputSourceDescriptor(sourceID: "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese", primaryLanguage: "ja")

        let backend = MockTISSystemBackend(sources: [us, thai], current: us)
        let clock = TestManualClock()
        let tis = TISInputSourceController(
            backend: backend,
            selfNotificationWindow: .milliseconds(400),
            clock: { clock.now() }
        )

        let controller = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: tis,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"])
        )

        let observed = LockedRecorder<Language>()
        controller.onExternalLanguageChange = { observed.append($0) }

        try controller.start()
        defer { controller.stop() }

        // External switch to Thai -> forwarded
        backend.triggerSourceChangeNotification(newCurrent: thai)
        #expect(observed.all() == [.thai])

        // External switch to Japanese (nil Language) -> not forwarded
        backend.triggerSourceChangeNotification(newCurrent: jp)
        #expect(observed.all() == [.thai])

        // External switch to English -> forwarded
        backend.triggerSourceChangeNotification(newCurrent: us)
        #expect(observed.all() == [.thai, .english])

        // Self-triggered switch within window -> suppressed, NOT forwarded as external
        try tis.selectLanguage(.thai)
        backend.triggerSourceChangeNotification(newCurrent: thai)
        #expect(observed.all() == [.thai, .english])
    }

    // MARK: - BAN-83: Thai laugh pattern ถ{3,} -> 5{3,} keeping Thai layout

    @Test("BAN-83: Typing ถถถถ converts live mid-word to 5555 without Space or TIS switch, works attached to Thai words, and Shift+Delete / Undo stay on Thai")
    func thaiLaughReplacesWithoutSwitchingLayoutAndTogglesInPlace() throws {
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let thai = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let backend = MockTISSystemBackend(sources: [us, thai], current: thai)
        let tis = TISInputSourceController(backend: backend)
        let spyInjector = SpyTextInjector()

        let controller = KeyPipelineController(
            injector: spyInjector,
            inputSourceController: tis,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี", "จริง", "รถ", "รถถัง"]),
            englishFilter: TrieFilter(words: ["hello", "gpt555"]),
            globalCorrectionMode: .automatic
        )

        try controller.start()
        defer { controller.stop() }
        let baselineSelections = backend.selectedIDs.count

        // KeyCode 23 is ANSI '5' -> 'ถ' on Thai Kedmanee
        let key5 = RawKeyEvent(kind: .keyDown, keyCode: 23, modifiers: [], timestampNanos: 1)
        // Keys 1 & 2 stay 'ถถ' (could still be a Thai word like รถถัง)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        // Key 3 immediately replaces 'ถถถ' -> '555' mid-word without Space and without switching TIS off Thai
        #expect(
            try controller.processSimulatedKeyEvent(key5) == .replace(
                targetLanguage: .thai,
                original: "ถถถ",
                replacement: "555",
                trailingText: "",
                backspaceCount: 3,
                atWordBoundary: false
            )
        )
        // Key 4 immediately replaces 'ถ' -> '5' (full run = 5555) staying on Thai
        #expect(
            try controller.processSimulatedKeyEvent(key5) == .replace(
                targetLanguage: .thai,
                original: "ถ",
                replacement: "5",
                trailingText: "",
                backspaceCount: 1,
                atWordBoundary: false
            )
        )
        #expect(backend.selectedIDs.count == baselineSelections)
        #expect(tis.cachedOrCurrentLanguage() == .thai)
        #expect(
            spyInjector.recordedCalls() == [
                .replaceWord(backspaceCount: 3, text: "555"),
                .replaceWord(backspaceCount: 1, text: "5"),
            ]
        )

        // Pressing Space after live 5555 exits laugh run without re-replacing, preserving trailingSpaceCount=1
        let space = RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode, modifiers: [], timestampNanos: 2)
        #expect(try controller.processSimulatedKeyEvent(space) == .none)
        #expect(controller.wordBuffer.isInThaiLaughRun == false)
        #expect(backend.selectedIDs.count == baselineSelections)

        // Shift+Delete toggles full 5555 back to ถถถถ while staying on Thai
        let toggleBack = try controller.manualConvert()
        #expect(toggleBack?.original == "5555")
        #expect(toggleBack?.converted == "ถถถถ")
        #expect(toggleBack?.targetLanguage == .thai)
        #expect(backend.selectedIDs.count == baselineSelections)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        // Second Shift+Delete toggles ถถถถ back to 5555 while staying on Thai
        let toggleForward = try controller.manualConvert()
        #expect(toggleForward?.original == "ถถถถ")
        #expect(toggleForward?.converted == "5555")
        #expect(toggleForward?.targetLanguage == .thai)
        #expect(backend.selectedIDs.count == baselineSelections)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        // Undo reverts full 5555 back to ถถถถ without switching off Thai
        let undone = try controller.undoLastCorrection()
        #expect(undone?.originalRawText == "ถถถถ")
        #expect(undone?.replacementText == "5555")
        #expect(backend.selectedIDs.count == baselineSelections)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        // Attached directly after a Thai word without Space (e.g. "กหถถถถ") converts trailing ถถถ -> 555 then ถ -> 5 live!
        let keyD = RawKeyEvent(kind: .keyDown, keyCode: 2, modifiers: [], timestampNanos: 3) // 'ก'
        let keyF = RawKeyEvent(kind: .keyDown, keyCode: 3, modifiers: [], timestampNanos: 4) // 'ด'
        #expect(try controller.processSimulatedKeyEvent(keyD) == .none)
        #expect(try controller.processSimulatedKeyEvent(keyF) == .none)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        #expect(
            try controller.processSimulatedKeyEvent(key5) == .replace(
                targetLanguage: .thai,
                original: "ถถถ",
                replacement: "555",
                trailingText: "",
                backspaceCount: 3,
                atWordBoundary: false
            )
        )
        #expect(
            try controller.processSimulatedKeyEvent(key5) == .replace(
                targetLanguage: .thai,
                original: "ถ",
                replacement: "5",
                trailingText: "",
                backspaceCount: 1,
                atWordBoundary: false
            )
        )
        // Undo immediately after live continuation restores full "ถถถถ" in one shot!
        let liveUndone = try controller.undoLastCorrection()
        #expect(liveUndone?.originalRawText == "ถถถถ")
        #expect(liveUndone?.replacementText == "5555")
        #expect(backend.selectedIDs.count == baselineSelections)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        // Delimited laugh "(ถถถถ)" converts live before Space/Enter and ')' exits laugh run cleanly
        let openParen = RawKeyEvent(kind: .keyDown, keyCode: 6, modifiers: [.shift], timestampNanos: 5)
        let closeParen = RawKeyEvent(kind: .keyDown, keyCode: 7, modifiers: [.shift], timestampNanos: 6)
        #expect(try controller.processSimulatedKeyEvent(openParen) == .none)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        #expect(
            try controller.processSimulatedKeyEvent(key5) == .replace(
                targetLanguage: .thai,
                original: "ถถถ",
                replacement: "555",
                trailingText: "",
                backspaceCount: 3,
                atWordBoundary: false
            )
        )
        #expect(
            try controller.processSimulatedKeyEvent(key5) == .replace(
                targetLanguage: .thai,
                original: "ถ",
                replacement: "5",
                trailingText: "",
                backspaceCount: 1,
                atWordBoundary: false
            )
        )
        #expect(try controller.processSimulatedKeyEvent(closeParen) == .none)
        #expect(controller.wordBuffer.isInThaiLaughRun == false)
        #expect(backend.selectedIDs.count == baselineSelections)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        // Backspace during active laugh run exits laugh run so a subsequent single 'ถ' stays 'ถ'
        #expect(try controller.processSimulatedKeyEvent(space) == .none)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        #expect(
            try controller.processSimulatedKeyEvent(key5) == .replace(
                targetLanguage: .thai,
                original: "ถถถ",
                replacement: "555",
                trailingText: "",
                backspaceCount: 3,
                atWordBoundary: false
            )
        )
        #expect(controller.wordBuffer.isInThaiLaughRun == true)
        let bs = RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.backspaceKeyCode, modifiers: [], timestampNanos: 7)
        #expect(try controller.processSimulatedKeyEvent(bs) == .none)
        #expect(controller.wordBuffer.isInThaiLaughRun == false)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none)

        // Thai word ending in 'ถ' ("รถ") + laugh "ถถถถ" must NOT eat the 'ถ' of "รถ" -> "รถ5555"
        #expect(try controller.processSimulatedKeyEvent(space) == .none)
        let keyI = RawKeyEvent(kind: .keyDown, keyCode: 34, modifiers: [], timestampNanos: 8) // 'ร'
        #expect(try controller.processSimulatedKeyEvent(keyI) == .none) // ร
        #expect(try controller.processSimulatedKeyEvent(key5) == .none) // รถ (exact Thai word len 2)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none) // รถถ
        #expect(try controller.processSimulatedKeyEvent(key5) == .none) // รถถถ (must NOT eat รถ's ถ!)
        #expect(
            try controller.processSimulatedKeyEvent(key5) == .replace(
                targetLanguage: .thai,
                original: "ถถถ",
                replacement: "555",
                trailingText: "",
                backspaceCount: 3,
                atWordBoundary: false
            )
        ) // รถ555
        #expect(
            try controller.processSimulatedKeyEvent(key5) == .replace(
                targetLanguage: .thai,
                original: "ถ",
                replacement: "5",
                trailingText: "",
                backspaceCount: 1,
                atWordBoundary: false
            )
        ) // รถ5555
        #expect(backend.selectedIDs.count == baselineSelections)

        // Learned alphanumeric English word ending in "555" ("gpt555" mistyped as "เยะถถถ") converts to "gpt555" on .english
        #expect(try controller.processSimulatedKeyEvent(space) == .none)
        let keyG = RawKeyEvent(kind: .keyDown, keyCode: 5, modifiers: [], timestampNanos: 9)   // 'เ' / 'g'
        let keyP = RawKeyEvent(kind: .keyDown, keyCode: 35, modifiers: [], timestampNanos: 10) // 'ย' / 'p'
        let keyT = RawKeyEvent(kind: .keyDown, keyCode: 17, modifiers: [], timestampNanos: 11) // 'ะ' / 't'
        #expect(try controller.processSimulatedKeyEvent(keyG) == .none)
        #expect(try controller.processSimulatedKeyEvent(keyP) == .none)
        #expect(try controller.processSimulatedKeyEvent(keyT) == .none)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        #expect(
            try controller.processSimulatedKeyEvent(key5) == .replace(
                targetLanguage: .english,
                original: "เยะถถถ",
                replacement: "gpt555",
                trailingText: "",
                backspaceCount: 6,
                atWordBoundary: false
            )
        )
        #expect(tis.cachedOrCurrentLanguage() == .english)
    }

    @Test("BAN-83: Manual mode post-Space and empty-buffer AX Shift+Delete on ถถถถ stay on Thai and toggle cleanly")
    func thaiLaughManualModeAndAXFallbackStayOnThai() throws {
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let thai = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let backend = MockTISSystemBackend(sources: [us, thai], current: thai)
        let tis = TISInputSourceController(backend: backend)
        let spyInjector = SpyTextInjector()
        let axClient = MockWordBeforeCaretAXSelector(fullText: "ถถถถ ")

        let controller = KeyPipelineController(
            injector: spyInjector,
            inputSourceController: tis,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver(frontmost: "com.apple.TextEdit")),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: axClient,
                pasteboard: MockPasteboardAccessor(),
                secureInputChecker: MockSecureInputChecker(isSecure: false),
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"]),
            globalCorrectionMode: .manual
        )
        try controller.start()
        defer { controller.stop() }
        let baselineSelections = backend.selectedIDs.count

        // 1. Empty-buffer AX word-before-caret Shift+Delete on "ถถถถ " converts to "5555 " staying on Thai
        let axConverted = try controller.manualConvert()
        #expect(axConverted?.original == "ถถถถ")
        #expect(axConverted?.converted == "5555")
        #expect(axConverted?.targetLanguage == .thai)
        #expect(axClient.currentText() == "5555 ")
        #expect(backend.selectedIDs.count == baselineSelections)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        // Second Shift+Delete toggles AX-converted "5555" back to "ถถถถ" staying on Thai
        let axToggledBack = try controller.manualConvert()
        #expect(axToggledBack?.original == "5555")
        #expect(axToggledBack?.converted == "ถถถถ")
        #expect(axToggledBack?.targetLanguage == .thai)
        #expect(backend.selectedIDs.count == baselineSelections)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        // 2. Manual mode: typing "ถถถถ" + Space does not auto-convert, then post-Space Shift+Delete converts staying Thai
        let key5 = RawKeyEvent(kind: .keyDown, keyCode: 23, modifiers: [], timestampNanos: 1)
        for _ in 0..<4 {
            #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        }
        let space = RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode, modifiers: [], timestampNanos: 2)
        #expect(try controller.processSimulatedKeyEvent(space) == .none)

        let manualPostSpace = try controller.manualConvert()
        #expect(manualPostSpace?.original == "ถถถถ")
        #expect(manualPostSpace?.converted == "5555")
        #expect(manualPostSpace?.targetLanguage == .thai)
        #expect(backend.selectedIDs.count == baselineSelections)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        // And toggling back again stays on Thai
        let manualToggleBack = try controller.manualConvert()
        #expect(manualToggleBack?.original == "5555")
        #expect(manualToggleBack?.converted == "ถถถถ")
        #expect(manualToggleBack?.targetLanguage == .thai)
        #expect(backend.selectedIDs.count == baselineSelections)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        // 2b. Manual mode pre-Space Shift+Delete on "(ถถถถ)" converts to "(5555)" (never "Z5555X") staying on Thai
        let openParen = RawKeyEvent(kind: .keyDown, keyCode: 6, modifiers: [.shift], timestampNanos: 3)
        let closeParen = RawKeyEvent(kind: .keyDown, keyCode: 7, modifiers: [.shift], timestampNanos: 4)
        #expect(try controller.processSimulatedKeyEvent(openParen) == .none)
        for _ in 0..<4 {
            #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        }
        #expect(try controller.processSimulatedKeyEvent(closeParen) == .none)
        let preSpaceManual = try controller.manualConvert()
        #expect(preSpaceManual?.original == "(ถถถถ)")
        #expect(preSpaceManual?.converted == "(5555)")
        #expect(preSpaceManual?.targetLanguage == .thai)
        #expect(backend.selectedIDs.count == baselineSelections)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        // 3. English "5555" -> Shift+Delete (ถถถถ, .thai) -> Shift+Delete (5555, .english) restores English layout
        try tis.selectLanguage(.english)
        #expect(tis.cachedOrCurrentLanguage() == .english)
        for _ in 0..<4 {
            #expect(try controller.processSimulatedKeyEvent(key5) == .none)
        }
        #expect(try controller.processSimulatedKeyEvent(space) == .none)
        let enToTh = try controller.manualConvert()
        #expect(enToTh?.original == "5555")
        #expect(enToTh?.converted == "ถถถถ")
        #expect(enToTh?.targetLanguage == .thai)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        let thBackToEn = try controller.manualConvert()
        #expect(thBackToEn?.original == "ถถถถ")
        #expect(thBackToEn?.converted == "5555")
        #expect(thBackToEn?.targetLanguage == .english)
        #expect(tis.cachedOrCurrentLanguage() == .english)
    }
}

// MARK: - Local Test Helpers

private final class LockedRecorder<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []

    func append(_ item: T) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }

    func all() -> [T] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func value() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class DynamicTISBackend: TISSystemBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [TISInputSourceDescriptor]
    private var current: TISInputSourceDescriptor?
    private var failingSourceIDs: Set<String> = []
    private var handlers: [UUID: @Sendable () -> Void] = [:]

    init(sources: [TISInputSourceDescriptor], current: TISInputSourceDescriptor?) {
        self.sources = sources
        self.current = current
    }

    func setSources(_ newSources: [TISInputSourceDescriptor]) {
        lock.lock()
        sources = newSources
        lock.unlock()
    }

    func setFailingSourceIDs(_ ids: Set<String>) {
        lock.lock()
        failingSourceIDs = ids
        lock.unlock()
    }

    func currentDescriptor() -> TISInputSourceDescriptor? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func enabledSelectableSources() -> [TISInputSourceDescriptor] {
        lock.lock()
        defer { lock.unlock() }
        return sources
    }

    func currentSourceDescriptor() -> TISInputSourceDescriptor? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func selectSource(withID sourceID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if failingSourceIDs.contains(sourceID) {
            throw InputSourceError.selectionFailed(-50)
        }
        guard let found = sources.first(where: { $0.sourceID == sourceID }) else {
            throw InputSourceError.selectionFailed(-50)
        }
        current = found
    }

    func startObservingSourceChanges(_ handler: @escaping @Sendable () -> Void) -> AnyObject? {
        let token = DynamicToken()
        lock.lock()
        handlers[token.id] = handler
        lock.unlock()
        return token
    }

    func stopObservingSourceChanges(_ token: AnyObject) {
        guard let t = token as? DynamicToken else { return }
        lock.lock()
        handlers.removeValue(forKey: t.id)
        lock.unlock()
    }
}

private final class DynamicToken: @unchecked Sendable {
    let id = UUID()
}

private final class MockWordBeforeCaretAXSelector: AccessibilitySelecting, @unchecked Sendable {
    private let lock = NSLock()
    private var fullText: String
    private var caretUTF16Location: Int

    init(fullText: String) {
        self.fullText = fullText
        self.caretUTF16Location = (fullText as NSString).length
    }

    func currentText() -> String {
        lock.lock()
        defer { lock.unlock() }
        return fullText
    }

    func readSelectedText() -> String? { nil }
    func writeSelectedText(_ text: String) -> Bool { false }

    func readWordBeforeCaret() -> WordBeforeCaret? {
        lock.lock()
        let text = fullText
        let caret = caretUTF16Location
        lock.unlock()
        return SystemAccessibilitySelecting.extractWordBeforeCaret(in: text, caretUTF16Location: caret)
    }

    func replaceRangeOutcome(
        utf16Location: Int,
        utf16Length: Int,
        expectedOriginal: String,
        with replacement: String
    ) -> AXRangeReplacementOutcome {
        lock.lock()
        defer { lock.unlock() }
        let nsFull = fullText as NSString
        guard utf16Location >= 0, utf16Location + utf16Length <= nsFull.length else {
            return .abortedDoNotFallback
        }
        let slice = nsFull.substring(with: NSRange(location: utf16Location, length: utf16Length))
        guard slice == expectedOriginal else {
            return .abortedDoNotFallback
        }
        fullText = nsFull.replacingCharacters(in: NSRange(location: utf16Location, length: utf16Length), with: replacement)
        caretUTF16Location = utf16Location + (replacement as NSString).length
        return .replaced
    }

    func tryReplaceTrailingTextOutcome(_ expectedOriginal: String, with replacement: String) -> AXRangeReplacementOutcome {
        lock.lock()
        defer { lock.unlock() }
        let nsFull = fullText as NSString
        let expectedLen = (expectedOriginal as NSString).length
        guard caretUTF16Location >= expectedLen, caretUTF16Location <= nsFull.length else {
            return .unchangedFallbackSafe
        }
        let start = caretUTF16Location - expectedLen
        guard nsFull.substring(with: NSRange(location: start, length: expectedLen)) == expectedOriginal else {
            return .unchangedFallbackSafe
        }
        fullText = nsFull.replacingCharacters(in: NSRange(location: start, length: expectedLen), with: replacement)
        caretUTF16Location = start + (replacement as NSString).length
        return .replaced
    }
}

private final class TimelineEventPoster: SyntheticEventPosting, @unchecked Sendable {
    let timeline: LockedRecorder<String>

    init(timeline: LockedRecorder<String>) {
        self.timeline = timeline
    }

    func postKeyEvent(virtualKey: CGKeyCode, keyDown: Bool, flags: CGEventFlags, userData: Int64) throws {
        if keyDown {
            timeline.append("keyDown:\(virtualKey)")
        }
    }

    func postUnicodeEvent(utf16Units: [UniChar], keyDown: Bool, userData: Int64) throws {
        if keyDown {
            let str = String(utf16CodeUnits: utf16Units, count: utf16Units.count)
            timeline.append("unicode:\(str)")
        }
    }
}

private final class TimelineInputSourceController: InputSourceControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var lang: Language
    let timeline: LockedRecorder<String>

    init(timeline: LockedRecorder<String>, initial: Language) {
        self.timeline = timeline
        self.lang = initial
    }

    func currentLanguage() -> Language? {
        lock.lock()
        defer { lock.unlock() }
        return lang
    }

    func selectLanguage(_ language: Language) throws {
        lock.lock()
        lang = language
        lock.unlock()
        timeline.append("tis:\(language == .thai ? "thai" : "english")")
    }

    func installedRequiredLanguages() -> (thai: Bool, english: Bool) { (true, true) }
}

private final class FailingOnSecondEventPoster: SyntheticEventPosting, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var onFirstPost: (@Sendable () -> Void)?

    func postKeyEvent(virtualKey: CGKeyCode, keyDown: Bool, flags: CGEventFlags, userData: Int64) throws {
        lock.lock()
        calls += 1
        let n = calls
        let cb = onFirstPost
        lock.unlock()
        if n == 1 {
            cb?()
            return
        }
        throw MockTestError()
    }

    func postUnicodeEvent(utf16Units: [UniChar], keyDown: Bool, userData: Int64) throws {
        throw MockTestError()
    }
}

private final class AlwaysThrowingEventPoster: SyntheticEventPosting, @unchecked Sendable {
    func postKeyEvent(virtualKey: CGKeyCode, keyDown: Bool, flags: CGEventFlags, userData: Int64) throws {
        throw MockTestError()
    }

    func postUnicodeEvent(utf16Units: [UniChar], keyDown: Bool, userData: Int64) throws {
        throw MockTestError()
    }
}
