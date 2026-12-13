import Carbon
import CoreGraphics
import Foundation
import Testing
@testable import KeyPipeline
import LayoutKit

@Suite("TaggedCGEventInjector Tests")
struct TaggedCGEventInjectorTests {
    @Test("replaceWord tags all events with SyntheticEventTag.tidalType and clears flags")
    func taggedBackspaceAndUnicodeWithClearedFlags() throws {
        let poster = SpySyntheticEventPoster()
        let clipboard = MockClipboardProvider()
        let injector = TaggedCGEventInjector(
            poster: poster,
            clipboard: clipboard,
            pasteRestoreDelay: .zero
        )

        try injector.replaceWord(backspaceCount: 3, text: "abc")
        let events = poster.postedEvents()
        // 3 backspaces (down + up = 6) + 1 unicode chunk (down + up = 2) = 8 events
        #expect(events.count == 8)

        for index in 0..<6 {
            let expectedDown = (index % 2 == 0)
            #expect(events[index] == .key(
                virtualKey: CGKeyCode(kVK_Delete),
                keyDown: expectedDown,
                flagsRaw: 0,
                userData: SyntheticEventTag.tidalType
            ))
        }
        #expect(events[6] == .unicode(text: "abc", unitsCount: 3, keyDown: true, userData: SyntheticEventTag.tidalType))
        #expect(events[7] == .unicode(text: "abc", unitsCount: 3, keyDown: false, userData: SyntheticEventTag.tidalType))
    }

    @Test("Chunking splits >16 UTF-16 code units without breaking surrogate pairs")
    func utf16ChunkingPreservesSurrogatePairs() throws {
        // 15 BMP chars ('a') + 1 non-BMP surrogate pair (U+10400, 2 UTF-16 code units) + "xyz"
        // Index 15 is lead surrogate, index 16 is trail surrogate -> chunk 1 must stop at 15!
        let surrogate = "\u{10400}"
        let sample = String(repeating: "a", count: 15) + surrogate + "xyz"
        let chunks = TaggedCGEventInjector.chunkUTF16(sample, maxChunkUnits: 16)

        #expect(chunks.count == 2)
        #expect(chunks[0].count == 15)
        #expect(chunks[1].count == 5) // 2 (surrogate) + 3 ("xyz")
        #expect(String(utf16CodeUnits: chunks[0], count: chunks[0].count) == String(repeating: "a", count: 15))
        #expect(String(utf16CodeUnits: chunks[1], count: chunks[1].count) == surrogate + "xyz")

        let poster = SpySyntheticEventPoster()
        let injector = TaggedCGEventInjector(
            poster: poster,
            clipboard: MockClipboardProvider(),
            pasteRestoreDelay: .zero
        )
        try injector.typeDiff(backspaceCount: 0, appendText: sample)
        let events = poster.postedEvents()
        #expect(events.count == 4)
        #expect(events[0] == .unicode(text: String(repeating: "a", count: 15), unitsCount: 15, keyDown: true, userData: SyntheticEventTag.tidalType))
        #expect(events[2] == .unicode(text: surrogate + "xyz", unitsCount: 5, keyDown: true, userData: SyntheticEventTag.tidalType))
    }

    @Test("pasteText saves, posts tagged Cmd+V, and restores prior clipboard safely")
    func pasteTextSaveAndRestore() throws {
        let poster = SpySyntheticEventPoster()
        let clipboard = MockClipboardProvider(initialString: "original-clip")
        let injector = TaggedCGEventInjector(
            poster: poster,
            clipboard: clipboard,
            pasteRestoreDelay: .zero
        )

        try injector.pasteText("injected-voice-text")
        #expect(clipboard.currentString() == "original-clip")

        let events = poster.postedEvents()
        #expect(events.count == 2)
        #expect(events[0] == .key(
            virtualKey: CGKeyCode(kVK_ANSI_V),
            keyDown: true,
            flagsRaw: CGEventFlags.maskCommand.rawValue,
            userData: SyntheticEventTag.tidalType
        ))
        #expect(events[1] == .key(
            virtualKey: CGKeyCode(kVK_ANSI_V),
            keyDown: false,
            flagsRaw: CGEventFlags.maskCommand.rawValue,
            userData: SyntheticEventTag.tidalType
        ))
    }

    @Test("Negative backspace count throws TextInjectionError.negativeBackspaceCount")
    func negativeBackspaceThrows() {
        let injector = TaggedCGEventInjector(
            poster: SpySyntheticEventPoster(),
            clipboard: MockClipboardProvider(),
            pasteRestoreDelay: .zero
        )
        #expect(throws: TextInjectionError.negativeBackspaceCount(-1)) {
            try injector.replaceWord(backspaceCount: -1, text: "a")
        }
    }

    @Test("Event tap passes tagged synthetic events through with zero worker enqueueing")
    func eventTapIgnoresTaggedSyntheticEvents() {
        let wake = WorkerWakeSignal()
        let recovery = ReplacementRecoveryCoordinator()
        let hotkeys = HotkeyRegistry(carbonBackend: nil)
        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: recovery,
            hotkeyRegistry: hotkeys,
            secureInputChecker: MockSecureInputChecker(isSecure: false)
        )

        let action = hook.processTapCGEvent(
            type: .keyDown,
            keyCode: 0,
            flags: [],
            isRepeat: false,
            userData: SyntheticEventTag.tidalType
        )
        #expect(action == .passThrough)
        #expect(wake.drainWithoutWaiting().isEmpty)
    }
}

@Suite("ReplacementRecoveryCoordinator Tests")
struct ReplacementRecoveryCoordinatorTests {
    @Test("Buffers physical keyDown events during replacement and replays them in order upon ack drain")
    func bufferingAndAckReplay() {
        let clock = TestManualClock()
        let coordinator = ReplacementRecoveryCoordinator(
            timeout: .milliseconds(300),
            maxBufferCount: 64,
            clock: { clock.now() }
        )
        let wake = WorkerWakeSignal()
        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: coordinator,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: MockSecureInputChecker(isSecure: false)
        )

        coordinator.beginReplacement(expectedAcks: 2, targetLanguage: .thai)
        #expect(coordinator.isReplacing)

        // Two physical keyDown events arrive mid-replacement -> suppressed & buffered
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 4, flags: [], isRepeat: false, userData: 0) == .consume)
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 11, flags: [], isRepeat: false, userData: 0) == .consume)
        // keyUp must NOT be suppressed
        #expect(hook.processTapCGEvent(type: .keyUp, keyCode: 4, flags: [], isRepeat: false, userData: 0) == .passThrough)

        // First synthetic ack arrives -> still replacing
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 51, flags: [], isRepeat: false, userData: SyntheticEventTag.tidalType) == .passThrough)
        #expect(coordinator.isReplacing)

        // Second synthetic ack arrives -> completes and enqueues buffered replay
        #expect(hook.processTapCGEvent(type: .keyDown, keyCode: 0, flags: [], isRepeat: false, userData: SyntheticEventTag.tidalType) == .passThrough)
        #expect(!coordinator.isReplacing)
        #expect(coordinator.state == .idle)

        let items = wake.drainWithoutWaiting()
        let replayItems = items.compactMap { item -> [RawKeyEvent]? in
            if case let .replayEvents(events, resetBufferFirst) = item {
                #expect(!resetBufferFirst)
                return events
            }
            return nil
        }
        #expect(replayItems.count == 1)
        #expect(replayItems[0].map(\.keyCode) == [4, 11])
    }

    @Test("Deterministic 300ms timeout aborts replacement and resets cleanly")
    func timeoutAbort() {
        let clock = TestManualClock()
        let coordinator = ReplacementRecoveryCoordinator(
            timeout: .milliseconds(300),
            maxBufferCount: 64,
            clock: { clock.now() }
        )
        coordinator.beginReplacement(expectedAcks: 5, targetLanguage: .thai)

        let ev1 = RawKeyEvent(kind: .keyDown, keyCode: 12)
        let d1 = coordinator.shouldBufferOrCheckTimeout(ev1)
        #expect(d1.shouldBuffer)
        #expect(d1.timedOutEvents == nil)

        clock.advance(by: .milliseconds(301))

        let ev2 = RawKeyEvent(kind: .keyDown, keyCode: 13)
        let d2 = coordinator.shouldBufferOrCheckTimeout(ev2)
        #expect(!d2.shouldBuffer)
        #expect(d2.timedOutEvents == [ev1])
        #expect(coordinator.state == .idle)
    }

    @Test("Enforces maxBufferCount overflow cap cleanly")
    func maxBufferOverflowCap() {
        let clock = TestManualClock()
        let coordinator = ReplacementRecoveryCoordinator(
            timeout: .milliseconds(300),
            maxBufferCount: 2,
            clock: { clock.now() }
        )
        coordinator.beginReplacement(expectedAcks: 4, targetLanguage: .thai)

        #expect(coordinator.shouldBufferOrCheckTimeout(RawKeyEvent(kind: .keyDown, keyCode: 1)).shouldBuffer)
        #expect(coordinator.shouldBufferOrCheckTimeout(RawKeyEvent(kind: .keyDown, keyCode: 2)).shouldBuffer)

        let overflow = coordinator.shouldBufferOrCheckTimeout(RawKeyEvent(kind: .keyDown, keyCode: 3))
        #expect(!overflow.shouldBuffer)
        #expect(overflow.timedOutEvents?.map(\.keyCode) == [1, 2])
        #expect(coordinator.state == .idle)
    }

    @Test("tapDisabledByTimeout resets recovery coordinator and emits tapReset + callback")
    func tapDisabledRecovery() {
        let wake = WorkerWakeSignal()
        let recovery = ReplacementRecoveryCoordinator()
        recovery.beginReplacement(expectedAcks: 3, targetLanguage: .thai)

        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var _called = false
            let sem = DispatchSemaphore(value: 0)
            var called: Bool {
                lock.lock()
                defer { lock.unlock() }
                return _called
            }
            func mark() {
                lock.lock()
                _called = true
                lock.unlock()
                sem.signal()
            }
        }
        let flag = Flag()

        let hook = CGEventTapHook(
            wakeSignal: wake,
            recoveryCoordinator: recovery,
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            secureInputChecker: MockSecureInputChecker(isSecure: false)
        )
        hook.onTapDisabledRecovered = {
            flag.mark()
        }

        let action = hook.processTapCGEvent(
            type: .tapDisabledByTimeout,
            keyCode: 0,
            flags: [],
            isRepeat: false,
            userData: 0
        )
        #expect(action == .passThrough)
        #expect(!recovery.isReplacing)
        #expect(flag.sem.wait(timeout: .now() + .seconds(1)) == .success)
        #expect(flag.called)
        #expect(wake.drainWithoutWaiting() == [.tapReset])
    }
}
