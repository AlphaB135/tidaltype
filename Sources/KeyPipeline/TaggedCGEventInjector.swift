import AppKit
import Carbon
import CoreGraphics
import Foundation
import LayoutKit

public protocol SyntheticEventPosting: Sendable {
    func postKeyEvent(virtualKey: CGKeyCode, keyDown: Bool, flags: CGEventFlags, userData: Int64) throws
    func postUnicodeEvent(utf16Units: [UniChar], keyDown: Bool, userData: Int64) throws
}

public protocol ClipboardProviding: Sendable {
    var changeCount: Int { get }
    func snapshot() -> [[String: Data]]
    func restore(_ snapshot: [[String: Data]], expectedChangeCount: Int)
    func writeString(_ text: String)
}

public enum TextInjectionError: Error, Equatable, Sendable {
    case negativeBackspaceCount(Int)
    case eventSourceCreationFailed
    case eventCreationFailed
}

public final class SystemSyntheticEventPoster: SyntheticEventPosting, @unchecked Sendable {
    private let lock = NSLock()
    private let eventTag: Int64
    private var cachedSource: CGEventSource?

    public init(eventTag: Int64 = SyntheticEventTag.tidalType) {
        self.eventTag = eventTag
    }

    private func sharedSourceLocked(userData: Int64) throws -> CGEventSource {
        if let existing = cachedSource {
            existing.userData = userData
            return existing
        }
        guard let source = CGEventSource(stateID: .privateState) else {
            throw TextInjectionError.eventSourceCreationFailed
        }
        source.userData = userData
        cachedSource = source
        return source
    }

    public func postKeyEvent(
        virtualKey: CGKeyCode,
        keyDown: Bool,
        flags: CGEventFlags,
        userData: Int64
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        let source = try sharedSourceLocked(userData: userData)
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: keyDown) else {
            throw TextInjectionError.eventCreationFailed
        }
        event.flags = flags
        event.setIntegerValueField(.eventSourceUserData, value: userData)
        event.post(tap: .cgSessionEventTap)
    }

    public func postUnicodeEvent(
        utf16Units: [UniChar],
        keyDown: Bool,
        userData: Int64
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        let source = try sharedSourceLocked(userData: userData)
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else {
            throw TextInjectionError.eventCreationFailed
        }
        event.flags = []
        event.setIntegerValueField(.eventSourceUserData, value: userData)
        if keyDown && !utf16Units.isEmpty {
            utf16Units.withUnsafeBufferPointer { buffer in
                if let ptr = buffer.baseAddress {
                    event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: ptr)
                }
            }
        }
        event.post(tap: .cgSessionEventTap)
    }
}

public final class SystemClipboardProvider: ClipboardProviding, @unchecked Sendable {
    public init() {}

    public var changeCount: Int {
        NSPasteboard.general.changeCount
    }

    public func snapshot() -> [[String: Data]] {
        let pb = NSPasteboard.general
        guard let items = pb.pasteboardItems else { return [] }
        return items.map { item in
            var dict: [String: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type.rawValue] = data
                }
            }
            return dict
        }
    }

    public func restore(_ snapshot: [[String: Data]], expectedChangeCount: Int) {
        let pb = NSPasteboard.general
        guard pb.changeCount == expectedChangeCount else {
            return
        }
        pb.clearContents()
        guard !snapshot.isEmpty else { return }
        let items: [NSPasteboardItem] = snapshot.map { dict in
            let item = NSPasteboardItem()
            for (rawType, data) in dict {
                item.setData(data, forType: NSPasteboard.PasteboardType(rawType))
            }
            return item
        }
        pb.writeObjects(items)
    }

    public func writeString(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

public final class TaggedCGEventInjector: TextInjecting, @unchecked Sendable {
    public static let maxUTF16ChunkSize = 16
    public static let deleteKeyCode: CGKeyCode = CGKeyCode(kVK_Delete)
    public static let pasteKeyCode: CGKeyCode = CGKeyCode(kVK_ANSI_V)

    public let eventTag: Int64
    public let poster: any SyntheticEventPosting
    public let clipboard: any ClipboardProviding
    public let pasteRestoreDelay: Duration
    public let preBackspaceSettleDelay: Duration
    public let keyHoldDelay: Duration
    public let interBackspaceDelay: Duration
    public let postBackspaceSettleDelay: Duration
    public let postTextSettleDelay: Duration

    public init(
        eventTag: Int64 = SyntheticEventTag.tidalType,
        poster: any SyntheticEventPosting = SystemSyntheticEventPoster(),
        clipboard: any ClipboardProviding = SystemClipboardProvider(),
        pasteRestoreDelay: Duration = .milliseconds(120),
        preBackspaceSettleDelay: Duration? = nil,
        keyHoldDelay: Duration? = nil,
        interBackspaceDelay: Duration? = nil,
        postBackspaceSettleDelay: Duration? = nil,
        postTextSettleDelay: Duration? = nil
    ) {
        let isSystemPoster = poster is SystemSyntheticEventPoster
        self.eventTag = eventTag
        self.poster = poster
        self.clipboard = clipboard
        self.pasteRestoreDelay = pasteRestoreDelay
        self.preBackspaceSettleDelay = preBackspaceSettleDelay ?? (isSystemPoster ? .milliseconds(14) : .zero)
        self.keyHoldDelay = keyHoldDelay ?? (isSystemPoster ? .milliseconds(2) : .zero)
        self.interBackspaceDelay = interBackspaceDelay ?? (isSystemPoster ? .milliseconds(5) : .zero)
        self.postBackspaceSettleDelay = postBackspaceSettleDelay ?? (isSystemPoster ? .milliseconds(10) : .zero)
        self.postTextSettleDelay = postTextSettleDelay ?? (isSystemPoster ? .milliseconds(15) : .zero)
    }

    public func replaceWord(backspaceCount: Int, text: String) throws {
        try replaceWord(backspaceCount: backspaceCount, text: text, afterTextPosted: nil)
    }

    public func replaceWord(
        backspaceCount: Int,
        text: String,
        afterTextPosted: (() throws -> Void)?
    ) throws {
        guard backspaceCount >= 0 else {
            throw TextInjectionError.negativeBackspaceCount(backspaceCount)
        }

        if backspaceCount > 0 {
            Self.sleep(preBackspaceSettleDelay)
        }

        for index in 0..<backspaceCount {
            try poster.postKeyEvent(
                virtualKey: Self.deleteKeyCode,
                keyDown: true,
                flags: [],
                userData: eventTag
            )
            Self.sleep(keyHoldDelay)
            try poster.postKeyEvent(
                virtualKey: Self.deleteKeyCode,
                keyDown: false,
                flags: [],
                userData: eventTag
            )
            if index + 1 < backspaceCount {
                Self.sleep(interBackspaceDelay)
            }
        }

        let chunks = Self.chunkUTF16(text, maxChunkUnits: Self.maxUTF16ChunkSize)
        if backspaceCount > 0 && !chunks.isEmpty {
            Self.sleep(postBackspaceSettleDelay)
        }

        for (index, chunk) in chunks.enumerated() {
            try poster.postUnicodeEvent(utf16Units: chunk, keyDown: true, userData: eventTag)
            Self.sleep(keyHoldDelay)
            try poster.postUnicodeEvent(utf16Units: chunk, keyDown: false, userData: eventTag)
            if index + 1 < chunks.count {
                Self.sleep(interBackspaceDelay)
            }
        }

        try afterTextPosted?()

        if backspaceCount > 0 && !chunks.isEmpty {
            Self.sleep(postTextSettleDelay)
        }
    }

    private static func sleep(_ duration: Duration) {
        guard duration > .zero else { return }
        let comps = duration.components
        let seconds = Double(comps.seconds) + Double(comps.attoseconds) / 1e18
        if seconds > 0 {
            Thread.sleep(forTimeInterval: seconds)
        }
    }

    public func typeDiff(backspaceCount: Int, appendText: String) throws {
        try replaceWord(backspaceCount: backspaceCount, text: appendText)
    }

    public func pasteText(_ text: String) throws {
        let saved = clipboard.snapshot()
        clipboard.writeString(text)
        let writtenChangeCount = clipboard.changeCount
        defer {
            clipboard.restore(saved, expectedChangeCount: writtenChangeCount)
        }

        try poster.postKeyEvent(
            virtualKey: Self.pasteKeyCode,
            keyDown: true,
            flags: .maskCommand,
            userData: eventTag
        )
        try poster.postKeyEvent(
            virtualKey: Self.pasteKeyCode,
            keyDown: false,
            flags: .maskCommand,
            userData: eventTag
        )

        if pasteRestoreDelay > .zero {
            let comps = pasteRestoreDelay.components
            let seconds = Double(comps.seconds) + Double(comps.attoseconds) / 1e18
            if seconds > 0 {
                Thread.sleep(forTimeInterval: seconds)
            }
        }
    }

    public static func chunkUTF16(
        _ text: String,
        maxChunkUnits: Int = maxUTF16ChunkSize
    ) -> [[UniChar]] {
        guard !text.isEmpty else { return [] }
        let safeMax = max(2, maxChunkUnits)
        let units = Array(text.utf16)
        var chunks: [[UniChar]] = []
        var index = 0

        while index < units.count {
            var end = min(index + safeMax, units.count)
            if end < units.count {
                let lastUnit = units[end - 1]
                let nextUnit = units[end]
                if UTF16.isLeadSurrogate(lastUnit) && UTF16.isTrailSurrogate(nextUnit) && (end - index) > 1 {
                    end -= 1
                }
            }
            chunks.append(Array(units[index..<end]))
            index = end
        }
        return chunks
    }

    public static func expectedAckCount(backspaceCount: Int, text: String) -> Int {
        max(0, backspaceCount) + chunkUTF16(text, maxChunkUnits: maxUTF16ChunkSize).count
    }

    public func estimatedDuration(backspaceCount: Int, text: String) -> Duration {
        let bs = max(0, backspaceCount)
        let chunks = Self.chunkUTF16(text, maxChunkUnits: Self.maxUTF16ChunkSize).count
        var total: Duration = .zero
        if bs > 0 {
            total += preBackspaceSettleDelay
            total += keyHoldDelay * bs
            if bs > 1 {
                total += interBackspaceDelay * (bs - 1)
            }
        }
        if bs > 0 && chunks > 0 {
            total += postBackspaceSettleDelay
        }
        if chunks > 0 {
            total += keyHoldDelay * chunks
            if chunks > 1 {
                total += interBackspaceDelay * (chunks - 1)
            }
        }
        if bs > 0 && chunks > 0 {
            total += postTextSettleDelay
        }
        return total
    }
}
