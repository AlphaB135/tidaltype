import CoreGraphics
import Foundation
import Testing
@testable import KeyPipeline
import LangEngine
import LayoutKit

@Suite("KeyPipelineController Tests")
struct KeyPipelineControllerTests {
    @Test("Default convenience init wires concrete dependencies while designated init keeps nil optional")
    func initializerContracts() {
        let concrete = KeyPipelineController()
        #expect(!(concrete.injector is StubTextInjector))
        #expect(concrete.inputSourceController != nil)

        let headless = KeyPipelineController(injector: StubTextInjector())
        #expect(headless.injector is StubTextInjector)
        #expect(headless.inputSourceController == nil)
    }

    @Test("start() and stop() degrade gracefully without Accessibility TCC and support strict mode")
    func lifecycleWithoutAccessibility() throws {
        let controller = KeyPipelineController(
            injector: StubTextInjector(),
            inputSourceController: MockInputSourceController(),
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false)
        )

        try controller.start()
        #expect(controller.isRunning)
        #expect(!controller.isEventTapActive)
        // Idempotent second start
        try controller.start()
        controller.stop()
        #expect(!controller.isRunning)

        #expect(throws: KeyPipelineError.accessibilityNotTrusted) {
            try controller.start(requireEventTap: true)
        }
        #expect(!controller.isRunning)
    }

    @Test("End-to-end simulated typing -> replacement -> TIS switch -> undo -> mode cycle -> PTT forwarding")
    func endToEndControllerFlow() throws {
        let spy = SpyTextInjector()
        let tis = MockInputSourceController(initialLanguage: .english)
        let workspace = MockWorkspaceObserver(frontmost: "com.apple.TextEdit")
        let perAppStore = PerAppRuleStore(workspaceObserver: workspace)
        let hotkeys = HotkeyRegistry(carbonBackend: nil)

        let thFilter = TrieFilter(words: try WordlistLoader.loadDefaultThaiWords())
        let enFilter = TrieFilter(words: try WordlistLoader.loadDefaultEnglishWords())
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()

        let mockSecure = MockSecureInputChecker(isSecure: false)
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: tis,
            perAppRuleStore: perAppStore,
            hotkeyRegistry: hotkeys,
            selectionConverter: SelectionConverter(
                axClient: MockAccessibilitySelector(),
                pasteboard: MockPasteboardAccessor(),
                secureInputChecker: mockSecure,
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: mockSecure,
            thaiFilter: thFilter,
            englishFilter: enFilter,
            prefixWhitelist: prefixes
        )

        try controller.start()
        defer { controller.stop() }

        // Type "l;ylfu" -> triggers mid-word replacement to "สวัสดี" + TIS switch to .thai
        let mapper = LayoutMapper()
        for scalar in "l;ylfu".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            let mods: KeyModifiers = kc.isShifted ? [.shift] : []
            _ = try controller.processSimulatedKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
            )
        }

        #expect(spy.recordedCalls() == [.replaceWord(backspaceCount: 6, text: "สวัสดี")])
        #expect(tis.currentLanguage() == .thai)

        // Undo reverts replacement (6 scalar backspaces -> "l;ylfu") and restores .english
        let undone = try controller.undoLastCorrection()
        #expect(undone?.replacementText == "สวัสดี")
        #expect(spy.recordedCalls() == [
            .replaceWord(backspaceCount: 6, text: "สวัสดี"),
            .replaceWord(backspaceCount: 6, text: "l;ylfu"),
        ])
        #expect(tis.currentLanguage() == .english)

        // Cycle mode: automatic -> manual -> disabled -> automatic
        #expect(controller.globalCorrectionMode == .automatic)
        #expect(controller.cycleCorrectionMode() == .manual)
        #expect(controller.cycleCorrectionMode() == .disabled)
        #expect(controller.cycleCorrectionMode() == .automatic)

        // Per-app rule override
        perAppStore.setRule(PerAppRule(bundleIdentifier: "com.apple.Xcode", correctionMode: .manual))
        perAppStore.simulateApplicationActivation(bundleIdentifier: "com.apple.Xcode")
        #expect(controller.effectiveCorrectionMode == .manual)

        // Manual convert converts uncommitted buffer even in .manual mode
        for scalar in "8iy[".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            _ = try controller.processSimulatedKeyEvent(
                RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode)
            )
        }
        #expect(controller.wordBuffer.rawText == "8iy[")
        let manualResult = try controller.manualConvert()
        #expect(manualResult?.converted == "ครับ")
        #expect(tis.currentLanguage() == .thai)

        // PTT forwarding (dispatched asynchronously off the tap thread)
        final class PTTCounter: @unchecked Sendable {
            private let lock = NSLock()
            var down = 0
            var up = 0
            let downSem = DispatchSemaphore(value: 0)
            let upSem = DispatchSemaphore(value: 0)

            func recordDown() {
                lock.lock()
                down += 1
                lock.unlock()
                downSem.signal()
            }

            func recordUp() {
                lock.lock()
                up += 1
                lock.unlock()
                upSem.signal()
            }

            var snapshot: (Int, Int) {
                lock.lock()
                defer { lock.unlock() }
                return (down, up)
            }
        }
        let ptt = PTTCounter()
        controller.onPushToTalkDown = { ptt.recordDown() }
        controller.onPushToTalkUp = { ptt.recordUp() }

        _ = hotkeys.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        #expect(ptt.downSem.wait(timeout: .now() + .seconds(1)) == .success)
        _ = hotkeys.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false)
        #expect(ptt.upSem.wait(timeout: .now() + .seconds(1)) == .success)
        #expect(ptt.snapshot == (1, 1))
    }

    @Test("M2-HERM-01: CGEventTapHook and SelectionConverter respect injected SecureInputChecking hermetically")
    func eventTapAndSelectionConverterRespectInjectedSecureChecker() throws {
        let checker = MockSecureInputChecker(isSecure: false)
        let wake = WorkerWakeSignal()
        let recovery = ReplacementRecoveryCoordinator()
        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: recovery,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: checker
        )

        recovery.beginReplacement(expectedAcks: 1, targetLanguage: .thai)
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 4, flags: [], isRepeat: false, userData: 0) == .consume)
        #expect(recovery.isReplacing)

        checker.isSecure = true
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 5, flags: [], isRepeat: false, userData: 0) == .passThrough)
        #expect(!recovery.isReplacing)
        let items = wake.drainWithoutWaiting()
        #expect(items.contains(.tapReset))

        let ax = MockAccessibilitySelector(selectedText: "l;ylfu", writeShouldSucceed: true)
        let converter = SelectionConverter(
            axClient: ax,
            pasteboard: MockPasteboardAccessor(),
            secureInputChecker: checker,
            pollInterval: .zero,
            pollTimeout: .zero,
            restoreDelay: .zero
        )
        #expect(try converter.convertActiveSelection(currentLanguage: .english, inputSourceController: nil) == nil)
        checker.isSecure = false
        let converted = try converter.convertActiveSelection(currentLanguage: .english, inputSourceController: nil)
        #expect(converted?.converted == "สวัสดี")
    }

    @Test("M2-HERM-01 & AXSecureTextField: CGEventTapHook blocks very first keystroke for default SecureInputChecking and AXSecureTextField")
    func eventTapBlocksFirstKeystrokeForDefaultProtocolAndAXSecureTextField() {
        struct DefaultExtSecureChecker: SecureInputChecking {
            let active: Bool
            func isSecureInputActive() -> Bool { active }
        }

        // 1. Default protocol extension isFastInProcessSecureInputActive() -> isSecureInputActive()
        let defaultWake = WorkerWakeSignal()
        let defaultHook = CGEventTapHook(
            wakeSignal: defaultWake,
            recoveryCoordinator: ReplacementRecoveryCoordinator(),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: DefaultExtSecureChecker(active: true)
        )
        let defaultAction = defaultHook.processTapCGEvent(
            type: .keyDown,
            keyCode: 0,
            flags: [],
            isRepeat: false,
            userData: 0
        )
        #expect(defaultAction == .passThrough)
        let defaultItems = defaultWake.drainWithoutWaiting()
        #expect(defaultItems.contains(.tapReset))
        #expect(!defaultItems.contains { item in
            if case .keyEvent = item { return true }
            return false
        })

        // 2. SystemSecureInputChecker backed by responsive AXClient(isSecure: true) fails closed on keystroke #1
        let axSecure = MockRangeAccessibilitySelector(secureFocused: true)
        let axWake = WorkerWakeSignal()
        let axHook = CGEventTapHook(
            wakeSignal: axWake,
            recoveryCoordinator: ReplacementRecoveryCoordinator(),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: SystemSecureInputChecker(
                axClient: axSecure,
                carbonSecureInputProvider: { false }
            )
        )
        let axAction = axHook.processTapCGEvent(
            type: .keyDown,
            keyCode: 0,
            flags: [],
            isRepeat: false,
            userData: 0
        )
        #expect(axAction == .passThrough)
        let axItems = axWake.drainWithoutWaiting()
        #expect(axItems.contains(.tapReset))
        #expect(!axItems.contains { item in
            if case .keyEvent = item { return true }
            return false
        })

        // 3. Transition from non-secure field to AXSecureTextField after mouse click fails closed on first keystroke
        final class MutableAXClient: AccessibilitySelecting, @unchecked Sendable {
            private let lock = NSLock()
            private var _secure = false
            var isSecure: Bool {
                get { lock.withLock { _secure } }
                set { lock.withLock { _secure = newValue } }
            }
            func readSelectedText() -> String? { nil }
            func writeSelectedText(_ text: String) -> Bool { false }
            func isFocusedElementSecure() -> Bool { isSecure }
        }
        let mutableAX = MutableAXClient()
        let transWake = WorkerWakeSignal()
        let transHook = CGEventTapHook(
            wakeSignal: transWake,
            recoveryCoordinator: ReplacementRecoveryCoordinator(),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: SystemSecureInputChecker(
                axClient: mutableAX,
                carbonSecureInputProvider: { false }
            ),
            secureProbeMicroBudget: .milliseconds(250)
        )
        _ = transHook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: 0)
        #expect(transWake.drainWithoutWaiting().contains { if case .keyEvent = $0 { return true }; return false })

        mutableAX.isSecure = true
        _ = transHook.processTapCGEvent(type: .leftMouseDown, keyCode: 0, flags: [], isRepeat: false, userData: 0)
        _ = transWake.drainWithoutWaiting()
        _ = transHook.processTapCGEvent(type: .keyDown, keyCode: 1, flags: [], isRepeat: false, userData: 0)
        let afterClickItems = transWake.drainWithoutWaiting()
        #expect(afterClickItems.contains(.tapReset))
        #expect(!afterClickItems.contains { if case .keyEvent = $0 { return true }; return false })
    }

    @Test("M2-HERM-01 3D: Post-click < 50 ms AXSecureTextField transition blocks keystroke #1 in realistic .headInsertEventTap order")
    func eventTapPostClickWithinCacheTTLBlocksFirstSecureKeystroke() {
        final class MutableSecureAXClient: AccessibilitySelecting, @unchecked Sendable {
            private let lock = NSLock()
            private var _secure = false
            var isSecure: Bool {
                get { lock.withLock { _secure } }
                set { lock.withLock { _secure = newValue } }
            }
            func readSelectedText() -> String? { nil }
            func writeSelectedText(_ text: String) -> Bool { false }
            func isFocusedElementSecure() -> Bool { isSecure }
        }

        for mouseType in [CGEventType.leftMouseDown, CGEventType.rightMouseDown] {
            let mutableAX = MutableSecureAXClient()
            let wake = WorkerWakeSignal()
            let hook = CGEventTapHook(
                wakeSignal: wake,
                recoveryCoordinator: ReplacementRecoveryCoordinator(),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                secureInputChecker: SystemSecureInputChecker(
                axClient: mutableAX,
                carbonSecureInputProvider: { false }
            ),
                secureProbeMicroBudget: .milliseconds(250)
            )

            // Warm the 50 ms probe cache with a non-secure keystroke.
            #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
            #expect(wake.drainWithoutWaiting().contains { if case .keyEvent = $0 { return true }; return false })

            // Click arrives at .headInsertEventTap BEFORE the target app focuses AXSecureTextField.
            #expect(hook.processTapCGEvent(type: mouseType, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
            _ = wake.drainWithoutWaiting()

            // Target app now updates focus to AXSecureTextField, and user types within < 50 ms.
            mutableAX.isSecure = true
            let action = hook.processTapCGEvent(type: .keyDown, keyCode: 1, flags: [], isRepeat: false, userData: 0)
            #expect(action == .passThrough)
            let items = wake.drainWithoutWaiting()
            #expect(items.contains(.tapReset))
            #expect(!items.contains { if case .keyEvent = $0 { return true }; return false })
        }
    }

    @Test("M2-HERM-01 3E: Focus-navigating keys invalidate < 50 ms cache before AXSecureTextField keystroke #1")
    func eventTapFocusNavigatingKeysInvalidateCacheWithinTTL() {
        final class MutableSecureAXClient: AccessibilitySelecting, @unchecked Sendable {
            private let lock = NSLock()
            private var _secure = false
            var isSecure: Bool {
                get { lock.withLock { _secure } }
                set { lock.withLock { _secure = newValue } }
            }
            func readSelectedText() -> String? { nil }
            func writeSelectedText(_ text: String) -> Bool { false }
            func isFocusedElementSecure() -> Bool { isSecure }
        }

        let navEvents: [(keyCode: UInt16, flags: CGEventFlags)] = [
            (48, []),            // Tab
            (36, []),            // Return
            (76, []),            // Keypad Enter
            (53, []),            // Escape
            (37, [.maskCommand]), // Command-modified shortcut (e.g. Cmd+L)
        ]

        for nav in navEvents {
            let mutableAX = MutableSecureAXClient()
            let wake = WorkerWakeSignal()
            let hook = CGEventTapHook(
                wakeSignal: wake,
                recoveryCoordinator: ReplacementRecoveryCoordinator(),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                secureInputChecker: SystemSecureInputChecker(
                axClient: mutableAX,
                carbonSecureInputProvider: { false }
            ),
                secureProbeMicroBudget: .milliseconds(250)
            )

            // Warm the 50 ms probe cache with a non-secure keystroke.
            #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
            _ = wake.drainWithoutWaiting()

            // Focus-navigating keyDown happens while pre-navigation field is still non-secure.
            #expect(hook.processTapCGEvent(type: .keyDown, keyCode: nav.keyCode, flags: nav.flags, isRepeat: false, userData: 0) == .passThrough)
            _ = wake.drainWithoutWaiting()

            // App moves focus to AXSecureTextField, and user types within < 50 ms.
            mutableAX.isSecure = true
            let action = hook.processTapCGEvent(type: .keyDown, keyCode: 1, flags: [], isRepeat: false, userData: 0)
            #expect(action == .passThrough)
            let items = wake.drainWithoutWaiting()
            #expect(items.contains(.tapReset))
            #expect(!items.contains { if case .keyEvent = $0 { return true }; return false })
        }
    }

    @Test("M2-HERM-01 3G: Post-click < 50 ms AXSecureTextField during recoveryCoordinator.isReplacing passes through without buffering")
    func eventTapPostClickDuringReplacingAbortsAndPassesThroughSecureKeystroke() {
        final class MutableSecureAXClient: AccessibilitySelecting, @unchecked Sendable {
            private let lock = NSLock()
            private var _secure = false
            var isSecure: Bool {
                get { lock.withLock { _secure } }
                set { lock.withLock { _secure = newValue } }
            }
            func readSelectedText() -> String? { nil }
            func writeSelectedText(_ text: String) -> Bool { false }
            func isFocusedElementSecure() -> Bool { isSecure }
        }

        // Case 1: click (non-secure) -> focus becomes secure -> replacing active -> keyDown < 50 ms
        do {
            let mutableAX = MutableSecureAXClient()
            let wake = WorkerWakeSignal()
            let recovery = ReplacementRecoveryCoordinator()
            let hook = CGEventTapHook(
                wakeSignal: wake,
                recoveryCoordinator: recovery,
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                secureInputChecker: SystemSecureInputChecker(
                axClient: mutableAX,
                carbonSecureInputProvider: { false }
            ),
                secureProbeMicroBudget: .milliseconds(250)
            )

            #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
            _ = wake.drainWithoutWaiting()

            #expect(hook.processTapCGEvent(type: .leftMouseDown, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
            _ = wake.drainWithoutWaiting()

            mutableAX.isSecure = true
            recovery.beginReplacement(expectedAcks: 3, targetLanguage: .thai)
            #expect(recovery.isReplacing)

            let action = hook.processTapCGEvent(type: .keyDown, keyCode: 1, flags: [], isRepeat: false, userData: 0)
            #expect(action == .passThrough)
            #expect(!recovery.isReplacing)
            #expect(recovery.drainAndReset().isEmpty)
            let items = wake.drainWithoutWaiting()
            #expect(items.contains(.tapReset))
            #expect(!items.contains { if case .keyEvent = $0 { return true }; return false })
        }

        // Case 2: replacing already active -> click (non-secure) -> focus becomes secure -> keyDown < 50 ms
        do {
            let mutableAX = MutableSecureAXClient()
            let wake = WorkerWakeSignal()
            let recovery = ReplacementRecoveryCoordinator()
            let hook = CGEventTapHook(
                wakeSignal: wake,
                recoveryCoordinator: recovery,
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                secureInputChecker: SystemSecureInputChecker(
                axClient: mutableAX,
                carbonSecureInputProvider: { false }
            ),
                secureProbeMicroBudget: .milliseconds(250)
            )

            #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
            _ = wake.drainWithoutWaiting()

            recovery.beginReplacement(expectedAcks: 3, targetLanguage: .thai)
            #expect(hook.processTapCGEvent(type: .leftMouseDown, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
            _ = wake.drainWithoutWaiting()

            mutableAX.isSecure = true
            let action = hook.processTapCGEvent(type: .keyDown, keyCode: 1, flags: [], isRepeat: false, userData: 0)
            #expect(action == .passThrough)
            #expect(!recovery.isReplacing)
            #expect(recovery.drainAndReset().isEmpty)
            let items = wake.drainWithoutWaiting()
            #expect(items.contains(.tapReset))
            #expect(!items.contains { if case .keyEvent = $0 { return true }; return false })
        }
    }

    @Test("M2-HERM-01 4C: refreshSecureInputCacheAsync() invalidates < 50 ms TTL cache before AXSecureTextField keystroke")
    func refreshSecureInputCacheAsyncInvalidatesTTLCache() {
        final class DelayedSecureAXClient: AccessibilitySelecting, @unchecked Sendable {
            private let lock = NSLock()
            private var _secure = false
            private var _probeDelay: TimeInterval = 0
            private(set) var queryCount = 0

            var isSecure: Bool {
                get { lock.withLock { _secure } }
                set { lock.withLock { _secure = newValue } }
            }

            var probeDelay: TimeInterval {
                get { lock.withLock { _probeDelay } }
                set { lock.withLock { _probeDelay = newValue } }
            }

            func readSelectedText() -> String? { nil }
            func writeSelectedText(_ text: String) -> Bool { false }
            func isFocusedElementSecure() -> Bool {
                let delay = lock.withLock { _probeDelay }
                if delay > 0 {
                    Thread.sleep(forTimeInterval: delay)
                }
                return lock.withLock {
                    queryCount += 1
                    return _secure
                }
            }
        }

        // Case 1: Async AX probe within tap micro-budget (1 ms) after app-activation refresh.
        // Case 2: Async AX probe slower than tap micro-budget (15 ms) still fails closed on invalidated cache.
        for asyncDelay in [0.001, 0.015] {
            let axClient = DelayedSecureAXClient()
            let wake = WorkerWakeSignal()
            let hook = CGEventTapHook(
                wakeSignal: wake,
                recoveryCoordinator: ReplacementRecoveryCoordinator(),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                secureInputChecker: SystemSecureInputChecker(
                    axClient: axClient,
                    carbonSecureInputProvider: { false }
                ),
                secureProbeMicroBudget: .milliseconds(250)
            )

            // Warm the < 50 ms TTL cache with a non-secure keystroke.
            #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
            #expect(wake.drainWithoutWaiting().contains { if case .keyEvent = $0 { return true }; return false })

            // App activation flips focus to AXSecureTextField with an async AX probe.
            axClient.probeDelay = asyncDelay
            axClient.isSecure = true
            hook.refreshSecureInputCacheAsync()

            // Keystroke arrives immediately (< 50 ms TTL): must not short-circuit on stale false.
            let action = hook.processTapCGEvent(type: .keyDown, keyCode: 1, flags: [], isRepeat: false, userData: 0)
            #expect(action == .passThrough)
            let items = wake.drainWithoutWaiting()
            #expect(items.contains(.tapReset))
            #expect(!items.contains { if case .keyEvent = $0 { return true }; return false })

            // Wait for any background probe to settle cleanly before deinit.
            let deadline = ContinuousClock.now + .seconds(1)
            while axClient.queryCount < 2 && ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            #expect(axClient.queryCount >= 2)
        }
    }

    @Test("M2-HERM-01 4D: refreshSecureInputCacheAsync() discards stale in-flight probe via generation token")
    func refreshSecureInputCacheAsyncDiscardsStaleInFlightProbe() {
        final class ScriptedPreSwitchSecureChecker: SecureInputChecking, @unchecked Sendable {
            private let lock = NSLock()
            private var _callCount = 0
            private var _isSecure = false
            private var _recordedResults: [Bool] = []
            let firstProbeStarted = DispatchSemaphore(value: 0)

            var callCount: Int {
                lock.withLock { _callCount }
            }

            var recordedResults: [Bool] {
                lock.withLock { _recordedResults }
            }

            func setSecure(_ value: Bool) {
                lock.withLock { _isSecure = value }
            }

            func isFastInProcessSecureInputActive() -> Bool? {
                nil
            }

            func isSecureInputActive() -> Bool {
                let index = lock.withLock { () -> Int in
                    _callCount += 1
                    return _callCount
                }
                if index == 1 {
                    firstProbeStarted.signal()
                    Thread.sleep(forTimeInterval: 0.06)
                    let val = false
                    lock.withLock { _recordedResults.append(val) }
                    return val
                }
                let val = lock.withLock { _isSecure }
                lock.withLock { _recordedResults.append(val) }
                return val
            }
        }

        let checker = ScriptedPreSwitchSecureChecker()
        let wake = WorkerWakeSignal()
        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: ReplacementRecoveryCoordinator(),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: checker
        )

        // Start a slow pre-switch probe returning false (60 ms).
        _ = hook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: 0)
        _ = wake.drainWithoutWaiting()
        #expect(checker.firstProbeStarted.wait(timeout: .now() + .seconds(1)) == .success)

        // While the slow probe is in flight, app switches to a secure field and refreshes cache.
        checker.setSecure(true)
        hook.refreshSecureInputCacheAsync()

        // Wait past the old slow probe's completion so both probe #1 (false) and probe #2 (true) finish.
        let deadline = ContinuousClock.now + .seconds(1)
        while checker.recordedResults.count < 2 && ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        #expect(checker.callCount >= 2)
        #expect(checker.recordedResults.first == false)
        #expect(checker.recordedResults.last == true)

        // Allow post-activation probe completion to finish updating cache before tap check.
        Thread.sleep(forTimeInterval: 0.01)
        _ = wake.drainWithoutWaiting()

        // Stale false probe #1 must have been discarded; post-activation probe #2 blocks keystroke on tap.
        let callsBeforeKey = checker.callCount
        let action = hook.processTapCGEvent(type: .keyDown, keyCode: 1, flags: [], isRepeat: false, userData: 0)
        #expect(action == .passThrough)
        let items = wake.drainWithoutWaiting()
        #expect(items.contains(.tapReset))
        #expect(!items.contains { if case .keyEvent = $0 { return true }; return false })
        #expect(checker.callCount >= callsBeforeKey)
    }

    @Test("M2-HERM-01 Edge3c: Mid-wait invalidation discards fast (< 2.5 ms) probe and fails closed")
    func midWaitInvalidationDiscardsFastProbeAndFailsClosed() {
        final class ScriptedMidWaitSecureChecker: SecureInputChecking, @unchecked Sendable {
            private let lock = NSLock()
            private var _callCount = 0
            private var _armed = false
            private var _isSecure = false
            private var _recordedResults: [Bool] = []
            private var _probe1WaitTimedOut = false
            private var _probe2WaitTimedOut = false
            let probe1Started = DispatchSemaphore(value: 0)
            let probe1Release = DispatchSemaphore(value: 0)
            let probe2Release = DispatchSemaphore(value: 0)
            let probe2Completed = DispatchSemaphore(value: 0)

            var callCount: Int {
                lock.withLock { _callCount }
            }

            var recordedResults: [Bool] {
                lock.withLock { _recordedResults }
            }

            var probe1WaitTimedOut: Bool {
                lock.withLock { _probe1WaitTimedOut }
            }

            var probe2WaitTimedOut: Bool {
                lock.withLock { _probe2WaitTimedOut }
            }

            func armMidWaitRace() {
                lock.withLock {
                    _armed = true
                    _callCount = 0
                }
            }

            func setSecure(_ value: Bool) {
                lock.withLock { _isSecure = value }
            }

            func isFastInProcessSecureInputActive() -> Bool? {
                nil
            }

            func isSecureInputActive() -> Bool {
                let (armed, index) = lock.withLock { () -> (Bool, Int) in
                    if !_armed {
                        return (false, 0)
                    }
                    _callCount += 1
                    return (true, _callCount)
                }
                if !armed {
                    return lock.withLock { _isSecure }
                }
                if index == 1 {
                    probe1Started.signal()
                    let waitResult = probe1Release.wait(timeout: .now() + .seconds(5))
                    let val = false
                    lock.withLock {
                        if waitResult != .success {
                            _probe1WaitTimedOut = true
                        }
                        _recordedResults.append(val)
                    }
                    return val
                }
                if index == 2 {
                    let waitResult = probe2Release.wait(timeout: .now() + .seconds(5))
                    let val = lock.withLock { () -> Bool in
                        if waitResult != .success {
                            _probe2WaitTimedOut = true
                        }
                        _recordedResults.append(_isSecure)
                        return _isSecure
                    }
                    probe2Completed.signal()
                    return val
                }
                let val = lock.withLock { _isSecure }
                lock.withLock { _recordedResults.append(val) }
                return val
            }
        }

        for (trial, warmFirst) in [false, true, false, true, false].enumerated() {
            let checker = ScriptedMidWaitSecureChecker()
            defer {
                checker.probe1Release.signal()
                checker.probe2Release.signal()
            }
            let wake = WorkerWakeSignal()
            let hook = CGEventTapHook(
                wakeSignal: wake,
                recoveryCoordinator: ReplacementRecoveryCoordinator(),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                secureInputChecker: checker,
                secureProbeMicroBudget: .seconds(2)
            )

            if warmFirst {
                // Warm _hasCompletedSecureProbe = true, _cachedSecureInputActive = false, then invalidate via click.
                #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
                #expect(wake.drainWithoutWaiting().contains { if case .keyEvent = $0 { return true }; return false })
                #expect(hook.processTapCGEvent(type: .leftMouseDown, keyCode: 0, flags: [], isRepeat: false, userData: 0) == .passThrough)
                _ = wake.drainWithoutWaiting()
            }

            checker.armMidWaitRace()

            let invalidatorDone = DispatchGroup()
            invalidatorDone.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                defer { invalidatorDone.leave() }
                if checker.probe1Started.wait(timeout: .now() + .seconds(5)) == .success {
                    checker.setSecure(true)
                    hook.refreshSecureInputCacheAsync()
                    checker.probe1Release.signal()
                }
            }

            // probe1 (completing inside micro-budget, false) is awaited by keyDown; mid-wait invalidation schedules probe2 (true).
            let action = hook.processTapCGEvent(
                type: .keyDown,
                keyCode: UInt16(9 + trial),
                flags: [],
                isRepeat: false,
                userData: 0
            )
            #expect(invalidatorDone.wait(timeout: .now() + .seconds(5)) == .success)

            #expect(action == .passThrough)
            let items = wake.drainWithoutWaiting()
            #expect(items.contains(.tapReset))
            #expect(!items.contains { if case .keyEvent = $0 { return true }; return false })
            #expect(!checker.probe1WaitTimedOut)
            #expect(checker.recordedResults == [false])

            checker.probe2Release.signal()
            #expect(checker.probe2Completed.wait(timeout: .now() + .seconds(5)) == .success)
            #expect(!checker.probe2WaitTimedOut)
            #expect(checker.callCount >= 2)
            #expect(checker.recordedResults.prefix(2) == [false, true])

            let followUpAction = hook.processTapCGEvent(
                type: .keyDown,
                keyCode: UInt16(20 + trial),
                flags: [],
                isRepeat: false,
                userData: 0
            )
            #expect(followUpAction == .passThrough)
            let followUpItems = wake.drainWithoutWaiting()
            #expect(followUpItems.contains(.tapReset))
            #expect(!followUpItems.contains { if case .keyEvent = $0 { return true }; return false })
        }
    }

    @Test("Tier 5 Gap 1: Carbon-registered manualConvert, cycleMode, and undoLastCorrection do not wipe WordBuffer via CGEventTapHook")
    func carbonRegisteredHotkeysCoexistWithEventTapWithoutResettingWordBuffer() throws {
        let spy = SpyTextInjector()
        let tis = MockInputSourceController(initialLanguage: .english)
        let carbon = MockCarbonHotKeyBackend()
        let registry = HotkeyRegistry(carbonBackend: carbon)
        let mockSecure = MockSecureInputChecker(isSecure: false)

        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: tis,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: registry,
            selectionConverter: SelectionConverter(
                axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                pasteboard: MockPasteboardAccessor(),
                secureInputChecker: mockSecure,
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: mockSecure,
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"]),
            globalCorrectionMode: .manual
        )

        try controller.start()
        defer { controller.stop() }
        #expect(registry.isCarbonRegistered)

        let hook = CGEventTapHook(
            wakeSignal: controller.wakeSignal,
            recoveryCoordinator: controller.recoveryCoordinator,
            hotkeyRegistry: registry,
            secureInputChecker: mockSecure
        )

        let mapper = LayoutMapper()
        for scalar in "l;ylfu".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            let disp = hook.processTapCGEvent(type: .keyDown, keyCode: kc.keyCode, flags: [], isRepeat: false, userData: 0)
            #expect(disp == .passThrough)
        }

        let deadline1 = ContinuousClock.now + .seconds(1)
        while controller.wordBuffer.rawText != "l;ylfu" && ContinuousClock.now < deadline1 {
            Thread.sleep(forTimeInterval: 0.002)
        }
        #expect(controller.wordBuffer.rawText == "l;ylfu")

        // Shift+Delete arrives at CGEventTapHook first, then Carbon fires id=2 (manualConvert).
        // Pressing Delete (isPressed: true) must NOT fire prematurely while Delete is still down;
        // releasing Delete (isPressed: false / kEventHotKeyReleased) triggers conversion cleanly.
        let ctrlOpt: CGEventFlags = [.maskControl, .maskAlternate]
        let manualDisp = hook.processTapCGEvent(type: .keyDown, keyCode: 51, flags: [.maskShift], isRepeat: false, userData: 0)
        #expect(manualDisp == .passThrough)
        carbon.fire(id: 2, isPressed: true)
        Thread.sleep(forTimeInterval: 0.02)
        #expect(spy.recordedCalls().isEmpty)

        let manualUpDisp = hook.processTapCGEvent(type: .keyUp, keyCode: 51, flags: [.maskShift], isRepeat: false, userData: 0)
        #expect(manualUpDisp == .passThrough)
        carbon.fire(id: 2, isPressed: false)

        let deadline2 = ContinuousClock.now + .seconds(1)
        while spy.recordedCalls().isEmpty && ContinuousClock.now < deadline2 {
            Thread.sleep(forTimeInterval: 0.002)
        }
        #expect(spy.recordedCalls() == [.replaceWord(backspaceCount: 6, text: "สวัสดี")])
        #expect(tis.currentLanguage() == .thai)
        #expect(controller.wordBuffer.isEmpty)

        // Ctrl+Opt+Z arrives at CGEventTapHook, then Carbon fires id=3 (undoLastCorrection)
        let undoDisp = hook.processTapCGEvent(type: .keyDown, keyCode: 6, flags: ctrlOpt, isRepeat: false, userData: 0)
        #expect(undoDisp == .passThrough)
        carbon.fire(id: 3, isPressed: true)

        let deadline3 = ContinuousClock.now + .seconds(1)
        while spy.recordedCalls().count < 2 && ContinuousClock.now < deadline3 {
            Thread.sleep(forTimeInterval: 0.002)
        }
        #expect(spy.recordedCalls() == [
            .replaceWord(backspaceCount: 6, text: "สวัสดี"),
            .replaceWord(backspaceCount: 6, text: "l;ylfu"),
        ])
        #expect(tis.currentLanguage() == .english)

        // Ctrl+Opt+\ arrives at CGEventTapHook, then Carbon fires id=1 (cycleMode)
        let cycleDisp = hook.processTapCGEvent(type: .keyDown, keyCode: 42, flags: ctrlOpt, isRepeat: false, userData: 0)
        #expect(cycleDisp == .passThrough)
        carbon.fire(id: 1, isPressed: true)

        let deadline4 = ContinuousClock.now + .seconds(1)
        while controller.globalCorrectionMode == .manual && ContinuousClock.now < deadline4 {
            Thread.sleep(forTimeInterval: 0.002)
        }
        #expect(controller.globalCorrectionMode == .disabled)
    }

    @Test("Tier 5 Gap 7: Modifier-only PTT requires exact modifier match and ignores multi-modifier combos")
    func modifierOnlyPTTRequiresExactModifierMatch() {
        final class Log: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ s: String) { lock.withLock { items.append(s) } }
            func all() -> [String] { lock.withLock { items } }
        }

        // 1. keyCode == nil, Option-only PTT
        let log1 = Log()
        let registry1 = HotkeyRegistry(
            bindings: [.pushToTalk: HotkeyBinding(keyCode: nil, modifiers: [.option], isModifierOnly: true)],
            carbonBackend: nil
        )
        registry1.onPushToTalkDown = { log1.append("down") }
        registry1.onPushToTalkUp = { log1.append("up") }

        _ = registry1.processTapEvent(type: .flagsChanged, keyCode: 59, flags: [.maskControl], isARepeat: false)
        #expect(!registry1.pushToTalkActive)
        _ = registry1.processTapEvent(type: .flagsChanged, keyCode: 58, flags: [.maskControl, .maskAlternate], isARepeat: false)
        #expect(!registry1.pushToTalkActive)
        _ = registry1.processTapEvent(type: .flagsChanged, keyCode: 55, flags: [.maskCommand, .maskAlternate], isARepeat: false)
        #expect(!registry1.pushToTalkActive)

        // Exact Option alone starts PTT
        _ = registry1.processTapEvent(type: .flagsChanged, keyCode: 58, flags: [.maskAlternate], isARepeat: false)
        #expect(registry1.pushToTalkActive)
        _ = registry1.processTapEvent(type: .flagsChanged, keyCode: 58, flags: [], isARepeat: false)
        #expect(!registry1.pushToTalkActive)

        let deadline1 = ContinuousClock.now + .seconds(1)
        while log1.all().count < 2 && ContinuousClock.now < deadline1 {
            Thread.sleep(forTimeInterval: 0.002)
        }
        #expect(log1.all() == ["down", "up"])

        // 2. Specific keyCode (Right Option 61) also ignores Ctrl+Opt
        let log2 = Log()
        let registry2 = HotkeyRegistry(
            bindings: [.pushToTalk: HotkeyBinding(keyCode: 61, modifiers: [.option], isModifierOnly: true)],
            carbonBackend: nil
        )
        registry2.onPushToTalkDown = { log2.append("down") }
        registry2.onPushToTalkUp = { log2.append("up") }

        _ = registry2.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskControl, .maskAlternate], isARepeat: false)
        #expect(!registry2.pushToTalkActive)

        _ = registry2.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [.maskAlternate], isARepeat: false)
        #expect(registry2.pushToTalkActive)
        _ = registry2.processTapEvent(type: .flagsChanged, keyCode: 61, flags: [], isARepeat: false)
        #expect(!registry2.pushToTalkActive)

        let deadline2 = ContinuousClock.now + .seconds(1)
        while log2.all().count < 2 && ContinuousClock.now < deadline2 {
            Thread.sleep(forTimeInterval: 0.002)
        }
        #expect(log2.all() == ["down", "up"])
    }

    @Test("Tier 5 Gap 8: CorrectionUndoManager unlearns underlying word when correction has leading open punctuation")
    func undoLeadingOpenPunctuationCorrectionUnlearnsUnderlyingWord() throws {
        let thFilter = TrieFilter(words: ["สวัสดี"])
        let enFilter = TrieFilter(words: ["hello"])
        let spy = SpyTextInjector()
        let tis = MockInputSourceController(initialLanguage: .english)

        let controller = KeyPipelineController(
            injector: spy,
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
            englishFilter: enFilter
        )

        let mapper = LayoutMapper()
        for scalar in "Zl;ylfu ".unicodeScalars {
            if scalar == " " {
                _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode))
            } else {
                let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods))
            }
        }
        #expect(spy.recordedCalls() == [.replaceWord(backspaceCount: 7, text: "(สวัสดี")])
        #expect(tis.currentLanguage() == .thai)

        let undone = try controller.undoLastCorrection()
        #expect(undone?.replacementText == "(สวัสดี")
        #expect(tis.currentLanguage() == .english)

        // Underlying word "สวัสดี" must now be suppressed in thFilter
        thFilter.reset()
        for s in "สวัสดี".unicodeScalars {
            thFilter.appendScalar(s, allowError: true, composible: true)
        }
        #expect(!thFilter.isExactMatch)

        // Retyping "Zl;ylfu " must not auto-switch back to "(สวัสดี"
        let countBeforeRetype = spy.recordedCalls().count
        for scalar in "Zl;ylfu ".unicodeScalars {
            if scalar == " " {
                _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode))
            } else {
                let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods))
            }
        }
        #expect(spy.recordedCalls().count == countBeforeRetype)
    }

    @Test("Tier 5 Iter 2 Gap 1: CorrectionUndoManager unlearns underlying word for paired-delimiter corrections")
    func undoPairedDelimiterCorrectionUnlearnsUnderlyingWord() throws {
        let mapper = LayoutMapper()
        let cases: [(input: String, expectedCore: String)] = [
            ("(l;ylfi) ", "(สวัสดี)"),
            ("\"l;ylfi\" ", "\"สวัสดี\""),
            ("[l;ylfi] ", "[สวัสดี]"),
        ]

        for (input, expectedCore) in cases {
            let thFilter = TrieFilter(words: ["สวัสดี"])
            let enFilter = TrieFilter(words: ["hello"])
            let spy = SpyTextInjector()
            let tis = MockInputSourceController(initialLanguage: .english)
            let controller = KeyPipelineController(
                injector: spy,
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
                englishFilter: enFilter
            )

            func typeText(_ text: String) throws {
                for scalar in text.unicodeScalars {
                    if scalar == " " {
                        _ = try controller.processSimulatedKeyEvent(
                            RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)
                        )
                    } else {
                        let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                        let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                        _ = try controller.processSimulatedKeyEvent(
                            RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
                        )
                    }
                }
            }

            try typeText(input)
            #expect(spy.recordedCalls() == [.replaceWord(backspaceCount: input.unicodeScalars.count, text: expectedCore + " ")])
            #expect(tis.currentLanguage() == .thai)

            let undone = try controller.undoLastCorrection()
            #expect(undone?.replacementText == expectedCore)
            #expect(spy.recordedCalls() == [
                .replaceWord(backspaceCount: input.unicodeScalars.count, text: expectedCore + " "),
                .replaceWord(backspaceCount: input.unicodeScalars.count, text: input),
            ])
            #expect(tis.currentLanguage() == .english)

            thFilter.reset()
            for scalar in "สวัสดี".unicodeScalars {
                thFilter.appendScalar(scalar, allowError: true, composible: true)
            }
            #expect(!thFilter.isExactMatch)

            // Retyping the exact paired-delimiter input must not re-convert to Thai
            try typeText(input)
            #expect(spy.recordedCalls().count == 2)
            #expect(tis.currentLanguage() == .english)
        }
    }

    @Test("Tier 5 Iter 3 Gap 1: Paired-delimiter mid-word conversion + closing delimiter Undo restores full input, language, and unlearns word")
    func undoPairedDelimiterMidWordAndClosingDelimiterUnlearnsWord() throws {
        let mapper = LayoutMapper()
        let focusedCases: [(input: String, expectedCore: String, underlyingWord: String)] = [
            ("(l;ylfu)", "(สวัสดี)", "สวัสดี"),
            ("\"l;ylfu\"", "\"สวัสดี\"", "สวัสดี"),
            ("[4kKkwmp]", "[ภาษาไทย]", "ภาษาไทย"),
        ]

        // 1. Focused dictionary: full undo + unlearn + zero re-conversion on retype
        for (input, expectedCore, underlyingWord) in focusedCases {
            let thFilter = TrieFilter(words: ["สวัสดี", "ภาษาไทย"])
            let enFilter = TrieFilter(words: ["hello"])
            let spy = SpyTextInjector()
            let tis = MockInputSourceController(initialLanguage: .english)
            let controller = KeyPipelineController(
                injector: spy,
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
                englishFilter: enFilter
            )

            func typeAndTrackEditor(_ text: String, editor: inout String) throws {
                let translator = controller.translator
                for scalar in text.unicodeScalars {
                    let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                    let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                    let lang = tis.currentLanguage() ?? .english
                    let translated = translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: lang)!
                    editor.append(Character(translated.rawScalar))
                    let outcome = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
                    )
                    if case let .replace(_, _, replacement, trailing, bsCount, _) = outcome {
                        editor.removeLast(bsCount)
                        editor += replacement + trailing
                    }
                }
            }

            var editor = ""
            try typeAndTrackEditor(input, editor: &editor)
            #expect(editor == expectedCore)
            #expect(tis.currentLanguage() == .thai)

            let callsBeforeUndo = spy.recordedCalls().count
            let undone = try controller.undoLastCorrection()
            #expect(undone?.originalRawText == input)
            #expect(undone?.replacementText == expectedCore)
            #expect(undone?.originalLanguage == .english)
            #expect(undone?.targetLanguage == .thai)
            #expect(tis.currentLanguage() == .english)

            let undoCall = spy.recordedCalls().dropFirst(callsBeforeUndo).first
            #expect(undoCall == .replaceWord(backspaceCount: expectedCore.unicodeScalars.count, text: input))

            thFilter.reset()
            for scalar in underlyingWord.unicodeScalars {
                thFilter.appendScalar(scalar, allowError: true, composible: true)
            }
            #expect(!thFilter.isExactMatch)

            // Retyping the exact paired-delimiter input must not re-convert to Thai
            var retypedEditor = ""
            let callsBeforeRetype = spy.recordedCalls().count
            try typeAndTrackEditor(input, editor: &retypedEditor)
            #expect(retypedEditor == input)
            #expect(spy.recordedCalls().count == callsBeforeRetype)
            #expect(tis.currentLanguage() == .english)
        }

        // 2. Bundled default dictionaries: verify mid-word + closing delimiter undo + unlearn (including "[4kKkwmp]" multi-step "[ภาษ" -> "[ภาษาไทย]")
        let thWords = try WordlistLoader.loadDefaultThaiWords()
        let enWords = try WordlistLoader.loadDefaultEnglishWords()
        let prefixes = try WordlistLoader.loadDefaultEnglishPrefixes()
        for (input, expectedCore, underlyingWord) in focusedCases {
            let thFilter = TrieFilter(words: thWords)
            let enFilter = TrieFilter(words: enWords)
            let spy = SpyTextInjector()
            let tis = MockInputSourceController(initialLanguage: .english)
            let controller = KeyPipelineController(
                injector: spy,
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
                prefixWhitelist: prefixes
            )

            var editor = ""
            for scalar in input.unicodeScalars {
                let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                let lang = tis.currentLanguage() ?? .english
                let translated = controller.translator.translate(keyCode: kc.keyCode, modifiers: mods, currentLanguage: lang)!
                editor.append(Character(translated.rawScalar))
                let outcome = try controller.processSimulatedKeyEvent(
                    RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
                )
                if case let .replace(_, _, replacement, trailing, bsCount, _) = outcome {
                    editor.removeLast(bsCount)
                    editor += replacement + trailing
                }
            }
            #expect(editor == expectedCore)
            #expect(tis.currentLanguage() == .thai)

            let undone = try controller.undoLastCorrection()
            #expect(undone?.originalRawText == input)
            #expect(undone?.replacementText == expectedCore)
            #expect(undone?.originalLanguage == .english)
            #expect(tis.currentLanguage() == .english)
            #expect(spy.recordedCalls().last == .replaceWord(backspaceCount: expectedCore.unicodeScalars.count, text: input))

            thFilter.reset()
            for scalar in underlyingWord.unicodeScalars {
                thFilter.appendScalar(scalar, allowError: true, composible: true)
            }
            #expect(!thFilter.isExactMatch)

            if input != "[4kKkwmp]" {
                let callsBeforeRetype = spy.recordedCalls().count
                for scalar in input.unicodeScalars {
                    let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
                    let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                    _ = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
                    )
                }
                #expect(spy.recordedCalls().count == callsBeforeRetype)
                #expect(tis.currentLanguage() == .english)
            }
        }
    }

    @Test("Shift+Delete default converts post-space word, toggles back and forth, and stops at whitespace")
    func shiftDeletePostSpaceToggleAndWhitespaceBoundary() throws {
        #expect(HotkeyBinding.defaultManualConvert == HotkeyBinding(keyCode: 51, modifiers: [.shift], isModifierOnly: false))
        #expect(HotkeyBinding.defaultCycleMode == HotkeyBinding(keyCode: 42, modifiers: [.control, .option], isModifierOnly: false))
        #expect(!HotkeyRegistry.hasSystemShortcutConflict(.defaultManualConvert))
        #expect(!HotkeyRegistry.hasSystemShortcutConflict(.defaultCycleMode))

        let spy = SpyTextInjector()
        let tis = MockInputSourceController(initialLanguage: .english)
        let mockSecure = MockSecureInputChecker(isSecure: false)
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: tis,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                pasteboard: MockPasteboardAccessor(),
                secureInputChecker: mockSecure,
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: mockSecure,
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"]),
            globalCorrectionMode: .manual
        )
        let mapper = LayoutMapper()

        func typeText(_ text: String, layout: KeyboardLayoutID) throws {
            for scalar in text.unicodeScalars {
                if scalar == " " {
                    _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode))
                    continue
                }
                let kc = mapper.keyCode(for: scalar, in: layout)!
                let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods))
            }
        }

        // 1. Type "hello l;ylfu " in manual mode -> Shift+Delete converts ONLY "l;ylfu " (stopping at space before it)
        try typeText("hello l;ylfu ", layout: .usQwerty)
        #expect(controller.wordBuffer.isEmpty)
        #expect(controller.wordBuffer.hasSwitchableWord)

        let first = try controller.manualConvert()
        #expect(first?.original == "l;ylfu")
        #expect(first?.converted == "สวัสดี")
        #expect(first?.targetLanguage == .thai)
        #expect(tis.currentLanguage() == .thai)
        #expect(spy.recordedCalls().last == .replaceWord(backspaceCount: 7, text: "สวัสดี "))

        // 2. Press Shift+Delete again -> toggles back "สวัสดี " -> "l;ylfu "
        let second = try controller.manualConvert()
        #expect(second?.original == "สวัสดี")
        #expect(second?.converted == "l;ylfu")
        #expect(second?.targetLanguage == .english)
        #expect(tis.currentLanguage() == .english)
        #expect(spy.recordedCalls().last == .replaceWord(backspaceCount: 7, text: "l;ylfu "))

        // 3. Backspace removes the trailing space; Shift+Delete converts "l;ylfu" with 0 trailing spaces
        _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.backspaceKeyCode))
        let third = try controller.manualConvert()
        #expect(third?.converted == "สวัสดี")
        #expect(spy.recordedCalls().last == .replaceWord(backspaceCount: 6, text: "สวัสดี"))

        // 4. Starting a new word after space clears previous word so Shift+Delete never crosses whitespace
        try typeText(" ", layout: .thaiKedmanee)
        try typeText("้ำสสน", layout: .thaiKedmanee)
        let fourth = try controller.manualConvert()
        #expect(fourth?.original == "้ำสสน")
        #expect(fourth?.converted == "hello")
        #expect(fourth?.targetLanguage == .english)
        #expect(spy.recordedCalls().last == .replaceWord(backspaceCount: 5, text: "hello"))
    }

    @Test("Shift+Delete immediately after space auto-correction reverts word and language")
    func shiftDeleteRevertsSpaceAutoCorrection() throws {
        let spy = SpyTextInjector()
        let tis = MockInputSourceController(initialLanguage: .english)
        let mockSecure = MockSecureInputChecker(isSecure: false)
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: tis,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver()),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                pasteboard: MockPasteboardAccessor(),
                secureInputChecker: mockSecure,
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: mockSecure,
            thaiFilter: TrieFilter(words: ["สวัสดี"]),
            englishFilter: TrieFilter(words: ["hello"]),
            globalCorrectionMode: .automatic
        )
        let mapper = LayoutMapper()
        for scalar in "l;ylfu".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode))
        }
        _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode))
        #expect(tis.currentLanguage() == .thai)

        // Immediate Shift+Delete reverts "สวัสดี " back to "l;ylfu " and switches back to English
        let reverted = try controller.manualConvert()
        #expect(reverted?.original == "สวัสดี")
        #expect(reverted?.converted == "l;ylfu")
        #expect(reverted?.targetLanguage == .english)
        #expect(tis.currentLanguage() == .english)
        #expect(spy.recordedCalls().last == .replaceWord(backspaceCount: 7, text: "l;ylfu "))
    }

    @Test("Option B: AX word-before-caret fallback converts preceding word up to whitespace when buffer is empty")
    func axWordBeforeCaretFallbackStopsAtWhitespaceAndFailsClosed() throws {
        // Pure extraction checks
        let m1 = SystemAccessibilitySelecting.extractWordBeforeCaret(in: "hello l;ylfu", caretUTF16Location: 12)
        #expect(m1 == WordBeforeCaret(word: "l;ylfu", trailingSpaces: "", utf16Location: 6, utf16Length: 6))

        let m2 = SystemAccessibilitySelecting.extractWordBeforeCaret(in: "hello l;ylfu ", caretUTF16Location: 13)
        #expect(m2 == WordBeforeCaret(word: "l;ylfu", trailingSpaces: " ", utf16Location: 6, utf16Length: 7))

        // Never cross newline or tab
        #expect(SystemAccessibilitySelecting.extractWordBeforeCaret(in: "hello\n", caretUTF16Location: 6) == nil)
        #expect(SystemAccessibilitySelecting.extractWordBeforeCaret(in: "hello\t", caretUTF16Location: 6) == nil)
        #expect(SystemAccessibilitySelecting.extractWordBeforeCaret(in: "hello\n ", caretUTF16Location: 7) == nil)

        // Surrogate pair earlier in text preserves exact UTF-16 offset
        let withSurrogate = "\u{1D54B} l;ylfu"
        let m3 = SystemAccessibilitySelecting.extractWordBeforeCaret(in: withSurrogate, caretUTF16Location: (withSurrogate as NSString).length)
        #expect(m3 == WordBeforeCaret(word: "l;ylfu", trailingSpaces: "", utf16Location: 3, utf16Length: 6))

        // Full controller flow with empty buffer + AX document fallback
        final class MockWordAXClient: AccessibilitySelecting, @unchecked Sendable {
            private let lock = NSLock()
            var documentText: String
            var caretUTF16: Int
            var selectedText: String?
            var isSecure: Bool

            init(documentText: String, caretUTF16: Int, selectedText: String? = nil, isSecure: Bool = false) {
                self.documentText = documentText
                self.caretUTF16 = caretUTF16
                self.selectedText = selectedText
                self.isSecure = isSecure
            }

            func readSelectedText() -> String? {
                lock.withLock { selectedText }
            }

            func writeSelectedText(_ text: String) -> Bool {
                lock.withLock {
                    selectedText = text
                    return true
                }
            }

            func isFocusedElementSecure() -> Bool {
                lock.withLock { isSecure }
            }

            func readWordBeforeCaret() -> WordBeforeCaret? {
                lock.withLock {
                    guard !isSecure, selectedText == nil else { return nil }
                    return SystemAccessibilitySelecting.extractWordBeforeCaret(in: documentText, caretUTF16Location: caretUTF16)
                }
            }

            func replaceRange(utf16Location: Int, utf16Length: Int, expectedOriginal: String, with replacement: String) -> Bool {
                lock.withLock {
                    guard !isSecure, selectedText == nil, caretUTF16 == utf16Location + utf16Length else { return false }
                    let ns = documentText as NSString
                    guard utf16Location + utf16Length <= ns.length else { return false }
                    guard ns.substring(with: NSRange(location: utf16Location, length: utf16Length)) == expectedOriginal else {
                        return false
                    }
                    documentText = ns.replacingCharacters(in: NSRange(location: utf16Location, length: utf16Length), with: replacement)
                    caretUTF16 = utf16Location + (replacement as NSString).length
                    return true
                }
            }
        }

        let ax = MockWordAXClient(documentText: "hello l;ylfu ", caretUTF16: 13)
        let tis = MockInputSourceController(initialLanguage: .english)
        let mockSecure = MockSecureInputChecker(isSecure: false)
        let textEditStore = PerAppRuleStore(workspaceObserver: MockWorkspaceObserver(frontmost: "com.apple.TextEdit"))
        textEditStore.startObserving()
        defer { textEditStore.stopObserving() }
        let controller = KeyPipelineController(
            injector: SpyTextInjector(),
            inputSourceController: tis,
            perAppRuleStore: textEditStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: ax,
                pasteboard: MockPasteboardAccessor(),
                secureInputChecker: mockSecure,
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: mockSecure
        )

        // Buffer is completely empty (e.g. user clicked cursor at end of older text)
        #expect(controller.wordBuffer.isEmpty)
        #expect(!controller.wordBuffer.hasSwitchableWord)

        let res1 = try controller.manualConvert()
        #expect(res1?.original == "l;ylfu")
        #expect(res1?.converted == "สวัสดี")
        #expect(res1?.targetLanguage == .thai)
        #expect(ax.documentText == "hello สวัสดี ")
        #expect(tis.currentLanguage() == .thai)

        // Pressing Shift+Delete again right there toggles it back via AX word-before-caret
        let res2 = try controller.manualConvert()
        #expect(res2?.converted == "l;ylfu")
        #expect(ax.documentText == "hello l;ylfu ")
        #expect(tis.currentLanguage() == .english)

        // Secure field must fail closed
        ax.isSecure = true
        let resSecure = try controller.manualConvert()
        #expect(resSecure == nil)
        #expect(ax.documentText == "hello l;ylfu ")
    }

    @Test("Live bug fix: Shift+Delete on เนนเสำ in browser/Electron replaces via CGEvent without AX highlight and toggles cleanly")
    func shiftDeleteOnBrowserAndSilentAXFallbackReplacesWithoutHighlight() throws {
        final class TrackingAXClient: AccessibilitySelecting, @unchecked Sendable {
            private let lock = NSLock()
            var documentText: String
            var caretUTF16: Int
            var selectedText: String?
            var allowRangeWrite: Bool
            var allowSelectedWrite: Bool
            private(set) var replaceRangeCallCount = 0
            private(set) var tryReplaceTrailingCallCount = 0

            init(
                documentText: String,
                caretUTF16: Int,
                selectedText: String? = nil,
                allowRangeWrite: Bool = false,
                allowSelectedWrite: Bool = false
            ) {
                self.documentText = documentText
                self.caretUTF16 = caretUTF16
                self.selectedText = selectedText
                self.allowRangeWrite = allowRangeWrite
                self.allowSelectedWrite = allowSelectedWrite
            }

            func readSelectedText() -> String? {
                lock.withLock { selectedText }
            }

            func writeSelectedText(_ text: String) -> Bool {
                lock.withLock {
                    guard allowSelectedWrite else { return false }
                    selectedText = text
                    return true
                }
            }

            func isFocusedElementSecure() -> Bool {
                false
            }

            func tryReplaceTrailingText(_ expectedOriginal: String, with replacement: String) -> Bool {
                lock.withLock {
                    tryReplaceTrailingCallCount += 1
                    return allowRangeWrite
                }
            }

            func readWordBeforeCaret() -> WordBeforeCaret? {
                lock.withLock {
                    guard selectedText == nil else { return nil }
                    return SystemAccessibilitySelecting.extractWordBeforeCaret(
                        in: documentText,
                        caretUTF16Location: caretUTF16
                    )
                }
            }

            func replaceRange(utf16Location: Int, utf16Length: Int, expectedOriginal: String, with replacement: String) -> Bool {
                lock.withLock {
                    replaceRangeCallCount += 1
                    return allowRangeWrite
                }
            }
        }

        // 1. Browser (Brave): already-typed "เนนเสำ" (buffer empty) -> NEVER attempts AX range highlight, replaces via 6 backspaces + "google", and repeats toggle!
        let braveText = "สวัสดี เนนเสำ"
        let braveAX = TrackingAXClient(
            documentText: braveText,
            caretUTF16: (braveText as NSString).length,
            allowRangeWrite: false
        )
        let braveSpy = SpyTextInjector()
        let braveTIS = MockInputSourceController(initialLanguage: .thai)
        let braveStore = PerAppRuleStore(workspaceObserver: MockWorkspaceObserver(frontmost: "com.brave.Browser"))
        braveStore.startObserving()
        defer { braveStore.stopObserving() }
        let mockSecure = MockSecureInputChecker(isSecure: false)

        let braveController = KeyPipelineController(
            injector: braveSpy,
            inputSourceController: braveTIS,
            perAppRuleStore: braveStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: braveAX,
                pasteboard: MockPasteboardAccessor(),
                secureInputChecker: mockSecure,
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: mockSecure
        )

        #expect(braveController.wordBuffer.isEmpty)
        let converted = try braveController.manualConvert()
        #expect(converted?.original == "เนนเสำ")
        #expect(converted?.converted == "google")
        #expect(converted?.targetLanguage == .english)
        #expect(braveAX.replaceRangeCallCount == 0)
        #expect(braveAX.tryReplaceTrailingCallCount == 0)
        #expect(braveSpy.recordedCalls() == [.replaceWord(backspaceCount: 6, text: "google")])
        #expect(braveTIS.currentLanguage() == .english)

        // Pressing Shift+Delete again immediately toggles "google" back to "เนนเสำ"
        let toggledBack = try braveController.manualConvert()
        #expect(toggledBack?.original == "google")
        #expect(toggledBack?.converted == "เนนเสำ")
        #expect(toggledBack?.targetLanguage == .thai)
        #expect(braveAX.replaceRangeCallCount == 0)
        #expect(braveAX.tryReplaceTrailingCallCount == 0)
        #expect(braveSpy.recordedCalls() == [
            .replaceWord(backspaceCount: 6, text: "google"),
            .replaceWord(backspaceCount: 6, text: "เนนเสำ"),
        ])
        #expect(braveTIS.currentLanguage() == .thai)

        // 2. TextEdit (preferAXRangeReplacement == true) when AX range write fails (e.g. rejected silent no-op): falls back cleanly to CGEventPost!
        let fallbackAX = TrackingAXClient(
            documentText: "เนนเสำ ",
            caretUTF16: ("เนนเสำ " as NSString).length,
            allowRangeWrite: false
        )
        let fallbackSpy = SpyTextInjector()
        let fallbackTIS = MockInputSourceController(initialLanguage: .thai)
        let textEditStore = PerAppRuleStore(workspaceObserver: MockWorkspaceObserver(frontmost: "com.apple.TextEdit"))
        textEditStore.startObserving()
        defer { textEditStore.stopObserving() }

        let fallbackController = KeyPipelineController(
            injector: fallbackSpy,
            inputSourceController: fallbackTIS,
            perAppRuleStore: textEditStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: fallbackAX,
                pasteboard: MockPasteboardAccessor(),
                secureInputChecker: mockSecure,
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: mockSecure
        )

        let fallbackResult = try fallbackController.manualConvert()
        #expect(fallbackResult?.original == "เนนเสำ")
        #expect(fallbackResult?.converted == "google")
        #expect(fallbackResult?.targetLanguage == .english)
        #expect(fallbackAX.replaceRangeCallCount == 1)
        #expect(fallbackAX.tryReplaceTrailingCallCount == 0)
        #expect(fallbackSpy.recordedCalls() == [.replaceWord(backspaceCount: 7, text: "google ")])
        #expect(fallbackTIS.currentLanguage() == .english)

        // 3. Highlighted selection where AX writeSelectedText fails/silent-no-ops -> falls back to tagged pasteboard Cmd+C/Cmd+V!
        let selPB = MockPasteboardAccessor(initialClipboard: "keep-my-clipboard")
        selPB.copiedTextToSimulate = "เนนเสำ"
        let selAX = TrackingAXClient(
            documentText: "เนนเสำ",
            caretUTF16: 6,
            selectedText: "เนนเสำ",
            allowSelectedWrite: false
        )
        let selTIS = MockInputSourceController(initialLanguage: .thai)
        let selConverter = SelectionConverter(
            axClient: selAX,
            pasteboard: selPB,
            secureInputChecker: mockSecure,
            pollInterval: .zero,
            pollTimeout: .milliseconds(10),
            restoreDelay: .zero
        )
        let selResult = try selConverter.convertActiveSelection(
            currentLanguage: .thai,
            inputSourceController: selTIS
        )
        #expect(selResult?.original == "เนนเสำ")
        #expect(selResult?.converted == "google")
        #expect(selResult?.targetLanguage == .english)
        #expect(selResult?.method == .pasteboardFallback)
        #expect(selPB.copyCount == 1)
        #expect(selPB.pasteCount == 1)
        #expect(selPB.writtenStrings == ["google"])
        #expect(selPB.restoreAttempted)
        #expect(selPB.readString() == "keep-my-clipboard")
        #expect(selTIS.currentLanguage() == .english)

        // 4. Ambiguous/aborted AX write outcome (.abortedDoNotFallback) must NEVER fire speculative backspaces or flip TIS!
        final class AbortingAXClient: AccessibilitySelecting, @unchecked Sendable {
            func readSelectedText() -> String? { nil }
            func writeSelectedText(_ text: String) -> Bool { false }
            func readWordBeforeCaret() -> WordBeforeCaret? {
                WordBeforeCaret(word: "เนนเสำ", trailingSpaces: "", utf16Location: 0, utf16Length: 6)
            }
            func replaceRangeOutcome(
                utf16Location: Int,
                utf16Length: Int,
                expectedOriginal: String,
                with replacement: String
            ) -> AXRangeReplacementOutcome {
                .abortedDoNotFallback
            }
        }
        let abortSpy = SpyTextInjector()
        let abortTIS = MockInputSourceController(initialLanguage: .thai)
        let abortStore = PerAppRuleStore(workspaceObserver: MockWorkspaceObserver(frontmost: "com.apple.TextEdit"))
        abortStore.startObserving()
        defer { abortStore.stopObserving() }
        let abortController = KeyPipelineController(
            injector: abortSpy,
            inputSourceController: abortTIS,
            perAppRuleStore: abortStore,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            selectionConverter: SelectionConverter(
                axClient: AbortingAXClient(),
                pasteboard: MockPasteboardAccessor(),
                secureInputChecker: mockSecure,
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: mockSecure
        )
        let abortResult = try abortController.manualConvert()
        #expect(abortResult == nil)
        #expect(abortSpy.recordedCalls().isEmpty)
        #expect(abortTIS.currentLanguage() == .thai)

        // 5. Uncertain AX selected-text write (.abortedDoNotFallback) must NEVER trigger pasteboard Cmd+C/Cmd+V!
        final class UncertainSelectedWriteAXClient: AccessibilitySelecting, @unchecked Sendable {
            func readSelectedText() -> String? { "เนนเสำ" }
            func writeSelectedText(_ text: String) -> Bool { false }
            func writeSelectedTextOutcome(_ text: String) -> AXRangeReplacementOutcome { .abortedDoNotFallback }
        }
        let abortSelPB = MockPasteboardAccessor(initialClipboard: "untouched")
        abortSelPB.copiedTextToSimulate = "เนนเสำ"
        let abortSelTIS = MockInputSourceController(initialLanguage: .thai)
        let abortSelConv = SelectionConverter(
            axClient: UncertainSelectedWriteAXClient(),
            pasteboard: abortSelPB,
            secureInputChecker: mockSecure,
            pollInterval: .zero,
            pollTimeout: .milliseconds(10),
            restoreDelay: .zero
        )
        let abortSelRes = try abortSelConv.convertActiveSelection(
            currentLanguage: .thai,
            inputSourceController: abortSelTIS
        )
        #expect(abortSelRes == nil)
        #expect(abortSelPB.copyCount == 0)
        #expect(abortSelPB.pasteCount == 0)
        #expect(abortSelTIS.currentLanguage() == .thai)
    }

    @Test("Live bug fix: Paced CGEvent injector defaults, TIS duplicate/rapid self-switch suppression, and Shift+Delete repeat consumption")
    func pacedInjectorDefaultsAndRapidTISNotificationDedup() throws {
        // 1. Live SystemSyntheticEventPoster enables backspace pacing; mock posters default to .zero for fast unit tests.
        let liveInjector = TaggedCGEventInjector()
        #expect(liveInjector.preBackspaceSettleDelay > .zero)
        #expect(liveInjector.keyHoldDelay > .zero)
        #expect(liveInjector.interBackspaceDelay > .zero)
        #expect(liveInjector.postBackspaceSettleDelay > .zero)
        #expect(liveInjector.postTextSettleDelay > .zero)

        let mockPoster = SpySyntheticEventPoster()
        let testInjector = TaggedCGEventInjector(poster: mockPoster, clipboard: MockClipboardProvider(), pasteRestoreDelay: .zero)
        #expect(testInjector.preBackspaceSettleDelay == .zero)
        #expect(testInjector.interBackspaceDelay == .zero)
        try testInjector.replaceWord(backspaceCount: 6, text: "google")
        let posted = mockPoster.postedEvents()
        #expect(posted.count == 14) // 6 * (down+up) backspaces + 1 * (down+up) "google"

        // 2. Duplicate macOS TIS notifications and rapid EN<->TH self-switches must NOT trigger externalLanguageChange.
        let kedmanee = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.Thai", primaryLanguage: "th")
        let abc = TISInputSourceDescriptor(sourceID: "com.apple.keylayout.ABC", primaryLanguage: "en")
        let backend = MockTISSystemBackend(sources: [kedmanee, abc], current: kedmanee)
        let clock = TestManualClock()
        let tis = TISInputSourceController(backend: backend, selfNotificationWindow: .milliseconds(400), clock: { clock.now() })
        final class ExternalEvents: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Language?] = []
            func append(_ v: Language?) { lock.withLock { values.append(v) } }
            func all() -> [Language?] { lock.withLock { values } }
        }
        let external = ExternalEvents()
        tis.onExternalLanguageChange = { external.append($0) }
        tis.startObserving()
        defer { tis.stopObserving() }

        try tis.selectLanguage(.english)
        clock.advance(by: .milliseconds(10))
        backend.triggerSourceChangeNotification(newCurrent: abc)
        clock.advance(by: .milliseconds(15))
        // Duplicate macOS notification for the same self-switch must remain suppressed!
        backend.triggerSourceChangeNotification(newCurrent: abc)
        #expect(external.all().isEmpty)

        // Rapid toggle back to Thai followed by delayed English notification stays suppressed and preserves cached .thai!
        clock.advance(by: .milliseconds(20))
        try tis.selectLanguage(.thai)
        clock.advance(by: .milliseconds(5))
        backend.triggerSourceChangeNotification(newCurrent: abc)
        #expect(external.all().isEmpty)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        clock.advance(by: .milliseconds(10))
        backend.triggerSourceChangeNotification(newCurrent: kedmanee)
        #expect(external.all().isEmpty)
        #expect(tis.cachedOrCurrentLanguage() == .thai)

        // After the window expires, a genuine external switch fires normally.
        clock.advance(by: .milliseconds(450))
        backend.triggerSourceChangeNotification(newCurrent: abc)
        #expect(external.all() == [.english])
    }

    @Test("Live bug fix: Shift+Delete fires on kEventHotKeyReleased and iTerm2 uses scalar backspaces for rapid google <-> เนนเสำ toggling")
    func manualConvertReleaseTriggerAndITermScalarBackspaceToggle() throws {
        let spy = SpyTextInjector()
        let tis = MockInputSourceController(initialLanguage: .thai)
        let workspace = MockWorkspaceObserver(frontmost: "com.googlecode.iterm2")
        let store = PerAppRuleStore(workspaceObserver: workspace)
        let carbon = MockCarbonHotKeyBackend()
        let hotkeys = HotkeyRegistry(carbonBackend: carbon)
        let controller = KeyPipelineController(
            injector: spy,
            inputSourceController: tis,
            perAppRuleStore: store,
            hotkeyRegistry: hotkeys,
            selectionConverter: SelectionConverter(
                axClient: MockRangeAccessibilitySelector(supportsRangeReplacement: false),
                pasteboard: MockPasteboardAccessor(),
                pollInterval: .zero,
                pollTimeout: .zero,
                restoreDelay: .zero
            ),
            trustChecker: StubAccessibilityTrustChecker(trusted: false),
            secureInputChecker: MockSecureInputChecker(isSecure: false),
            thaiFilter: TrieFilter(words: ["สวัสดี", "ครับ"]),
            englishFilter: TrieFilter(words: ["google", "hello"]),
            globalCorrectionMode: .manual
        )

        try controller.start()
        defer { controller.stop() }
        #expect(store.resolvedDeletionGranularity(for: "com.googlecode.iterm2") == .unicodeScalar)

        let mapper = LayoutMapper()
        let hook = CGEventTapHook(
            wakeSignal: controller.wakeSignal,
            recoveryCoordinator: controller.recoveryCoordinator,
            hotkeyRegistry: hotkeys,
            secureInputChecker: MockSecureInputChecker(isSecure: false)
        )
        for scalar in "เนนเสำ".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .thaiKedmanee)!
            let flags: CGEventFlags = kc.isShifted ? [.maskShift] : []
            #expect(hook.processTapCGEvent(type: .keyDown, keyCode: kc.keyCode, flags: flags, isRepeat: false, userData: 0) == .passThrough)
        }
        let bufDeadline = ContinuousClock.now + .seconds(1)
        while controller.wordBuffer.rawText != "เนนเสำ" && ContinuousClock.now < bufDeadline {
            Thread.sleep(forTimeInterval: 0.002)
        }
        #expect(controller.wordBuffer.rawText == "เนนเสำ")

        // 10 rapid Shift+Delete presses while holding Shift:
        // - keyDown / kEventHotKeyPressed must NEVER fire early
        // - keyUp / kEventHotKeyReleased fires exact 6-scalar backspaces in BOTH directions!
        var expectedCalls: [SpyTextInjector.Call] = []
        for step in 0..<10 {
            #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 51, flags: [.maskShift], isRepeat: false, userData: 0) == .passThrough)
            carbon.fire(id: 2, isPressed: true)
            #expect(spy.recordedCalls().count == step)

            #expect(hook.processTapCGEvent(type: .keyUp, keyCode: 51, flags: [.maskShift], isRepeat: false, userData: 0) == .passThrough)
            carbon.fire(id: 2, isPressed: false)

            let nextText = (step % 2 == 0) ? "google" : "เนนเสำ"
            expectedCalls.append(.replaceWord(backspaceCount: 6, text: nextText))

            let deadline = ContinuousClock.now + .seconds(1)
            while spy.recordedCalls().count < step + 1 && ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.002)
            }
            #expect(spy.recordedCalls().count == step + 1)
        }
        #expect(spy.recordedCalls() == expectedCalls)
    }

    @Test("Live bug fix: CGEvent replacement switches TIS input source before posting backspaces so fast mid-word tails do not leak")
    func switchesTISBeforeInjectingBackspaces() throws {
        final class OrderRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [String] = []
            func record(_ item: String) { lock.withLock { events.append(item) } }
            func all() -> [String] { lock.withLock { events } }
        }
        final class OrderedInjector: TextInjecting, @unchecked Sendable {
            let recorder: OrderRecorder
            init(_ recorder: OrderRecorder) { self.recorder = recorder }
            func replaceWord(backspaceCount: Int, text: String) throws {
                recorder.record("inject:\(backspaceCount):\(text)")
            }
            func typeDiff(backspaceCount: Int, appendText: String) throws {}
            func pasteText(_ text: String) throws {}
        }
        final class OrderedTIS: InputSourceControlling, @unchecked Sendable {
            private let lock = NSLock()
            private var lang: Language = .english
            let recorder: OrderRecorder
            var onExternalLanguageChange: (@Sendable (Language?) -> Void)?
            init(_ recorder: OrderRecorder) { self.recorder = recorder }
            func startObserving() {}
            func stopObserving() {}
            func currentLanguage() -> Language? { lock.withLock { lang } }
            func cachedOrCurrentLanguage() -> Language? { currentLanguage() }
            func selectLanguage(_ language: Language) throws {
                lock.withLock { lang = language }
                recorder.record("tis:\(language.rawValue)")
            }
            func selectLanguageFromWorker(_ language: Language, isCancelled: @escaping @Sendable () -> Bool) throws {
                try selectLanguage(language)
            }
            func installedRequiredLanguages() -> (thai: Bool, english: Bool) { (true, true) }
        }

        let recorder = OrderRecorder()
        let injector = OrderedInjector(recorder)
        let tis = OrderedTIS(recorder)
        let controller = KeyPipelineController(
            injector: injector,
            inputSourceController: tis,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver(frontmost: "com.googlecode.iterm2")),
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
            thaiFilter: TrieFilter(words: ["สวัสดี", "แล้ว"]),
            englishFilter: TrieFilter(words: ["hello"]),
            globalCorrectionMode: .automatic
        )

        let mapper = LayoutMapper()
        for scalar in "l;ylfu".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            _ = try controller.processSimulatedKeyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode))
        }
        let events = recorder.all()
        #expect(events.count >= 2)
        #expect(events[0] == "tis:thai")
        #expect(events[1].hasPrefix("inject:"))
    }

    @Test("Codex review remediation: async worker TIS switch completes before replay reposts, and undo rollback restores live active language")
    func asyncWorkerTISWaitsBeforeReplayAndUndoRollbackUsesLiveLanguage() throws {
        // 1. Async worker TIS switch: replay repost must wait until async TIS completes.
        final class Timeline: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ s: String) { lock.withLock { items.append(s) } }
            func all() -> [String] { lock.withLock { items } }
        }
        final class AsyncMockTIS: InputSourceControlling, @unchecked Sendable {
            private let cond = NSCondition()
            private var pending = false
            private var lang: Language = .english
            let timeline: Timeline
            init(_ timeline: Timeline) { self.timeline = timeline }
            func currentLanguage() -> Language? { cond.lock(); defer { cond.unlock() }; return lang }
            func cachedOrCurrentLanguage() -> Language? { currentLanguage() }
            func selectLanguage(_ language: Language) throws {
                cond.lock(); lang = language; cond.unlock()
                timeline.append("tis-sync:\(language.rawValue)")
            }
            func selectLanguageFromWorker(_ language: Language, isCancelled: @escaping @Sendable () -> Bool) throws {
                cond.lock()
                pending = true
                cond.unlock()
                timeline.append("tis-queued:\(language.rawValue)")
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(15)) {
                    self.cond.lock()
                    self.lang = language
                    self.timeline.append("tis-completed:\(language.rawValue)")
                    self.pending = false
                    self.cond.broadcast()
                    self.cond.unlock()
                }
            }
            @discardableResult
            func waitForPendingWorkerSwitch(timeout: Duration, isCancelled: @escaping @Sendable () -> Bool) -> Bool {
                let deadline = ContinuousClock.now + timeout
                cond.lock()
                defer { cond.unlock() }
                while pending && !isCancelled() {
                    let rem = deadline - ContinuousClock.now
                    guard rem > .zero else { break }
                    let comps = min(rem, .milliseconds(2)).components
                    let secs = Double(comps.seconds) + Double(comps.attoseconds) / 1e18
                    if secs <= 0 { break }
                    cond.wait(until: Date(timeIntervalSinceNow: secs))
                }
                return !pending
            }
            func installedRequiredLanguages() -> (thai: Bool, english: Bool) { (true, true) }
        }
        final class RecordingPoster: SyntheticEventPosting, @unchecked Sendable {
            let timeline: Timeline
            init(_ timeline: Timeline) { self.timeline = timeline }
            func postKeyEvent(virtualKey: CGKeyCode, keyDown: Bool, flags: CGEventFlags, userData: Int64) throws {
                if keyDown && userData == SyntheticEventTag.recoveryReplay {
                    timeline.append("replay-post:\(virtualKey)")
                }
            }
            func postUnicodeEvent(utf16Units: [UniChar], keyDown: Bool, userData: Int64) throws {}
        }

        let timeline = Timeline()
        let asyncTIS = AsyncMockTIS(timeline)
        let replayPoster = RecordingPoster(timeline)
        let injector = TaggedCGEventInjector(poster: replayPoster, clipboard: MockClipboardProvider(), pasteRestoreDelay: .zero)
        let controller = KeyPipelineController(
            injector: injector,
            inputSourceController: asyncTIS,
            perAppRuleStore: PerAppRuleStore(workspaceObserver: MockWorkspaceObserver(frontmost: "com.googlecode.iterm2")),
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
            englishFilter: TrieFilter(words: ["hello"]),
            globalCorrectionMode: .automatic
        )
        try controller.start()
        defer { controller.stop() }

        let mapper = LayoutMapper()
        for scalar in "l;ylfu".unicodeScalars {
            let kc = mapper.keyCode(for: scalar, in: .usQwerty)!
            controller.wakeSignal.enqueue(.keyEvent(RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode)))
        }
        // Enqueue a buffered replay key right behind the replacement on the worker queue
        controller.wakeSignal.enqueue(.replayEvents([RawKeyEvent(kind: .keyDown, keyCode: 41)], resetBufferFirst: false))

        let waitDeadline = ContinuousClock.now + .seconds(1)
        while !timeline.all().contains("replay-post:41") && ContinuousClock.now < waitDeadline {
            Thread.sleep(forTimeInterval: 0.002)
        }
        let seq = timeline.all()
        let completedIdx = seq.firstIndex(of: "tis-completed:thai")
        let replayIdx = seq.firstIndex(of: "replay-post:41")
        #expect(completedIdx != nil)
        #expect(replayIdx != nil)
        if let c = completedIdx, let r = replayIdx {
            #expect(c < r)
        }

        // 2. Undo rollback restores the active language captured right before undo, not stale record.targetLanguage.
        struct UndoFail: Error {}
        final class FailingInjector: TextInjecting, @unchecked Sendable {
            func replaceWord(backspaceCount: Int, text: String) throws { throw UndoFail() }
            func typeDiff(backspaceCount: Int, appendText: String) throws {}
            func pasteText(_ text: String) throws {}
        }
        let liveTIS = MockInputSourceController(initialLanguage: .english)
        let undo = CorrectionUndoManager()
        undo.recordCorrection(CorrectionRecord(
            originalRawText: "l;ylfu",
            replacementText: "สวัสดี",
            originalLanguage: .english,
            targetLanguage: .thai
        ))
        // User manually switched back to .english before invoking undo; failing injector must keep .english, NOT switch to stale .thai!
        #expect(throws: UndoFail.self) {
            try undo.undoLastCorrection(injector: FailingInjector(), inputSourceController: liveTIS)
        }
        #expect(liveTIS.currentLanguage() == .english)

        // 3. AX undo that already committed text must NOT restore lastCorrection if subsequent TIS selectLanguage throws.
        final class FailingTIS: InputSourceControlling, @unchecked Sendable {
            func currentLanguage() -> Language? { .thai }
            func selectLanguage(_ language: Language) throws { throw UndoFail() }
            func installedRequiredLanguages() -> (thai: Bool, english: Bool) { (true, true) }
        }
        let axUndo = CorrectionUndoManager()
        axUndo.recordCorrection(CorrectionRecord(
            originalRawText: "l;ylfu",
            replacementText: "สวัสดี",
            originalLanguage: .english,
            targetLanguage: .thai
        ))
        let axRange = MockRangeAccessibilitySelector(fullText: "สวัสดี", supportsRangeReplacement: true)
        #expect(throws: UndoFail.self) {
            try axUndo.undoLastCorrection(
                injector: SpyTextInjector(),
                inputSourceController: FailingTIS(),
                axClient: axRange,
                preferAXRangeReplacement: true
            )
        }
        #expect(axRange.fullText == "l;ylfu")
        #expect(axUndo.peekLastCorrection() == nil)
    }

    @Test("M1.85 F13: SystemModifierKeyStateChecker decodes NX_DEVICE*KEYMASK for all 9 modifier keys and Right Option PTT")
    func systemModifierKeyStateCheckerDeviceMasksAndRightOptionPTT() {
        let cases: [(left: UInt16, right: UInt16, agg: UInt64, leftBit: UInt64, rightBit: UInt64)] = [
            (59, 62, CGEventFlags.maskControl.rawValue, 0x0000_0001, 0x0000_2000),
            (56, 60, CGEventFlags.maskShift.rawValue, 0x0000_0002, 0x0000_0004),
            (55, 54, CGEventFlags.maskCommand.rawValue, 0x0000_0008, 0x0000_0010),
            (58, 61, CGEventFlags.maskAlternate.rawValue, 0x0000_0020, 0x0000_0040),
        ]

        for entry in cases {
            let leftOnly = CGEventFlags(rawValue: entry.agg | entry.leftBit)
            let rightOnly = CGEventFlags(rawValue: entry.agg | entry.rightBit)
            let both = CGEventFlags(rawValue: entry.agg | entry.leftBit | entry.rightBit)
            let aggregateOnly = CGEventFlags(rawValue: entry.agg)

            #expect(SystemModifierKeyStateChecker.modifierKeyPressed(keyCode: entry.left, in: leftOnly) == true)
            #expect(SystemModifierKeyStateChecker.modifierKeyPressed(keyCode: entry.right, in: leftOnly) == false)
            #expect(SystemModifierKeyStateChecker.modifierKeyPressed(keyCode: entry.right, in: rightOnly) == true)
            #expect(SystemModifierKeyStateChecker.modifierKeyPressed(keyCode: entry.left, in: rightOnly) == false)
            #expect(SystemModifierKeyStateChecker.modifierKeyPressed(keyCode: entry.left, in: both) == true)
            #expect(SystemModifierKeyStateChecker.modifierKeyPressed(keyCode: entry.right, in: both) == true)
            #expect(SystemModifierKeyStateChecker.modifierKeyPressed(keyCode: entry.left, in: []) == false)
            #expect(SystemModifierKeyStateChecker.modifierKeyPressed(keyCode: entry.right, in: aggregateOnly) == true)

            #expect(SystemModifierKeyStateChecker.tapEventModifierKeyPressed(keyCode: entry.left, in: leftOnly) == true)
            #expect(SystemModifierKeyStateChecker.tapEventModifierKeyPressed(keyCode: entry.right, in: leftOnly) == false)
            #expect(SystemModifierKeyStateChecker.tapEventModifierKeyPressed(keyCode: entry.right, in: rightOnly) == true)
            #expect(SystemModifierKeyStateChecker.tapEventModifierKeyPressed(keyCode: entry.left, in: rightOnly) == false)
            #expect(SystemModifierKeyStateChecker.tapEventModifierKeyPressed(keyCode: entry.right, in: aggregateOnly) == nil)
            #expect(SystemModifierKeyStateChecker.tapEventModifierKeyPressed(keyCode: entry.right, in: []) == false)
        }

        // Fn key (63)
        #expect(SystemModifierKeyStateChecker.modifierKeyPressed(keyCode: 63, in: .maskSecondaryFn) == true)
        #expect(SystemModifierKeyStateChecker.modifierKeyPressed(keyCode: 63, in: []) == false)
        #expect(SystemModifierKeyStateChecker.tapEventModifierKeyPressed(keyCode: 63, in: .maskSecondaryFn) == true)
        #expect(SystemModifierKeyStateChecker.tapEventModifierKeyPressed(keyCode: 63, in: []) == false)

        // Non-modifier key returns nil
        #expect(SystemModifierKeyStateChecker.modifierKeyPressed(keyCode: 49, in: .maskAlternate) == nil)
        #expect(SystemModifierKeyStateChecker.tapEventModifierKeyPressed(keyCode: 49, in: .maskAlternate) == nil)

        // HotkeyRegistry with real SystemModifierKeyStateChecker activates on 0x00080040 (61) and ignores 0x00080020 (58)
        final class EventLog: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ value: String) { lock.withLock { items.append(value) } }
            func all() -> [String] { lock.withLock { items } }
        }

        let log = EventLog()
        let registry = HotkeyRegistry(
            bindings: [.pushToTalk: .defaultPushToTalk],
            carbonBackend: nil,
            modifierKeyStateChecker: SystemModifierKeyStateChecker(),
            modifierHoldThreshold: .zero
        )
        registry.onPushToTalkDown = { log.append("down") }
        registry.onPushToTalkUp = { log.append("up") }

        let leftOptFlags = CGEventFlags(rawValue: 0x0008_0020)
        let rightOptFlags = CGEventFlags(rawValue: 0x0008_0040)

        // Left Option (58) does not trigger Right Option PTT
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 58, flags: leftOptFlags, isARepeat: false)
        #expect(!registry.pushToTalkActive)

        // Buggy/mismatched keyCode 61 with Left Option device bit must not trigger
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: leftOptFlags, isARepeat: false)
        #expect(!registry.pushToTalkActive)

        // Genuine Right Option press (61 + 0x00080040) triggers PTT
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: rightOptFlags, isARepeat: false)
        #expect(registry.pushToTalkActive)

        // Releasing Right Option while Left Option remains held (0x00080020) ends PTT
        _ = registry.processTapEvent(type: .flagsChanged, keyCode: 61, flags: leftOptFlags, isARepeat: false)
        #expect(!registry.pushToTalkActive)

        let deadline = ContinuousClock.now + .seconds(1)
        while log.all().count < 2 && ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.002)
        }
        #expect(log.all() == ["down", "up"])
    }

    @Test("M1.85 F12: KeyPipelineController stages Shift+Delete, rejects toggle-back/backspace, promotes on 2nd confirmation, and unlearns on Undo")
    func autoLearnKeyPipelineLifecycle() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-kp-autolearn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let thDict = try UserDictionary(fileURL: tempDir.appendingPathComponent("user.th.txt"))
        let enDict = try UserDictionary(fileURL: tempDir.appendingPathComponent("user.en.txt"))
        let thFilter = TrieFilter(words: ["สวัสดี"])
        let enFilter = TrieFilter(words: ["hello"])
        let spy = SpyTextInjector()
        let tis = MockInputSourceController(initialLanguage: .thai)
        let mapper = LayoutMapper()

        final class ChangeCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            func count() -> Int { lock.withLock { value } }
        }
        let changes = ChangeCounter()

        let controller = KeyPipelineController(
            injector: spy,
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
        controller.onUserDictionariesChanged = { changes.increment() }

        func typeStringOnCurrentLayout(_ text: String) throws {
            let lang = tis.currentLanguage() ?? .english
            let layout: KeyboardLayoutID = (lang == .thai) ? .thaiKedmanee : .usQwerty
            for scalar in text.unicodeScalars {
                if scalar == " " {
                    _ = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.spaceKeyCode)
                    )
                } else {
                    let kc = mapper.keyCode(for: scalar, in: layout)!
                    let mods: KeyModifiers = kc.isShifted ? [.shift] : []
                    _ = try controller.processSimulatedKeyEvent(
                        RawKeyEvent(kind: .keyDown, keyCode: kc.keyCode, modifiers: mods)
                    )
                }
            }
        }

        let wrongLayoutZorba = mapper.translateString("zorba", from: .usQwerty, to: .thaiKedmanee)

        // 1. Toggle-back discard (2x, 3x, 4x Shift+Delete) + Space never learns
        try tis.selectLanguage(.thai)
        try typeStringOnCurrentLayout(wrongLayoutZorba)
        _ = try controller.manualConvert()
        #expect(controller.autoLearnManager.pendingCandidate?.word == "zorba")
        _ = try controller.manualConvert() // 2x toggle back
        #expect(controller.autoLearnManager.pendingCandidate == nil)
        _ = try controller.manualConvert() // 3x
        #expect(controller.autoLearnManager.pendingCandidate == nil)
        _ = try controller.manualConvert() // 4x
        #expect(controller.autoLearnManager.pendingCandidate == nil)
        try typeStringOnCurrentLayout(" ")
        #expect(controller.autoLearnManager.confirmationCount(for: "zorba", language: .english) == 0)
        #expect(!enDict.contains("zorba"))

        // 2. Backspace discard never learns
        try tis.selectLanguage(.thai)
        try typeStringOnCurrentLayout(wrongLayoutZorba)
        _ = try controller.manualConvert()
        #expect(controller.autoLearnManager.pendingCandidate?.word == "zorba")
        _ = try controller.processSimulatedKeyEvent(
            RawKeyEvent(kind: .keyDown, keyCode: KeyClassifier.backspaceKeyCode)
        )
        #expect(controller.autoLearnManager.pendingCandidate == nil)
        try typeStringOnCurrentLayout(" ")
        #expect(controller.autoLearnManager.confirmationCount(for: "zorba", language: .english) == 0)
        #expect(!enDict.contains("zorba"))

        // 3. 1st confirmed Shift+Delete + Space stages & counts 1 without disk write
        try tis.selectLanguage(.thai)
        try typeStringOnCurrentLayout(wrongLayoutZorba)
        _ = try controller.manualConvert()
        #expect(!enDict.contains("zorba"))
        try typeStringOnCurrentLayout(" ")
        #expect(!enDict.contains("zorba"))
        #expect(controller.autoLearnManager.confirmationCount(for: "zorba", language: .english) == 1)

        // 4. Undo resets counter to 0
        _ = try controller.undoLastCorrection()
        #expect(controller.autoLearnManager.confirmationCount(for: "zorba", language: .english) == 0)

        // 5. Two confirmations promote to UserDictionary + TrieFilter + onUserDictionariesChanged
        try tis.selectLanguage(.thai)
        try typeStringOnCurrentLayout(wrongLayoutZorba)
        _ = try controller.manualConvert()
        try typeStringOnCurrentLayout(" ")
        #expect(controller.autoLearnManager.confirmationCount(for: "zorba", language: .english) == 1)
        #expect(!enDict.contains("zorba"))

        try tis.selectLanguage(.thai)
        try typeStringOnCurrentLayout(wrongLayoutZorba)
        _ = try controller.manualConvert()
        try typeStringOnCurrentLayout(" ")
        #expect(enDict.contains("zorba"))
        #expect(enFilter.containsExactSingleWord("zorba"))
        #expect(changes.count() >= 1)

        // 6. Auto-correction using newly learned word, then Undo removes from BOTH TrieFilter & UserDictionary
        let countBeforeAuto = spy.recordedCalls().count
        try tis.selectLanguage(.thai)
        try typeStringOnCurrentLayout(wrongLayoutZorba + " ")
        #expect(spy.recordedCalls().count == countBeforeAuto + 1)
        #expect(spy.recordedCalls().last == .replaceWord(backspaceCount: 5, text: "zorba"))

        let undone = try controller.undoLastCorrection()
        #expect(undone?.replacementText == "zorba")
        #expect(!enDict.contains("zorba"))
        #expect(!enFilter.containsExactSingleWord("zorba"))
        #expect(controller.autoLearnManager.confirmationCount(for: "zorba", language: .english) == 0)

        // 7. Disabling auto-learn discards staged and prevents future promotion
        controller.setAutoLearnEnabled(false)
        try tis.selectLanguage(.thai)
        try typeStringOnCurrentLayout(wrongLayoutZorba)
        _ = try controller.manualConvert()
        #expect(controller.autoLearnManager.pendingCandidate == nil)
        try typeStringOnCurrentLayout(" ")
        #expect(!enDict.contains("zorba"))
    }
}
