import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation
import LangEngine
import LayoutKit

public struct WordBeforeCaret: Equatable, Sendable {
    public let word: String
    public let trailingSpaces: String
    public let utf16Location: Int
    public let utf16Length: Int

    public init(
        word: String,
        trailingSpaces: String = "",
        utf16Location: Int,
        utf16Length: Int
    ) {
        self.word = word
        self.trailingSpaces = trailingSpaces
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
    }
}

public enum AXRangeReplacementOutcome: Equatable, Sendable {
    case replaced
    case unchangedFallbackSafe
    case abortedDoNotFallback
}

public protocol AccessibilitySelecting: Sendable {
    func readSelectedText() -> String?
    func writeSelectedText(_ text: String) -> Bool
    func writeSelectedTextOutcome(_ text: String) -> AXRangeReplacementOutcome
    func isFocusedElementSecure() -> Bool
    func tryReplaceTrailingText(_ expectedOriginal: String, with replacement: String) -> Bool
    func tryReplaceTrailingTextOutcome(_ expectedOriginal: String, with replacement: String) -> AXRangeReplacementOutcome
    func readWordBeforeCaret() -> WordBeforeCaret?
    func replaceRange(utf16Location: Int, utf16Length: Int, expectedOriginal: String, with replacement: String) -> Bool
    func replaceRangeOutcome(utf16Location: Int, utf16Length: Int, expectedOriginal: String, with replacement: String) -> AXRangeReplacementOutcome
}

public extension AccessibilitySelecting {
    func writeSelectedTextOutcome(_ text: String) -> AXRangeReplacementOutcome {
        writeSelectedText(text) ? .replaced : .unchangedFallbackSafe
    }

    func isFocusedElementSecure() -> Bool {
        false
    }

    func tryReplaceTrailingText(_ expectedOriginal: String, with replacement: String) -> Bool {
        false
    }

    func tryReplaceTrailingTextOutcome(_ expectedOriginal: String, with replacement: String) -> AXRangeReplacementOutcome {
        if tryReplaceTrailingText(expectedOriginal, with: replacement) {
            return .replaced
        }
        if let match = readWordBeforeCaret(),
           (match.word + match.trailingSpaces) == expectedOriginal {
            return replaceRangeOutcome(
                utf16Location: match.utf16Location,
                utf16Length: match.utf16Length,
                expectedOriginal: expectedOriginal,
                with: replacement
            )
        }
        return .unchangedFallbackSafe
    }

    func readWordBeforeCaret() -> WordBeforeCaret? {
        nil
    }

    func replaceRange(utf16Location: Int, utf16Length: Int, expectedOriginal: String, with replacement: String) -> Bool {
        false
    }

    func replaceRangeOutcome(utf16Location: Int, utf16Length: Int, expectedOriginal: String, with replacement: String) -> AXRangeReplacementOutcome {
        replaceRange(
            utf16Location: utf16Location,
            utf16Length: utf16Length,
            expectedOriginal: expectedOriginal,
            with: replacement
        ) ? .replaced : .unchangedFallbackSafe
    }
}

public struct SystemSecureInputChecker: SecureInputChecking {
    private let axClient: any AccessibilitySelecting
    private let carbonSecureInputProvider: @Sendable () -> Bool

    public init(
        axClient: any AccessibilitySelecting = SystemAccessibilitySelecting(),
        carbonSecureInputProvider: @escaping @Sendable () -> Bool = { IsSecureEventInputEnabled() }
    ) {
        self.axClient = axClient
        self.carbonSecureInputProvider = carbonSecureInputProvider
    }

    public func isSecureInputActive() -> Bool {
        if carbonSecureInputProvider() {
            return true
        }
        return axClient.isFocusedElementSecure()
    }

    public func isFastInProcessSecureInputActive() -> Bool? {
        carbonSecureInputProvider() ? true : nil
    }
}

public protocol PasteboardAccessing: Sendable {
    var changeCount: Int { get }
    func snapshot() -> [[String: Data]]
    func restore(_ snapshot: [[String: Data]], expectedChangeCount: Int)
    func readString() -> String?
    func writeString(_ text: String)
    func postTaggedCopy() throws
    func postTaggedPaste() throws
}

public enum SelectionConversionMethod: Equatable, Sendable {
    case accessibility
    case pasteboardFallback
}

public struct SelectionConversionResult: Equatable, Sendable {
    public let original: String
    public let converted: String
    public let targetLanguage: Language
    public let method: SelectionConversionMethod

    public init(
        original: String,
        converted: String,
        targetLanguage: Language,
        method: SelectionConversionMethod
    ) {
        self.original = original
        self.converted = converted
        self.targetLanguage = targetLanguage
        self.method = method
    }
}

public final class SystemAccessibilitySelecting: AccessibilitySelecting, @unchecked Sendable {
    public init() {}

    public func readSelectedText() -> String? {
        guard let focused = focusedElement() else { return nil }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(focused, kAXSelectedTextAttribute as CFString, &value)
        guard status == .success else { return nil }
        return value as? String
    }

    public func writeSelectedText(_ text: String) -> Bool {
        writeSelectedTextOutcome(text) == .replaced
    }

    public func writeSelectedTextOutcome(_ text: String) -> AXRangeReplacementOutcome {
        guard !IsSecureEventInputEnabled() else { return .abortedDoNotFallback }
        guard let focused = focusedElement() else { return .unchangedFallbackSafe }
        guard !isElementSecure(focused), !IsSecureEventInputEnabled() else { return .abortedDoNotFallback }
        guard readRole(on: focused) != "AXWebArea" else { return .unchangedFallbackSafe }
        guard isAttributeSettable(kAXSelectedTextAttribute as String, on: focused) else { return .unchangedFallbackSafe }

        guard let beforeSelected = readSelectedText(on: focused), !beforeSelected.isEmpty else {
            return .unchangedFallbackSafe
        }
        if beforeSelected == text {
            return .replaced
        }

        let beforeRange = readSelectedRange(on: focused)
        let beforeValue = readValue(on: focused)

        // Re-validate selection and secure state immediately before writing.
        guard !IsSecureEventInputEnabled(),
              !isElementSecure(focused),
              readSelectedText(on: focused) == beforeSelected else {
            return .abortedDoNotFallback
        }
        if let beforeRange {
            guard let currentRange = readSelectedRange(on: focused),
                  currentRange.location == beforeRange.location,
                  currentRange.length == beforeRange.length else {
                return .abortedDoNotFallback
            }
        }
        if let beforeValue {
            guard readValue(on: focused) == beforeValue else {
                return .abortedDoNotFallback
            }
        }

        let writeStatus = AXUIElementSetAttributeValue(
            focused,
            kAXSelectedTextAttribute as CFString,
            text as CFTypeRef
        )

        // Verify via readback that the target app actually mutated the selected text instead of silently no-oping,
        // and only allow pasteboard fallback when we can prove BOTH the document and original selection are still intact.
        if let beforeRange, beforeRange.length > 0, let beforeValue {
            guard let afterValue = readValue(on: focused) else {
                return .abortedDoNotFallback
            }
            if writeStatus == .success {
                let nsBefore = beforeValue as NSString
                if beforeRange.location >= 0,
                   beforeRange.location + beforeRange.length <= nsBefore.length {
                    let expectedAfter = nsBefore.replacingCharacters(
                        in: NSRange(location: beforeRange.location, length: beforeRange.length),
                        with: text
                    )
                    if afterValue == expectedAfter {
                        return .replaced
                    }
                }
            }
            guard afterValue == beforeValue,
                  let afterRange = readSelectedRange(on: focused),
                  afterRange.location == beforeRange.location,
                  afterRange.length == beforeRange.length,
                  readSelectedText(on: focused) == beforeSelected else {
                return .abortedDoNotFallback
            }
            return .unchangedFallbackSafe
        }

        guard let afterSelected = readSelectedText(on: focused) else {
            return .abortedDoNotFallback
        }
        if writeStatus == .success && (afterSelected.isEmpty || afterSelected == text) {
            return .replaced
        }
        if afterSelected == beforeSelected {
            if let beforeRange {
                guard let afterRange = readSelectedRange(on: focused),
                      afterRange.location == beforeRange.location,
                      afterRange.length == beforeRange.length else {
                    return .abortedDoNotFallback
                }
            }
            return .unchangedFallbackSafe
        }
        return .abortedDoNotFallback
    }

    public func isFocusedElementSecure() -> Bool {
        guard let focused = focusedElement() else { return false }
        return isElementSecure(focused)
    }

    private func isElementSecure(_ element: AXUIElement) -> Bool {
        var subroleRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)
        guard status == .success, let subrole = subroleRef as? String else {
            return false
        }
        return subrole == (kAXSecureTextFieldSubrole as String)
    }

    private func isAttributeSettable(_ attribute: String, on element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(element, attribute as CFString, &settable)
        return status == .success && settable.boolValue
    }

    private func readRole(on element: AXUIElement) -> String? {
        var roleRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        guard status == .success else { return nil }
        return roleRef as? String
    }

    private func readSelectedText(on element: AXUIElement) -> String? {
        var valueRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &valueRef)
        guard status == .success else { return nil }
        return valueRef as? String
    }

    private func readValue(on element: AXUIElement) -> String? {
        var valueRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef)
        guard status == .success else { return nil }
        return valueRef as? String
    }

    private func readSelectedRange(on element: AXUIElement) -> CFRange? {
        var rangeRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef)
        guard status == .success, let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else {
            return nil
        }
        let rangeAXValue = unsafeDowncast(rangeRef, to: AXValue.self)
        var range = CFRange()
        guard AXValueGetValue(rangeAXValue, .cfRange, &range) else {
            return nil
        }
        return range
    }

    private func replaceRangeVerified(
        on focused: AXUIElement,
        replaceStart: Int,
        expectedUTF16Len: Int,
        expectedOriginal: String,
        originalCaret: CFRange,
        fullText: String,
        with replacement: String
    ) -> AXRangeReplacementOutcome {
        guard !IsSecureEventInputEnabled(), !isElementSecure(focused) else {
            return .abortedDoNotFallback
        }
        // Pre-check settability before touching selection so unsupported elements never flash/leave highlighted text.
        guard readRole(on: focused) != "AXWebArea",
              isAttributeSettable(kAXSelectedTextRangeAttribute as String, on: focused),
              isAttributeSettable(kAXSelectedTextAttribute as String, on: focused) else {
            return .unchangedFallbackSafe
        }
        if expectedOriginal == replacement {
            return .replaced
        }

        var targetCFRange = CFRange(location: replaceStart, length: expectedUTF16Len)
        guard let targetRangeAX = AXValueCreate(.cfRange, &targetCFRange) else {
            return .unchangedFallbackSafe
        }
        guard AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, targetRangeAX) == .success else {
            guard readValue(on: focused) == fullText,
                  let currentRange = readSelectedRange(on: focused),
                  currentRange.length == 0,
                  currentRange.location == originalCaret.location else {
                return .abortedDoNotFallback
            }
            return .unchangedFallbackSafe
        }

        // Re-validate document text, selection range, selected slice, and secure state immediately before writing.
        guard !IsSecureEventInputEnabled(),
              !isElementSecure(focused),
              readValue(on: focused) == fullText,
              let armedRange = readSelectedRange(on: focused),
              armedRange.location == targetCFRange.location,
              armedRange.length == targetCFRange.length,
              readSelectedText(on: focused) == expectedOriginal else {
            if readValue(on: focused) == fullText,
               let currentRange = readSelectedRange(on: focused),
               currentRange.location == targetCFRange.location,
               currentRange.length == targetCFRange.length {
                var restoreRange = originalCaret
                if let restoreAX = AXValueCreate(.cfRange, &restoreRange) {
                    _ = AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, restoreAX)
                }
            }
            return .abortedDoNotFallback
        }

        let writeStatus = AXUIElementSetAttributeValue(
            focused,
            kAXSelectedTextAttribute as CFString,
            replacement as CFTypeRef
        )
        let afterText = readValue(on: focused)
        if writeStatus == .success, let updatedText = afterText {
            let nsBefore = fullText as NSString
            let expectedUpdatedText = nsBefore.replacingCharacters(
                in: NSRange(location: replaceStart, length: expectedUTF16Len),
                with: replacement
            )
            if updatedText == expectedUpdatedText {
                let replacementUTF16Len = (replacement as NSString).length
                let expectedEnd = replaceStart + replacementUTF16Len
                if let postRange = readSelectedRange(on: focused),
                   postRange.length == 0,
                   postRange.location == expectedEnd {
                    return .replaced
                }
                var endCaret = CFRange(location: expectedEnd, length: 0)
                if let endCaretAX = AXValueCreate(.cfRange, &endCaret),
                   AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, endCaretAX) == .success,
                   let verifiedEndRange = readSelectedRange(on: focused),
                   verifiedEndRange.length == 0,
                   verifiedEndRange.location == expectedEnd {
                    return .replaced
                }
                return .abortedDoNotFallback
            }
        }

        // Only restore the caret and permit CGEvent fallback when we can prove the document text is still
        // untouched and the caret is safely back at originalCaret; otherwise abort without speculative backspaces.
        guard afterText == fullText else {
            return .abortedDoNotFallback
        }
        if let currentRange = readSelectedRange(on: focused),
           currentRange.location == targetCFRange.location,
           currentRange.length == targetCFRange.length {
            var restoreRange = originalCaret
            if let restoreAX = AXValueCreate(.cfRange, &restoreRange) {
                _ = AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, restoreAX)
            }
        }
        guard let restoredRange = readSelectedRange(on: focused),
              restoredRange.length == 0,
              restoredRange.location == originalCaret.location else {
            return .abortedDoNotFallback
        }
        return .unchangedFallbackSafe
    }

    public func tryReplaceTrailingText(_ expectedOriginal: String, with replacement: String) -> Bool {
        tryReplaceTrailingTextOutcome(expectedOriginal, with: replacement) == .replaced
    }

    public func tryReplaceTrailingTextOutcome(_ expectedOriginal: String, with replacement: String) -> AXRangeReplacementOutcome {
        guard !expectedOriginal.isEmpty else { return .unchangedFallbackSafe }
        guard !IsSecureEventInputEnabled() else { return .abortedDoNotFallback }
        guard let focused = focusedElement() else { return .unchangedFallbackSafe }
        guard !isElementSecure(focused), !IsSecureEventInputEnabled() else { return .abortedDoNotFallback }

        guard let fullText = readValue(on: focused),
              let caretRange = readSelectedRange(on: focused),
              caretRange.length == 0,
              caretRange.location >= 0 else {
            return .unchangedFallbackSafe
        }

        let nsFull = fullText as NSString
        let nsExpected = expectedOriginal as NSString
        let expectedUTF16Len = nsExpected.length
        guard caretRange.location >= expectedUTF16Len,
              caretRange.location <= nsFull.length else {
            return .unchangedFallbackSafe
        }

        let replaceStart = caretRange.location - expectedUTF16Len
        let slice = nsFull.substring(with: NSRange(location: replaceStart, length: expectedUTF16Len))
        guard slice == expectedOriginal else {
            return .unchangedFallbackSafe
        }

        return replaceRangeVerified(
            on: focused,
            replaceStart: replaceStart,
            expectedUTF16Len: expectedUTF16Len,
            expectedOriginal: expectedOriginal,
            originalCaret: caretRange,
            fullText: fullText,
            with: replacement
        )
    }

    public static func extractWordBeforeCaret(
        in fullText: String,
        caretUTF16Location: Int,
        maxWordScalars: Int = 128,
        maxTrailingSpaces: Int = 8
    ) -> WordBeforeCaret? {
        let nsFull = fullText as NSString
        guard caretUTF16Location > 0, caretUTF16Location <= nsFull.length else {
            return nil
        }

        let maxLookbackUnits = max((maxWordScalars + maxTrailingSpaces) * 2 + 8, 256)
        var sliceStart = max(0, caretUTF16Location - maxLookbackUnits)
        if sliceStart > 0 {
            let firstUnit = nsFull.character(at: sliceStart)
            if firstUnit >= 0xDC00 && firstUnit <= 0xDFFF {
                sliceStart += 1
            }
        }
        guard sliceStart < caretUTF16Location else {
            return nil
        }

        let prefixSlice = nsFull.substring(with: NSRange(location: sliceStart, length: caretUTF16Location - sliceStart))
        let scalars = Array(prefixSlice.unicodeScalars)
        guard !scalars.isEmpty else {
            return nil
        }

        func isLineOrTabBreak(_ s: Unicode.Scalar) -> Bool {
            s == "\n" || s == "\r" || s == "\t" || s == "\u{000B}" || s == "\u{000C}" || s == "\u{0085}" || s == "\u{2028}" || s == "\u{2029}"
        }
        func isAnyWhitespace(_ s: Unicode.Scalar) -> Bool {
            s == " " || s == "\u{00A0}" || isLineOrTabBreak(s)
        }

        var idx = scalars.count
        var spaceCount = 0
        while idx > 0 && scalars[idx - 1] == " " {
            spaceCount += 1
            if spaceCount > maxTrailingSpaces {
                return nil
            }
            idx -= 1
        }
        guard idx > 0, !isLineOrTabBreak(scalars[idx - 1]), !isAnyWhitespace(scalars[idx - 1]) else {
            return nil
        }

        let wordEnd = idx
        var wordStart = idx
        while wordStart > 0 && !isAnyWhitespace(scalars[wordStart - 1]) {
            wordStart -= 1
            if wordEnd - wordStart > maxWordScalars {
                return nil
            }
        }
        guard wordStart < wordEnd else {
            return nil
        }
        // If we hit the artificial lookback cut mid-word without reaching whitespace or start of string, refuse.
        if wordStart == 0 && sliceStart > 0 {
            return nil
        }

        let word = String(String.UnicodeScalarView(scalars[wordStart..<wordEnd]))
        let trailingSpaces = String(repeating: " ", count: spaceCount)
        let utf16Length = (word + trailingSpaces).utf16.count
        let utf16Location = caretUTF16Location - utf16Length
        guard utf16Location >= 0, utf16Length > 0 else {
            return nil
        }
        return WordBeforeCaret(
            word: word,
            trailingSpaces: trailingSpaces,
            utf16Location: utf16Location,
            utf16Length: utf16Length
        )
    }

    public func readWordBeforeCaret() -> WordBeforeCaret? {
        guard !IsSecureEventInputEnabled(), let focused = focusedElement() else {
            return nil
        }
        guard !isElementSecure(focused), !IsSecureEventInputEnabled() else {
            return nil
        }

        var rangeRef: CFTypeRef?
        let rangeStatus = AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef)
        guard rangeStatus == .success, let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else {
            return nil
        }
        let rangeAXValue = unsafeDowncast(rangeRef, to: AXValue.self)
        var caretRange = CFRange()
        guard AXValueGetValue(rangeAXValue, .cfRange, &caretRange),
              caretRange.length == 0,
              caretRange.location > 0 else {
            return nil
        }

        guard !IsSecureEventInputEnabled(), !isElementSecure(focused) else {
            return nil
        }
        var valueRef: CFTypeRef?
        let valStatus = AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &valueRef)
        guard valStatus == .success, let fullText = valueRef as? String else {
            return nil
        }

        return Self.extractWordBeforeCaret(in: fullText, caretUTF16Location: caretRange.location)
    }

    public func replaceRange(
        utf16Location: Int,
        utf16Length: Int,
        expectedOriginal: String,
        with replacement: String
    ) -> Bool {
        replaceRangeOutcome(
            utf16Location: utf16Location,
            utf16Length: utf16Length,
            expectedOriginal: expectedOriginal,
            with: replacement
        ) == .replaced
    }

    public func replaceRangeOutcome(
        utf16Location: Int,
        utf16Length: Int,
        expectedOriginal: String,
        with replacement: String
    ) -> AXRangeReplacementOutcome {
        guard utf16Location >= 0, utf16Length > 0, !expectedOriginal.isEmpty else {
            return .abortedDoNotFallback
        }
        guard !IsSecureEventInputEnabled() else {
            return .abortedDoNotFallback
        }
        guard let focused = focusedElement() else {
            return .abortedDoNotFallback
        }
        guard !isElementSecure(focused), !IsSecureEventInputEnabled() else {
            return .abortedDoNotFallback
        }

        guard let originalCaret = readSelectedRange(on: focused),
              originalCaret.length == 0,
              originalCaret.location == utf16Location + utf16Length else {
            return .abortedDoNotFallback
        }

        guard let fullText = readValue(on: focused) else {
            return .abortedDoNotFallback
        }
        let nsFull = fullText as NSString
        guard utf16Location + utf16Length <= nsFull.length else {
            return .abortedDoNotFallback
        }
        let currentSlice = nsFull.substring(with: NSRange(location: utf16Location, length: utf16Length))
        guard currentSlice == expectedOriginal else {
            return .abortedDoNotFallback
        }

        return replaceRangeVerified(
            on: focused,
            replaceStart: utf16Location,
            expectedUTF16Len: utf16Length,
            expectedOriginal: expectedOriginal,
            originalCaret: originalCaret,
            fullText: fullText,
            with: replacement
        )
    }

    private func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.05)
        var focusedRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard status == .success, let focusedRef else {
            return nil
        }
        guard CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let element = unsafeDowncast(focusedRef, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.05)
        return element
    }
}

public final class SystemPasteboardAccessing: PasteboardAccessing, @unchecked Sendable {
    public static let copyKeyCode: CGKeyCode = CGKeyCode(kVK_ANSI_C)
    public static let pasteKeyCode: CGKeyCode = CGKeyCode(kVK_ANSI_V)

    private let clipboard: SystemClipboardProvider
    private let poster: SystemSyntheticEventPoster
    private let eventTag: Int64

    public init(eventTag: Int64 = SyntheticEventTag.selectionClipboard) {
        self.eventTag = eventTag
        self.clipboard = SystemClipboardProvider()
        self.poster = SystemSyntheticEventPoster(eventTag: eventTag)
    }

    public var changeCount: Int {
        clipboard.changeCount
    }

    public func snapshot() -> [[String: Data]] {
        clipboard.snapshot()
    }

    public func restore(_ snapshot: [[String: Data]], expectedChangeCount: Int) {
        clipboard.restore(snapshot, expectedChangeCount: expectedChangeCount)
    }

    public func readString() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    public func writeString(_ text: String) {
        clipboard.writeString(text)
    }

    public func postTaggedCopy() throws {
        try poster.postKeyEvent(virtualKey: Self.copyKeyCode, keyDown: true, flags: .maskCommand, userData: eventTag)
        try poster.postKeyEvent(virtualKey: Self.copyKeyCode, keyDown: false, flags: .maskCommand, userData: eventTag)
    }

    public func postTaggedPaste() throws {
        try poster.postKeyEvent(virtualKey: Self.pasteKeyCode, keyDown: true, flags: .maskCommand, userData: eventTag)
        try poster.postKeyEvent(virtualKey: Self.pasteKeyCode, keyDown: false, flags: .maskCommand, userData: eventTag)
    }
}

public final class SelectionConverter: @unchecked Sendable {
    public let axClient: any AccessibilitySelecting
    public let pasteboard: any PasteboardAccessing
    public let secureInputChecker: any SecureInputChecking
    public let mapper: LayoutMapper
    public let pollInterval: Duration
    public let pollTimeout: Duration
    public let restoreDelay: Duration

    public init(
        axClient: any AccessibilitySelecting = SystemAccessibilitySelecting(),
        pasteboard: any PasteboardAccessing = SystemPasteboardAccessing(),
        secureInputChecker: (any SecureInputChecking)? = nil,
        mapper: LayoutMapper = LayoutMapper(),
        pollInterval: Duration = .milliseconds(5),
        pollTimeout: Duration = .milliseconds(150),
        restoreDelay: Duration = .milliseconds(120)
    ) {
        self.axClient = axClient
        self.pasteboard = pasteboard
        self.secureInputChecker = secureInputChecker ?? SystemSecureInputChecker(axClient: axClient)
        self.mapper = mapper
        self.pollInterval = pollInterval
        self.pollTimeout = pollTimeout
        self.restoreDelay = restoreDelay
    }

    public static func convertText(
        _ text: String,
        currentLanguage: Language,
        mapper: LayoutMapper = LayoutMapper(),
        thaiLayout: KeyboardLayoutID = .thaiKedmanee,
        englishLayout: KeyboardLayoutID = .usQwerty
    ) -> (converted: String, targetLanguage: Language) {
        var thaiCount = 0
        var asciiAlphaCount = 0
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x0E00 && scalar.value <= 0x0E7F {
                thaiCount += 1
            } else if (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) {
                asciiAlphaCount += 1
            }
        }

        let from: KeyboardLayoutID
        let to: KeyboardLayoutID
        let targetLanguage: Language

        if thaiCount > asciiAlphaCount {
            from = thaiLayout
            to = englishLayout
            targetLanguage = .english
        } else if asciiAlphaCount > thaiCount {
            from = englishLayout
            to = thaiLayout
            targetLanguage = .thai
        } else if currentLanguage == .thai {
            from = thaiLayout
            to = englishLayout
            targetLanguage = .english
        } else {
            from = englishLayout
            to = thaiLayout
            targetLanguage = .thai
        }

        let converted = mapper.translateString(text, from: from, to: to)
        if currentLanguage == .thai,
           thaiLayout == .thaiKedmanee,
           targetLanguage == .english,
           let laughReplacement = CorrectionDecider.thaiLaughNumericReplacement(
               rawBuffer: text,
               englishBuffer: converted
           ) {
            return (converted: laughReplacement, targetLanguage: .thai)
        }
        return (converted: converted, targetLanguage: targetLanguage)
    }

    @discardableResult
    public func convertWordBeforeCaret(
        currentLanguage: Language,
        inputSourceController: (any InputSourceControlling)?,
        preferAXRangeReplacement: Bool = true,
        fallbackReplace: ((_ match: WordBeforeCaret, _ convertedWord: String, _ targetLanguage: Language) throws -> Bool)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil,
        thaiLayout: KeyboardLayoutID = .thaiKedmanee,
        englishLayout: KeyboardLayoutID = .usQwerty,
        onAXReplaced: ((_ match: WordBeforeCaret, _ convertedWord: String, _ targetLanguage: Language) -> Void)? = nil
    ) throws -> SelectionConversionResult? {
        if isCancelled?() == true {
            return nil
        }
        if secureInputChecker.isSecureInputActive() || axClient.isFocusedElementSecure() {
            return nil
        }
        guard let match = axClient.readWordBeforeCaret(), !match.word.isEmpty else {
            return nil
        }
        if isCancelled?() == true {
            return nil
        }

        let (convertedWord, targetLanguage) = Self.convertText(
            match.word,
            currentLanguage: currentLanguage,
            mapper: mapper,
            thaiLayout: thaiLayout,
            englishLayout: englishLayout
        )
        guard convertedWord != match.word else {
            return nil
        }

        let expectedOriginal = match.word + match.trailingSpaces
        let fullReplacement = convertedWord + match.trailingSpaces
        let axOutcome: AXRangeReplacementOutcome
        if preferAXRangeReplacement {
            axOutcome = axClient.replaceRangeOutcome(
                utf16Location: match.utf16Location,
                utf16Length: match.utf16Length,
                expectedOriginal: expectedOriginal,
                with: fullReplacement
            )
        } else {
            axOutcome = .unchangedFallbackSafe
        }

        switch axOutcome {
        case .abortedDoNotFallback:
            return nil
        case .unchangedFallbackSafe:
            guard let fallbackReplace else {
                return nil
            }
            if isCancelled?() == true {
                return nil
            }
            if secureInputChecker.isSecureInputActive() || axClient.isFocusedElementSecure() {
                return nil
            }
            guard try fallbackReplace(match, convertedWord, targetLanguage) else {
                return nil
            }
            return SelectionConversionResult(
                original: match.word,
                converted: convertedWord,
                targetLanguage: targetLanguage,
                method: .accessibility
            )
        case .replaced:
            onAXReplaced?(match, convertedWord, targetLanguage)
        }

        if isCancelled?() == true {
            return nil
        }

        if targetLanguage != currentLanguage, let inputSourceController {
            let cancelled = isCancelled ?? { false }
            if Thread.isMainThread {
                try inputSourceController.selectLanguage(targetLanguage)
            } else {
                try inputSourceController.selectLanguageFromWorker(targetLanguage, isCancelled: cancelled)
                _ = inputSourceController.waitForPendingWorkerSwitch(
                    timeout: .milliseconds(40),
                    isCancelled: cancelled
                )
            }
        }
        return SelectionConversionResult(
            original: match.word,
            converted: convertedWord,
            targetLanguage: targetLanguage,
            method: .accessibility
        )
    }

    @discardableResult
    public func convertActiveSelection(
        currentLanguage: Language,
        inputSourceController: (any InputSourceControlling)?,
        isCancelled: (@Sendable () -> Bool)? = nil,
        thaiLayout: KeyboardLayoutID = .thaiKedmanee,
        englishLayout: KeyboardLayoutID = .usQwerty
    ) throws -> SelectionConversionResult? {
        if isCancelled?() == true {
            return nil
        }
        if secureInputChecker.isSecureInputActive() || axClient.isFocusedElementSecure() {
            return nil
        }

        if let selected = axClient.readSelectedText(), !selected.isEmpty {
            if isCancelled?() == true {
                return nil
            }
            let (converted, targetLanguage) = Self.convertText(
                selected,
                currentLanguage: currentLanguage,
                mapper: mapper,
                thaiLayout: thaiLayout,
                englishLayout: englishLayout
            )
            switch axClient.writeSelectedTextOutcome(converted) {
            case .replaced:
                if targetLanguage != currentLanguage, let inputSourceController {
                    let cancelled = isCancelled ?? { false }
                    if Thread.isMainThread {
                        try inputSourceController.selectLanguage(targetLanguage)
                    } else {
                        try inputSourceController.selectLanguageFromWorker(targetLanguage, isCancelled: cancelled)
                    }
                }
                return SelectionConversionResult(
                    original: selected,
                    converted: converted,
                    targetLanguage: targetLanguage,
                    method: .accessibility
                )
            case .abortedDoNotFallback:
                return nil
            case .unchangedFallbackSafe:
                break
            }
        }

        if isCancelled?() == true {
            return nil
        }

        let snap = pasteboard.snapshot()
        let beforeCount = pasteboard.changeCount
        var expectedRestoreCount: Int?
        defer {
            if let expectedRestoreCount {
                pasteboard.restore(snap, expectedChangeCount: expectedRestoreCount)
            }
        }

        try pasteboard.postTaggedCopy()

        let deadline = ContinuousClock.now + pollTimeout
        while pasteboard.changeCount == beforeCount && ContinuousClock.now < deadline {
            if isCancelled?() == true {
                return nil
            }
            Self.sleep(pollInterval)
        }

        if isCancelled?() == true {
            return nil
        }

        let afterCopyCount = pasteboard.changeCount
        guard afterCopyCount != beforeCount else {
            return nil
        }
        expectedRestoreCount = afterCopyCount

        guard let copied = pasteboard.readString(), !copied.isEmpty else {
            return nil
        }

        let (converted, targetLanguage) = Self.convertText(
            copied,
            currentLanguage: currentLanguage,
            mapper: mapper,
            thaiLayout: thaiLayout,
            englishLayout: englishLayout
        )

        pasteboard.writeString(converted)
        let wroteCount = pasteboard.changeCount
        expectedRestoreCount = wroteCount
        try pasteboard.postTaggedPaste()

        Self.sleep(restoreDelay)
        pasteboard.restore(snap, expectedChangeCount: wroteCount)
        expectedRestoreCount = nil

        if isCancelled?() == true {
            return nil
        }

        if targetLanguage != currentLanguage, let inputSourceController {
            let cancelled = isCancelled ?? { false }
            if Thread.isMainThread {
                try inputSourceController.selectLanguage(targetLanguage)
            } else {
                try inputSourceController.selectLanguageFromWorker(targetLanguage, isCancelled: cancelled)
            }
        }
        return SelectionConversionResult(
            original: copied,
            converted: converted,
            targetLanguage: targetLanguage,
            method: .pasteboardFallback
        )
    }

    private static func sleep(_ duration: Duration) {
        guard duration > .zero else { return }
        let comps = duration.components
        let seconds = Double(comps.seconds) + Double(comps.attoseconds) / 1e18
        if seconds > 0 {
            Thread.sleep(forTimeInterval: seconds)
        }
    }
}
