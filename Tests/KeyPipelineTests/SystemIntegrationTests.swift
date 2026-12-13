import CoreGraphics
import Foundation
import Testing
@testable import KeyPipeline
import LangEngine
import LayoutKit

@Suite("TISInputSourceController Tests")
struct TISInputSourceControllerTests {
    @Test("Classifies com.apple.keylayout.Thai as .thai and never misclassifies secondary en")
    func thaiSecondaryEnglishClassificationTrap() {
        let thaiKedmanee = TISInputSourceDescriptor(
            sourceID: "com.apple.keylayout.Thai",
            primaryLanguage: "th"
        )
        let thaiWithWeirdPrimary = TISInputSourceDescriptor(
            sourceID: "com.apple.keylayout.Thai",
            primaryLanguage: "en"
        )
        let usEnglish = TISInputSourceDescriptor(
            sourceID: "com.apple.keylayout.US",
            primaryLanguage: "en"
        )
        let abcEnglish = TISInputSourceDescriptor(
            sourceID: "com.apple.keylayout.ABC",
            primaryLanguage: "en"
        )

        #expect(TISInputSourceController.classifyLanguage(thaiKedmanee) == .thai)
        #expect(TISInputSourceController.classifyLanguage(thaiWithWeirdPrimary) == .thai)
        #expect(TISInputSourceController.classifyLanguage(usEnglish) == .english)
        #expect(TISInputSourceController.classifyLanguage(abcEnglish) == .english)
    }

    @Test("Preferred source selection, installedRequiredLanguages, and missing source error")
    func selectionAndMissingLanguages() throws {
        let pattachote = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai-PattaChote", primaryLanguage: "th")
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let abc = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.ABC", primaryLanguage: "en")
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")

        let backend = MockTISSystemBackend(sources: [pattachote, kedmanee, abc, us], current: us)
        let controller = TISInputSourceController(backend: backend)

        #expect(controller.installedRequiredLanguages() == (thai: true, english: true))
        #expect(controller.currentLanguage() == .english)

        try controller.selectLanguage(.thai)
        #expect(backend.selectedIDs.last == "com.apple.keylayout.Thai")
        #expect(controller.currentLanguage() == .thai)

        try controller.selectLanguage(.english)
        #expect(backend.selectedIDs.last == "com.apple.keylayout.US")

        // Missing Thai detection
        let englishOnlyBackend = MockTISSystemBackend(sources: [abc], current: abc)
        let englishOnlyController = TISInputSourceController(backend: englishOnlyBackend)
        #expect(englishOnlyController.installedRequiredLanguages() == (thai: false, english: true))
        #expect(throws: InputSourceError.missingInputSource(.thai)) {
            try englishOnlyController.selectLanguage(.thai)
        }
    }

    @Test("Filters self-triggered notifications while forwarding external switches")
    func selfNotificationFiltering() throws {
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let us = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.US", primaryLanguage: "en")
        let backend = MockTISSystemBackend(sources: [kedmanee, us], current: us)
        let clock = TestManualClock()
        let controller = TISInputSourceController(
            backend: backend,
            selfNotificationWindow: .milliseconds(400),
            clock: { clock.now() }
        )

        final class ObservedList: @unchecked Sendable {
            var values: [Language?] = []
        }
        let observed = ObservedList()
        controller.onExternalLanguageChange = { lang in
            observed.values.append(lang)
        }
        controller.startObserving()

        // Self-switch to Thai within 400ms window -> suppressed
        try controller.selectLanguage(.thai)
        clock.advance(by: .milliseconds(50))
        backend.triggerSourceChangeNotification(newCurrent: kedmanee)
        #expect(observed.values.isEmpty)

        // Direct test of handleObservedInputSourceChange: external change -> forwarded
        #expect(controller.handleObservedInputSourceChange(.english) == true)
        #expect(observed.values == [.english])

        // Expired self-switch window (>400ms) -> treated as external
        try controller.selectLanguage(.thai)
        clock.advance(by: .milliseconds(450))
        #expect(controller.handleObservedInputSourceChange(.thai) == true)
        #expect(observed.values == [.english, .thai])

        controller.stopObserving()
    }
}

@Suite("PerAppRuleStore Tests")
struct PerAppRuleStoreTests {
    @Test("Resolves bundleID rules, terminal pasteboard defaults, activations, and JSON persistence")
    func perAppRulesAndPersistence() throws {
        let workspace = MockWorkspaceObserver(frontmost: "com.apple.TextEdit")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-perapp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let jsonURL = tempDir.appendingPathComponent("rules.json")

        let store = try PerAppRuleStore(
            rules: [
                PerAppRule(bundleIdentifier: "com.apple.Xcode", correctionMode: .manual, preferredLanguage: .english, pasteboardOnRelease: false),
                PerAppRule(bundleIdentifier: "com.example.Mixed", correctionMode: nil, preferredLanguage: .thai, pasteboardOnRelease: true),
            ],
            workspaceObserver: workspace,
            storageURL: jsonURL
        )

        store.startObserving()
        #expect(store.activeBundleIdentifier == "com.apple.TextEdit")
        #expect(store.resolvedCorrectionMode(for: "com.apple.Xcode", globalMode: .automatic) == .manual)
        #expect(store.resolvedCorrectionMode(for: "com.example.Mixed", globalMode: .automatic) == .automatic)
        #expect(store.resolvedPreferredLanguage(for: "com.example.Mixed") == .thai)

        // Case-sensitive bundle ID check
        #expect(store.rule(forBundleIdentifier: "com.apple.xcode") == nil)

        // Default terminals enable pasteboardOnRelease automatically unless overridden
        for terminalID in PerAppRuleStore.defaultPasteboardOnReleaseBundleIDs {
            #expect(store.resolvedPasteboardOnRelease(for: terminalID) == true)
        }
        #expect(store.resolvedPasteboardOnRelease(for: "com.apple.TextEdit") == false)
        #expect(store.resolvedPasteboardOnRelease(for: "com.example.Mixed") == true)

        // Activation tracking
        final class ActivationSpy: @unchecked Sendable {
            var seen: [String?] = []
        }
        let spy = ActivationSpy()
        store.onActiveAppChanged = { spy.seen.append($0) }
        store.simulateApplicationActivation(bundleIdentifier: "com.apple.Terminal")
        #expect(store.activeBundleIdentifier == "com.apple.Terminal")
        #expect(store.isPasteboardOnReleaseEnabledForActiveApp() == true)
        #expect(spy.seen == ["com.apple.Terminal"])

        // JSON persistence roundtrip
        try store.save()
        let reloaded = try PerAppRuleStore(workspaceObserver: workspace, storageURL: jsonURL)
        #expect(reloaded.allRules() == store.allRules())
        store.stopObserving()
    }
}

@Suite("HotkeyRegistry Tests")
struct HotkeyRegistryTests {
    @Test("Handles tap fallback for mode/manual/undo and avoids double-firing when Carbon is registered")
    func tapFallbackAndCarbonCoexistence() {
        final class Counters: @unchecked Sendable {
            private let lock = NSLock()
            var cycle = 0
            var manual = 0
            var undo = 0
            let sem = DispatchSemaphore(value: 0)
            func incCycle() { lock.lock(); cycle += 1; lock.unlock(); sem.signal() }
            func incManual() { lock.lock(); manual += 1; lock.unlock(); sem.signal() }
            func incUndo() { lock.lock(); undo += 1; lock.unlock(); sem.signal() }
            func snapshot() -> (Int, Int, Int) {
                lock.lock()
                defer { lock.unlock() }
                return (cycle, manual, undo)
            }
        }
        let counters = Counters()

        // Without Carbon: tap handles non-PTT shortcuts asynchronously off tap thread
        let tapOnly = HotkeyRegistry(carbonBackend: nil)
        tapOnly.onCycleMode = { counters.incCycle() }
        tapOnly.onManualConvert = { counters.incManual() }
        tapOnly.onUndoLastCorrection = { counters.incUndo() }

        let ctrlOpt: CGEventFlags = [.maskControl, .maskAlternate]
        #expect(tapOnly.processTapEvent(type: .keyDown, keyCode: 42, flags: ctrlOpt, isARepeat: false) == .consume)
        // Manual convert (Shift+Delete) consumes keyDown + autorepeat without firing until keyUp
        #expect(tapOnly.processTapEvent(type: .keyDown, keyCode: 51, flags: [.maskShift], isARepeat: false) == .consume)
        #expect(tapOnly.processTapEvent(type: .keyDown, keyCode: 51, flags: [.maskShift], isARepeat: true) == .consume)
        #expect(tapOnly.processTapEvent(type: .keyUp, keyCode: 51, flags: [.maskShift], isARepeat: false) == .consume)
        #expect(tapOnly.processTapEvent(type: .keyDown, keyCode: 6, flags: ctrlOpt, isARepeat: false) == .consume)
        // Autorepeat ignored
        #expect(tapOnly.processTapEvent(type: .keyDown, keyCode: 42, flags: ctrlOpt, isARepeat: true) == .passThrough)
        for _ in 0..<3 {
            #expect(counters.sem.wait(timeout: .now() + .seconds(1)) == .success)
        }
        #expect(counters.snapshot() == (1, 1, 1))

        // With Carbon registered: tap passes through so Carbon handles once
        let mockCarbon = MockCarbonHotKeyBackend()
        let withCarbon = HotkeyRegistry(carbonBackend: mockCarbon)
        withCarbon.onCycleMode = { counters.incCycle() }
        withCarbon.start()
        #expect(withCarbon.isCarbonRegistered)
        #expect(withCarbon.processTapEvent(type: .keyDown, keyCode: 42, flags: ctrlOpt, isARepeat: false) == .passThrough)
        mockCarbon.fire(id: 1, isPressed: true)
        #expect(counters.snapshot().0 == 2)
        withCarbon.stop()
        #expect(mockCarbon.unregisteredCount == 3)
        #expect(mockCarbon.handlerRemovedCount == 1)
    }

    @Test("Handles PTT key+modifier hold/release ignoring repeats, modifier-only PTT, Esc cancel, and conflict check")
    func pushToTalkAndConflictCheck() {
        final class PTTLog: @unchecked Sendable {
            private let lock = NSLock()
            private var _events: [String] = []
            private var waiters: [() -> Void] = []
            func append(_ event: String) {
                lock.lock()
                _events.append(event)
                let current = waiters
                waiters.removeAll()
                lock.unlock()
                for w in current { w() }
            }
            func events() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return _events
            }
            func reset() {
                lock.lock()
                _events.removeAll()
                lock.unlock()
            }
            func waitForCount(_ count: Int, timeout: Duration = .seconds(1)) -> Bool {
                let deadline = ContinuousClock.now + timeout
                while ContinuousClock.now < deadline {
                    if events().count >= count {
                        return true
                    }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                return events().count >= count
            }
        }
        let log = PTTLog()
        let registry = HotkeyRegistry(carbonBackend: nil)
        registry.onPushToTalkDown = { log.append("down") }
        registry.onPushToTalkUp = { log.append("up") }
        registry.onPushToTalkCancel = { log.append("cancel") }

        // Default PTT: Right Option modifier-only (keyCode 61); Left Option (58) must be ignored
        #expect(registry.binding(for: .pushToTalk) == .defaultPushToTalk)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 58, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        #expect(!registry.pushToTalkActive)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 58, flags: [], isARepeat: false) == .passThrough)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        #expect(registry.pushToTalkActive)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false) == .passThrough)
        #expect(!registry.pushToTalkActive)
        #expect(log.waitForCount(2))
        #expect(log.events() == ["down", "up"])

        // Esc cancels active Right Option PTT
        log.reset()
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        #expect(registry.pushToTalkActive)
        #expect(registry.processTapEvent(type: .keyDown, keyCode: 53, flags: [.maskAlternate], isARepeat: false) == .consume)
        #expect(!registry.pushToTalkActive)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false) == .passThrough)
        #expect(log.waitForCount(2))
        #expect(log.events() == ["down", "cancel"])

        // Explicit key+modifier PTT: Option+Space (keyCode 49)
        log.reset()
        registry.setBinding(
            HotkeyBinding(keyCode: 49, modifiers: [.option], isModifierOnly: false),
            for: .pushToTalk
        )
        #expect(registry.processTapEvent(type: .keyDown, keyCode: 49, flags: [.maskAlternate], isARepeat: false) == .consume)
        #expect(registry.pushToTalkActive)
        // Repeat keyDown must be ignored (still consumed)
        #expect(registry.processTapEvent(type: .keyDown, keyCode: 49, flags: [.maskAlternate], isARepeat: true) == .consume)
        // Release Space even after Option was already released -> still fires up
        #expect(registry.processTapEvent(type: .keyUp, keyCode: 49, flags: [], isARepeat: false) == .consume)
        #expect(!registry.pushToTalkActive)
        #expect(log.waitForCount(2))
        #expect(log.events() == ["down", "up"])

        // Esc cancels active Option+Space PTT
        log.reset()
        #expect(registry.processTapEvent(type: .keyDown, keyCode: 49, flags: [.maskAlternate], isARepeat: false) == .consume)
        #expect(registry.processTapEvent(type: .keyDown, keyCode: 53, flags: [], isARepeat: false) == .consume)
        #expect(!registry.pushToTalkActive)
        #expect(log.waitForCount(2))
        #expect(log.events() == ["down", "cancel"])

        // Conflict checks
        #expect(HotkeyRegistry.hasSystemShortcutConflict(HotkeyBinding(keyCode: 49, modifiers: [.command])))
        #expect(HotkeyRegistry.hasSystemShortcutConflict(HotkeyBinding(keyCode: 49, modifiers: [.control])))
        #expect(!HotkeyRegistry.hasSystemShortcutConflict(.defaultPushToTalk))
        #expect(!HotkeyRegistry.hasSystemShortcutConflict(.defaultManualConvert))
    }

    @Test("Modifier-only PTT hold threshold, combo-cancel, remapping, watchdog reconcile, and recording suppression")
    func modifierOnlyHoldThresholdComboCancelWatchdogAndRecording() {
        final class EventRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ s: String) { lock.withLock { items.append(s) } }
            func all() -> [String] { lock.withLock { items } }
            func reset() { lock.withLock { items.removeAll() } }
            func waitUntil(_ predicate: () -> Bool, timeout: Duration = .seconds(2)) -> Bool {
                let deadline = ContinuousClock.now + timeout
                while ContinuousClock.now < deadline {
                    if predicate() { return true }
                    Thread.sleep(forTimeInterval: 0.005)
                }
                return predicate()
            }
        }

        let log = EventRecorder()
        let keyState = MockModifierKeyStateChecker()
        keyState.setPressed(61, isPressed: false)
        keyState.setPressed(58, isPressed: false)
        keyState.setPressed(54, isPressed: false)
        keyState.setPressed(55, isPressed: false)
        keyState.setPressed(63, isPressed: false)

        let mockCarbon = MockCarbonHotKeyBackend()
        let customSessionID = UUID()
        let registry = HotkeyRegistry(
            bindings: HotkeyBinding.defaultBindings,
            carbonBackend: mockCarbon,
            modifierKeyStateChecker: keyState,
            modifierHoldThreshold: .milliseconds(50)
        )
        registry.onPushToTalkDown = { log.append("down") }
        registry.onPushToTalkUp = { log.append("up") }
        registry.onPushToTalkCancel = { log.append("cancel") }
        registry.start(sessionID: customSessionID)
        #expect(registry.isCarbonRegistered)

        // 1. Quick tap (< 50ms threshold) does not start PTT
        keyState.setPressed(61, isPressed: true)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        #expect(!registry.pushToTalkActive)
        keyState.setPressed(61, isPressed: false)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false) == .passThrough)
        Thread.sleep(forTimeInterval: 0.08)
        #expect(!registry.pushToTalkActive)
        #expect(log.all().isEmpty)

        // 2. Combo before threshold (Right Option + C) cancels pending hold and passes C through
        keyState.setPressed(61, isPressed: true)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        #expect(registry.processTapEvent(type: .keyDown, keyCode: 8, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        Thread.sleep(forTimeInterval: 0.08)
        #expect(!registry.pushToTalkActive)
        #expect(log.all().isEmpty)
        keyState.setPressed(61, isPressed: false)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false) == .passThrough)

        // 3. Hold >= 50ms activates PTT; Left Option (58) does not trigger; release fires up
        keyState.setPressed(58, isPressed: true)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 58, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        Thread.sleep(forTimeInterval: 0.07)
        #expect(!registry.pushToTalkActive)
        keyState.setPressed(58, isPressed: false)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 58, flags: [], isARepeat: false) == .passThrough)

        keyState.setPressed(61, isPressed: true)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        #expect(log.waitUntil { registry.pushToTalkActive && log.all() == ["down"] })
        keyState.setPressed(61, isPressed: false)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false) == .passThrough)
        #expect(!registry.pushToTalkActive)
        #expect(log.waitUntil { log.all() == ["down", "up"] })

        // 4. Combo after threshold (Right Option held -> C pressed) cancels PTT and ignores subsequent release
        log.reset()
        keyState.setPressed(61, isPressed: true)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        #expect(log.waitUntil { registry.pushToTalkActive && log.all() == ["down"] })
        #expect(registry.processTapEvent(type: .keyDown, keyCode: 8, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        #expect(!registry.pushToTalkActive)
        #expect(log.waitUntil { log.all() == ["down", "cancel"] })
        keyState.setPressed(61, isPressed: false)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false)
        Thread.sleep(forTimeInterval: 0.02)
        #expect(log.all() == ["down", "cancel"])

        // 5. Watchdog / missed-release recovery ends PTT automatically when hardware checker reports released
        log.reset()
        keyState.setPressed(61, isPressed: true)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        #expect(log.waitUntil { registry.pushToTalkActive && log.all() == ["down"] })
        keyState.setPressed(61, isPressed: false)
        #expect(log.waitUntil({ !registry.pushToTalkActive && log.all() == ["down", "up"] }, timeout: .seconds(1)))

        // 6. Mouse click cancels pending modifier hold via CGEventTapHook.reconcileActivePushToTalkState
        log.reset()
        let hook = CGEventTapHook(
            wakeSignal: WorkerWakeSignal(),
            recoveryCoordinator: ReplacementRecoveryCoordinator(),
            hotkeyRegistry: registry,
            secureInputChecker: MockSecureInputChecker(isSecure: false)
        )
        keyState.setPressed(61, isPressed: true)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        #expect(hook.processTapCGEvent(type: .leftMouseDown, keyCode: 0, flags: [.maskAlternate], isRepeat: false, userData: 0) == .passThrough)
        Thread.sleep(forTimeInterval: 0.08)
        #expect(!registry.pushToTalkActive)
        #expect(log.all().isEmpty)
        keyState.setPressed(61, isPressed: false)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false)

        // 7. End-to-end remapping: Right Option -> Right Command -> Fn -> Option+Space -> Right Option
        log.reset()
        registry.setBinding(HotkeyBinding(keyCode: 54, modifiers: [.command], isModifierOnly: true), for: .pushToTalk)
        #expect(registry.isCarbonRegistered)
        // Left Command (55) ignored
        keyState.setPressed(55, isPressed: true)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 55, flags: [.maskCommand], isARepeat: false)
        Thread.sleep(forTimeInterval: 0.07)
        #expect(!registry.pushToTalkActive)
        keyState.setPressed(55, isPressed: false)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 55, flags: [], isARepeat: false)
        // Right Command (54) triggers
        keyState.setPressed(54, isPressed: true)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 54, flags: [.maskCommand], isARepeat: false)
        #expect(log.waitUntil { registry.pushToTalkActive && log.all() == ["down"] })
        keyState.setPressed(54, isPressed: false)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 54, flags: [], isARepeat: false)
        #expect(log.waitUntil { !registry.pushToTalkActive && log.all() == ["down", "up"] })

        // Remap to Fn (63)
        log.reset()
        registry.setBinding(HotkeyBinding(keyCode: 63, modifiers: [.function], isModifierOnly: true), for: .pushToTalk)
        keyState.setPressed(63, isPressed: true)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 63, flags: [.maskSecondaryFn], isARepeat: false)
        #expect(log.waitUntil { registry.pushToTalkActive && log.all() == ["down"] })
        keyState.setPressed(63, isPressed: false)
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 63, flags: [], isARepeat: false)
        #expect(log.waitUntil { !registry.pushToTalkActive && log.all() == ["down", "up"] })

        // Remap to Option+Space (49) and back to Right Option (61)
        log.reset()
        registry.setBinding(HotkeyBinding(keyCode: 49, modifiers: [.option], isModifierOnly: false), for: .pushToTalk)
        #expect(registry.processTapEvent(type: .keyDown, keyCode: 49, flags: [.maskAlternate], isARepeat: false) == .consume)
        #expect(registry.pushToTalkActive)
        #expect(registry.processTapEvent(type: .keyUp, keyCode: 49, flags: [], isARepeat: false) == .consume)
        #expect(log.waitUntil { !registry.pushToTalkActive && log.all() == ["down", "up"] })
        registry.setBinding(.defaultPushToTalk, for: .pushToTalk)

        // 8. setRecordingHotkey suppresses PTT + Carbon hotkeys while preserving customSessionID
        log.reset()
        registry.setRecordingHotkey(true)
        #expect(registry.isRecordingHotkey)
        #expect(!registry.isCarbonRegistered)
        #expect(registry.processTapEvent(type: .keyDown, keyCode: 42, flags: [.maskControl, .maskAlternate], isARepeat: false) == .passThrough)
        keyState.setPressed(61, isPressed: true)
        #expect(registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false) == .passThrough)
        Thread.sleep(forTimeInterval: 0.07)
        #expect(!registry.pushToTalkActive)
        #expect(log.all().isEmpty)
        keyState.setPressed(61, isPressed: false)

        registry.setRecordingHotkey(false)
        #expect(!registry.isRecordingHotkey)
        #expect(registry.isCarbonRegistered)

        registry.stop(sessionID: customSessionID)
        #expect(!registry.isCarbonRegistered)
    }
}

@Suite("SelectionConverter Tests")
struct SelectionConverterTests {
    @Test("Pure convertText handles TH->EN, EN->TH, and tie-break using currentLanguage")
    func pureConversionDirections() {
        let thToEn = SelectionConverter.convertText("้ำสสน", currentLanguage: .english)
        #expect(thToEn.converted == "hello")
        #expect(thToEn.targetLanguage == .english)

        let enToTh = SelectionConverter.convertText("l;ylfu", currentLanguage: .thai)
        #expect(enToTh.converted == "สวัสดี")
        #expect(enToTh.targetLanguage == .thai)

        // Tie / digits-only tie-break uses currentLanguage
        let tieFromEn = SelectionConverter.convertText("9", currentLanguage: .english)
        #expect(tieFromEn.converted == "ต")
        #expect(tieFromEn.targetLanguage == .thai)

        let tieFromTh = SelectionConverter.convertText(" ", currentLanguage: .thai)
        #expect(tieFromTh.converted == " ")
        #expect(tieFromTh.targetLanguage == .english)
    }

    @Test("AX success path and AX-write-fail Pasteboard fallback with guarded restore")
    func axAndPasteboardFallbackPaths() throws {
        // Path 1: AX success
        let axOK = MockAccessibilitySelector(selectedText: "l;ylfu", writeShouldSucceed: true)
        let pbUnused = MockPasteboardAccessor(initialClipboard: "keep-me")
        let tis1 = MockInputSourceController(initialLanguage: .english)
        let converter1 = SelectionConverter(
            axClient: axOK,
            pasteboard: pbUnused,
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            pollInterval: .zero,
            pollTimeout: .zero,
            restoreDelay: .zero
        )

        let res1 = try converter1.convertActiveSelection(currentLanguage: .english, inputSourceController: tis1)
        #expect(res1 == SelectionConversionResult(
            original: "l;ylfu",
            converted: "สวัสดี",
            targetLanguage: .thai,
            method: .accessibility
        ))
        #expect(axOK.writtenTexts == ["สวัสดี"])
        #expect(pbUnused.copyCount == 0)
        #expect(tis1.currentLanguage() == .thai)

        // Path 2: AX write fails -> Pasteboard fallback + guarded restore
        let axFailWrite = MockAccessibilitySelector(selectedText: "้ำสสน", writeShouldSucceed: false)
        let pb = MockPasteboardAccessor(initialClipboard: "user-clip")
        pb.copiedTextToSimulate = "้ำสสน"
        let tis2 = MockInputSourceController(initialLanguage: .thai)
        let converter2 = SelectionConverter(
            axClient: axFailWrite,
            pasteboard: pb,
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            pollInterval: .zero,
            pollTimeout: .milliseconds(20),
            restoreDelay: .zero
        )

        let res2 = try converter2.convertActiveSelection(currentLanguage: .thai, inputSourceController: tis2)
        #expect(res2 == SelectionConversionResult(
            original: "้ำสสน",
            converted: "hello",
            targetLanguage: .english,
            method: .pasteboardFallback
        ))
        #expect(pb.copyCount == 1)
        #expect(pb.pasteCount == 1)
        #expect(pb.restoreAttempted)
        #expect(pb.readString() == "user-clip")
        #expect(tis2.currentLanguage() == .english)

        // Path 3: External pasteboard modification prevents clobbering on restore
        let pbGuarded = MockPasteboardAccessor(initialClipboard: "old")
        pbGuarded.copiedTextToSimulate = "l;ylfu"
        pbGuarded.mutateBeforeRestore = "external-new-clip"
        let converter3 = SelectionConverter(
            axClient: MockAccessibilitySelector(selectedText: nil, writeShouldSucceed: false),
            pasteboard: pbGuarded,
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            pollInterval: .zero,
            pollTimeout: .milliseconds(20),
            restoreDelay: .zero
        )
        _ = try converter3.convertActiveSelection(currentLanguage: .english, inputSourceController: nil)
        #expect(pbGuarded.readString() == "external-new-clip")
    }
}

@Suite("CorrectionUndoManager Tests")
struct CorrectionUndoManagerTests {
    @Test("Reverts scalar-counted backspaces, restores language, unlearns word, and pops idempotently")
    func undoScalarCountLanguageAndUnlearn() throws {
        let undo = CorrectionUndoManager()
        let spy = SpyTextInjector()
        let tis = MockInputSourceController(initialLanguage: .thai)

        // "สวัสดี" has 4 Characters but 6 Unicode scalars!
        let thFilter = TrieFilter(words: ["สวัสดี"])
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-undo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let userDictURL = tempDir.appendingPathComponent("user.th.txt")
        let thUserDict = try UserDictionary(fileURL: userDictURL)
        try thUserDict.learnWord("คำเฉพาะ")
        thFilter.learnWord("คำเฉพาะ")

        // Case 1: "สวัสดี" (6 scalars) with trailing space (" ") -> 7 backspaces
        undo.recordCorrection(CorrectionRecord(
            originalRawText: "l;ylfu",
            replacementText: "สวัสดี",
            originalLanguage: .english,
            targetLanguage: .thai,
            learnedWord: nil,
            trailingText: " "
        ))

        let popped1 = try undo.undoLastCorrection(
            injector: spy,
            inputSourceController: tis,
            thaiFilter: thFilter
        )
        #expect(popped1 != nil)
        #expect(spy.recordedCalls() == [.replaceWord(backspaceCount: 7, text: "l;ylfu ")])
        #expect(tis.currentLanguage() == .english)

        // Base word "สวัสดี" is now suppressed in thFilter
        for s in "สวัสดี".unicodeScalars {
            thFilter.appendScalar(s, allowError: true, composible: true)
        }
        #expect(!thFilter.isExactMatch)

        // Second undo is idempotent -> returns nil and posts no new calls
        let popped2 = try undo.undoLastCorrection(injector: spy, inputSourceController: tis)
        #expect(popped2 == nil)
        #expect(spy.recordedCalls().count == 1)

        // Case 2: "้ำสสน" (5 scalars) + learned word unlearned from both TrieFilter and UserDictionary
        let enFilter = TrieFilter(words: ["hello"])
        let enDict = try UserDictionary(fileURL: tempDir.appendingPathComponent("user.en.txt"))
        try enDict.learnWord("mycustomword")
        enFilter.learnWord("mycustomword")

        undo.recordCorrection(CorrectionRecord(
            originalRawText: "mycustomword",
            replacementText: "้ำสสน",
            originalLanguage: .thai,
            targetLanguage: .english,
            learnedWord: "mycustomword"
        ))
        _ = try undo.undoLastCorrection(
            injector: spy,
            inputSourceController: tis,
            englishFilter: enFilter,
            englishUserDictionary: enDict
        )
        #expect(spy.recordedCalls().last == .replaceWord(backspaceCount: 5, text: "mycustomword"))
        #expect(!enDict.contains("mycustomword"))
    }
}
