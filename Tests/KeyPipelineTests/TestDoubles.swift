import Carbon
import CoreGraphics
import Foundation
@testable import KeyPipeline
import LangEngine
import LayoutKit

final class SpyTextInjector: TextInjecting, @unchecked Sendable {
    enum Call: Equatable, Sendable {
        case replaceWord(backspaceCount: Int, text: String)
        case typeDiff(backspaceCount: Int, appendText: String)
        case pasteText(String)
    }

    private let lock = NSLock()
    private(set) var calls: [Call] = []

    func replaceWord(backspaceCount: Int, text: String) throws {
        lock.lock()
        calls.append(.replaceWord(backspaceCount: backspaceCount, text: text))
        lock.unlock()
    }

    func typeDiff(backspaceCount: Int, appendText: String) throws {
        lock.lock()
        calls.append(.typeDiff(backspaceCount: backspaceCount, appendText: appendText))
        lock.unlock()
    }

    func pasteText(_ text: String) throws {
        lock.lock()
        calls.append(.pasteText(text))
        lock.unlock()
    }

    func recordedCalls() -> [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

final class SpySyntheticEventPoster: SyntheticEventPosting, @unchecked Sendable {
    enum PostedEvent: Equatable, Sendable {
        case key(virtualKey: CGKeyCode, keyDown: Bool, flagsRaw: UInt64, userData: Int64)
        case unicode(text: String, unitsCount: Int, keyDown: Bool, userData: Int64)
    }

    private let lock = NSLock()
    private var events: [PostedEvent] = []

    func postKeyEvent(virtualKey: CGKeyCode, keyDown: Bool, flags: CGEventFlags, userData: Int64) throws {
        lock.lock()
        events.append(.key(virtualKey: virtualKey, keyDown: keyDown, flagsRaw: flags.rawValue, userData: userData))
        lock.unlock()
    }

    func postUnicodeEvent(utf16Units: [UniChar], keyDown: Bool, userData: Int64) throws {
        let str = String(utf16CodeUnits: utf16Units, count: utf16Units.count)
        lock.lock()
        events.append(.unicode(text: str, unitsCount: utf16Units.count, keyDown: keyDown, userData: userData))
        lock.unlock()
    }

    func postedEvents() -> [PostedEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

final class MockClipboardProvider: ClipboardProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _changeCount: Int = 1
    private var items: [[String: Data]]

    init(initialString: String? = nil) {
        if let initialString, let data = initialString.data(using: .utf8) {
            self.items = [["public.utf8-plain-text": data]]
        } else {
            self.items = []
        }
    }

    var changeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _changeCount
    }

    func snapshot() -> [[String: Data]] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func restore(_ snapshot: [[String: Data]], expectedChangeCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard _changeCount == expectedChangeCount else { return }
        items = snapshot
        _changeCount += 1
    }

    func writeString(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        items = [["public.utf8-plain-text": Data(text.utf8)]]
        _changeCount += 1
    }

    func simulateExternalWrite(_ text: String) {
        writeString(text)
    }

    func currentString() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = items.first?["public.utf8-plain-text"] else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

final class MockTISSystemBackend: TISSystemBackend, @unchecked Sendable {
    private let lock = NSLock()
    var sources: [TISInputSourceDescriptor]
    var current: TISInputSourceDescriptor?
    private(set) var selectedIDs: [String] = []
    private var changeHandlers: [UUID: @Sendable () -> Void] = [:]

    init(sources: [TISInputSourceDescriptor], current: TISInputSourceDescriptor?) {
        self.sources = sources
        self.current = current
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
        selectedIDs.append(sourceID)
        if let found = sources.first(where: { $0.sourceID == sourceID }) {
            current = found
        }
        lock.unlock()
    }

    func startObservingSourceChanges(_ handler: @escaping @Sendable () -> Void) -> AnyObject? {
        let token = SendableToken()
        lock.lock()
        changeHandlers[token.id] = handler
        lock.unlock()
        return token
    }

    func stopObservingSourceChanges(_ token: AnyObject) {
        guard let token = token as? SendableToken else { return }
        lock.lock()
        changeHandlers.removeValue(forKey: token.id)
        lock.unlock()
    }

    func triggerSourceChangeNotification(newCurrent: TISInputSourceDescriptor?) {
        lock.lock()
        current = newCurrent
        let handlers = Array(changeHandlers.values)
        lock.unlock()
        for handler in handlers {
            handler()
        }
    }
}

final class MockInputSourceController: InputSourceControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var lang: Language
    private(set) var selectCalls: [Language] = []
    var installed: (thai: Bool, english: Bool) = (true, true)

    init(initialLanguage: Language = .english) {
        self.lang = initialLanguage
    }

    func currentLanguage() -> Language? {
        lock.lock()
        defer { lock.unlock() }
        return lang
    }

    func selectLanguage(_ language: Language) throws {
        lock.lock()
        lang = language
        selectCalls.append(language)
        lock.unlock()
    }

    func installedRequiredLanguages() -> (thai: Bool, english: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return installed
    }
}

final class MockWorkspaceObserver: WorkspaceObserving, @unchecked Sendable {
    private let lock = NSLock()
    var frontmost: String?
    private var handler: (@Sendable (String?) -> Void)?

    init(frontmost: String? = nil) {
        self.frontmost = frontmost
    }

    func frontmostBundleIdentifier() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return frontmost
    }

    func startObservingActivations(_ handler: @escaping @Sendable (String?) -> Void) -> AnyObject? {
        lock.lock()
        self.handler = handler
        lock.unlock()
        return NSObject()
    }

    func stopObservingActivations(_ token: AnyObject) {
        lock.lock()
        self.handler = nil
        lock.unlock()
    }

    func emitActivation(_ bundleID: String?) {
        lock.lock()
        frontmost = bundleID
        let cb = handler
        lock.unlock()
        cb?(bundleID)
    }
}

final class MockCarbonHotKeyBackend: CarbonHotKeyBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (UInt32, Bool) -> Void)?
    private(set) var registeredIDs: [UInt32] = []
    private(set) var unregisteredCount: Int = 0
    private(set) var handlerRemovedCount: Int = 0

    func installHandler(_ handler: @escaping @Sendable (UInt32, Bool) -> Void) -> AnyObject? {
        lock.lock()
        self.handler = handler
        lock.unlock()
        return NSObject()
    }

    func registerHotKey(id: UInt32, keyCode: UInt32, carbonModifiers: UInt32) -> AnyObject? {
        lock.lock()
        registeredIDs.append(id)
        lock.unlock()
        return NSNumber(value: id)
    }

    func unregisterHotKey(_ token: AnyObject) {
        lock.lock()
        unregisteredCount += 1
        lock.unlock()
    }

    func removeHandler(_ token: AnyObject) {
        lock.lock()
        handlerRemovedCount += 1
        handler = nil
        lock.unlock()
    }

    func fire(id: UInt32, isPressed: Bool = true) {
        lock.lock()
        let cb = handler
        lock.unlock()
        cb?(id, isPressed)
    }
}

final class MockAccessibilitySelector: AccessibilitySelecting, @unchecked Sendable {
    var selectedText: String?
    var writeShouldSucceed: Bool
    private(set) var writtenTexts: [String] = []

    init(selectedText: String? = nil, writeShouldSucceed: Bool = true) {
        self.selectedText = selectedText
        self.writeShouldSucceed = writeShouldSucceed
    }

    func readSelectedText() -> String? {
        selectedText
    }

    func writeSelectedText(_ text: String) -> Bool {
        writtenTexts.append(text)
        if writeShouldSucceed {
            selectedText = text
            return true
        }
        return false
    }
}

final class MockPasteboardAccessor: PasteboardAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var _changeCount: Int = 10
    private var items: [[String: Data]]
    var copiedTextToSimulate: String?
    var mutateBeforeRestore: String?
    private(set) var copyCount = 0
    private(set) var pasteCount = 0
    private(set) var writtenStrings: [String] = []
    private(set) var restoreAttempted = false

    init(initialClipboard: String? = nil) {
        if let initialClipboard {
            self.items = [["public.utf8-plain-text": Data(initialClipboard.utf8)]]
        } else {
            self.items = []
        }
    }

    var changeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _changeCount
    }

    func snapshot() -> [[String: Data]] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func restore(_ snapshot: [[String: Data]], expectedChangeCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        restoreAttempted = true
        guard _changeCount == expectedChangeCount else { return }
        items = snapshot
        _changeCount += 1
    }

    func readString() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = items.first?["public.utf8-plain-text"] else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func writeString(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        writtenStrings.append(text)
        items = [["public.utf8-plain-text": Data(text.utf8)]]
        _changeCount += 1
    }

    func postTaggedCopy() throws {
        lock.lock()
        copyCount += 1
        if let text = copiedTextToSimulate {
            items = [["public.utf8-plain-text": Data(text.utf8)]]
            _changeCount += 1
        }
        lock.unlock()
    }

    func postTaggedPaste() throws {
        lock.lock()
        pasteCount += 1
        if let extra = mutateBeforeRestore {
            items = [["public.utf8-plain-text": Data(extra.utf8)]]
            _changeCount += 1
        }
        lock.unlock()
    }
}

struct StubAccessibilityTrustChecker: AccessibilityTrustChecking {
    let trusted: Bool
    func isProcessTrusted(prompt: Bool) -> Bool {
        trusted
    }
}

final class TestManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ContinuousClock.Instant

    init(start: ContinuousClock.Instant = ContinuousClock.now) {
        self.current = start
    }

    func now() -> ContinuousClock.Instant {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by duration: Duration) {
        lock.lock()
        current = current + duration
        lock.unlock()
    }
}

final class MockSecureInputChecker: SecureInputChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _secure: Bool

    init(isSecure: Bool = false) {
        self._secure = isSecure
    }

    var isSecure: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _secure
        }
        set {
            lock.lock()
            _secure = newValue
            lock.unlock()
        }
    }

    func isSecureInputActive() -> Bool {
        isSecure
    }

    func isFastInProcessSecureInputActive() -> Bool? {
        isSecure
    }
}

final class SlowSecureInputChecker: SecureInputChecking, @unchecked Sendable {
    private let lock = NSLock()
    private let delay: TimeInterval
    private var _secure: Bool
    private(set) var callCount = 0

    init(delay: TimeInterval = 0.06, isSecure: Bool = false) {
        self.delay = delay
        self._secure = isSecure
    }

    func setSecure(_ value: Bool) {
        lock.lock()
        _secure = value
        lock.unlock()
    }

    func isSecureInputActive() -> Bool {
        Thread.sleep(forTimeInterval: delay)
        lock.lock()
        callCount += 1
        let val = _secure
        lock.unlock()
        return val
    }

    func isFastInProcessSecureInputActive() -> Bool? {
        nil
    }
}

final class MockRangeAccessibilitySelector: AccessibilitySelecting, @unchecked Sendable {
    private let lock = NSLock()
    var selectedText: String?
    var writeShouldSucceed: Bool
    var secureFocused: Bool
    var fullText: String
    var caretUTF16Location: Int
    var supportsRangeReplacement: Bool
    private(set) var rangeReplaceCalls: [(expected: String, replacement: String)] = []
    private(set) var readCount = 0
    private(set) var writeCount = 0

    init(
        selectedText: String? = nil,
        writeShouldSucceed: Bool = true,
        secureFocused: Bool = false,
        fullText: String = "",
        caretUTF16Location: Int? = nil,
        supportsRangeReplacement: Bool = true
    ) {
        self.selectedText = selectedText
        self.writeShouldSucceed = writeShouldSucceed
        self.secureFocused = secureFocused
        self.fullText = fullText
        self.caretUTF16Location = caretUTF16Location ?? (fullText as NSString).length
        self.supportsRangeReplacement = supportsRangeReplacement
    }

    func readSelectedText() -> String? {
        lock.lock()
        readCount += 1
        let val = selectedText
        lock.unlock()
        return val
    }

    func writeSelectedText(_ text: String) -> Bool {
        lock.lock()
        writeCount += 1
        defer { lock.unlock() }
        if writeShouldSucceed {
            selectedText = text
            return true
        }
        return false
    }

    func isFocusedElementSecure() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return secureFocused
    }

    func tryReplaceTrailingText(_ expectedOriginal: String, with replacement: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard supportsRangeReplacement, !secureFocused, !expectedOriginal.isEmpty else {
            return false
        }
        let nsFull = fullText as NSString
        let expectedLen = (expectedOriginal as NSString).length
        guard caretUTF16Location >= expectedLen, caretUTF16Location <= nsFull.length else {
            return false
        }
        let start = caretUTF16Location - expectedLen
        let actual = nsFull.substring(with: NSRange(location: start, length: expectedLen))
        guard actual == expectedOriginal else {
            return false
        }
        fullText = nsFull.replacingCharacters(in: NSRange(location: start, length: expectedLen), with: replacement)
        caretUTF16Location = start + (replacement as NSString).length
        rangeReplaceCalls.append((expected: expectedOriginal, replacement: replacement))
        return true
    }
}

struct MockTestError: Error, Equatable {}

final class ThrowingTextInjector: TextInjecting, @unchecked Sendable {
    var shouldThrow = true
    private(set) var calls: [(Int, String)] = []

    func replaceWord(backspaceCount: Int, text: String) throws {
        calls.append((backspaceCount, text))
        if shouldThrow {
            throw MockTestError()
        }
    }

    func typeDiff(backspaceCount: Int, appendText: String) throws {
        if shouldThrow {
            throw MockTestError()
        }
    }

    func pasteText(_ text: String) throws {
        if shouldThrow {
            throw MockTestError()
        }
    }
}

final class ThrowingInputSourceController: InputSourceControlling, @unchecked Sendable {
    var lang: Language = .thai
    var shouldThrowOnSelect = true

    func currentLanguage() -> Language? { lang }
    func selectLanguage(_ language: Language) throws {
        if shouldThrowOnSelect {
            throw MockTestError()
        }
        lang = language
    }
    func installedRequiredLanguages() -> (thai: Bool, english: Bool) { (true, true) }
}

final class MockMainSyncTISBackend: TISSystemBackend, @unchecked Sendable {
    private let lock = NSLock()
    let sources: [TISInputSourceDescriptor]
    var current: TISInputSourceDescriptor?
    private(set) var currentSourceQueryCount = 0
    private(set) var selectSourceCallCount = 0
    var selectSourceError: Error?
    private var changeHandlers: [UUID: @Sendable () -> Void] = [:]

    init(sources: [TISInputSourceDescriptor], current: TISInputSourceDescriptor?) {
        self.sources = sources
        self.current = current
    }

    private func runMainSync<T: Sendable>(_ work: @Sendable () throws -> T) rethrows -> T {
        if Thread.isMainThread {
            return try work()
        }
        return try DispatchQueue.main.sync {
            try work()
        }
    }

    func enabledSelectableSources() -> [TISInputSourceDescriptor] {
        runMainSync {
            self.sources
        }
    }

    func currentSourceDescriptor() -> TISInputSourceDescriptor? {
        lock.lock()
        currentSourceQueryCount += 1
        lock.unlock()
        return runMainSync {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.current
        }
    }

    func selectSource(withID sourceID: String) throws {
        try runMainSync {
            self.lock.lock()
            defer { self.lock.unlock() }
            self.selectSourceCallCount += 1
            if let error = self.selectSourceError {
                throw error
            }
            if let found = self.sources.first(where: { $0.sourceID == sourceID }) {
                self.current = found
            }
        }
    }

    func selectCallCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return selectSourceCallCount
    }

    func queryCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return currentSourceQueryCount
    }

    func startObservingSourceChanges(_ handler: @escaping @Sendable () -> Void) -> AnyObject? {
        let token: SendableToken = runMainSync {
            let token = SendableToken()
            self.lock.lock()
            self.changeHandlers[token.id] = handler
            self.lock.unlock()
            return token
        }
        return token
    }

    func stopObservingSourceChanges(_ token: AnyObject) {
        guard let tokenID = (token as? SendableToken)?.id else { return }
        runMainSync {
            self.lock.lock()
            self.changeHandlers.removeValue(forKey: tokenID)
            self.lock.unlock()
        }
    }
}

fileprivate final class SendableToken: @unchecked Sendable {
    let id = UUID()
}

final class MockMainSyncWorkspaceObserver: WorkspaceObserving, @unchecked Sendable {
    private let lock = NSLock()
    var frontmost: String?
    private var handler: (@Sendable (String?) -> Void)?

    init(frontmost: String? = nil) {
        self.frontmost = frontmost
    }

    private func runMainSync<T: Sendable>(_ work: @Sendable () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync {
            work()
        }
    }

    func frontmostBundleIdentifier() -> String? {
        runMainSync {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.frontmost
        }
    }

    func startObservingActivations(_ handler: @escaping @Sendable (String?) -> Void) -> AnyObject? {
        let token: SendableToken = runMainSync {
            self.lock.lock()
            self.handler = handler
            self.lock.unlock()
            return SendableToken()
        }
        return token
    }

    func stopObservingActivations(_ token: AnyObject) {
        runMainSync {
            self.lock.lock()
            self.handler = nil
            self.lock.unlock()
        }
    }
}

final class MockMainSyncCarbonHotKeyBackend: CarbonHotKeyBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (UInt32, Bool) -> Void)?

    private func runMainSync<T: Sendable>(_ work: @Sendable () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync {
            work()
        }
    }

    func installHandler(_ handler: @escaping @Sendable (UInt32, Bool) -> Void) -> AnyObject? {
        let token: SendableToken = runMainSync {
            self.lock.lock()
            self.handler = handler
            self.lock.unlock()
            return SendableToken()
        }
        return token
    }

    func registerHotKey(id: UInt32, keyCode: UInt32, carbonModifiers: UInt32) -> AnyObject? {
        let token: SendableToken = runMainSync {
            SendableToken()
        }
        return token
    }

    func unregisterHotKey(_ token: AnyObject) {
        runMainSync {}
    }

    func removeHandler(_ token: AnyObject) {
        runMainSync {
            self.lock.lock()
            self.handler = nil
            self.lock.unlock()
        }
    }
}

final class MockModifierKeyStateChecker: ModifierKeyStateChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var pressed: [UInt16: Bool] = [:]

    func setPressed(_ keyCode: UInt16, isPressed: Bool?) {
        lock.lock()
        pressed[keyCode] = isPressed
        lock.unlock()
    }

    func isKeyPressed(keyCode: UInt16) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        return pressed[keyCode]
    }
}
