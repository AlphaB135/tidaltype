import AppKit
import Foundation
import KeyPipeline
import LayoutKit
import Testing
@testable import TidalTypeAppCore

private struct MockSecureInputChecker: SecureInputChecking {
    let active: Bool

    func isSecureInputActive() -> Bool {
        active
    }
}

@MainActor
@Suite("ServiceHandler NSServices Tests")
struct ServiceHandlerTests {
    @Test("convertSelection translates QWERTY wrong-layout text to Thai and handles nil userData")
    func convertsEnglishTypedTextToThai() {
        var switchedTo: Language?
        let handler = ServiceHandler(
            secureInputChecker: MockSecureInputChecker(active: false),
            currentLanguageProvider: { .english },
            onLanguageConverted: { switchedTo = $0 }
        )

        let pboard = NSPasteboard.withUniqueName()
        defer { pboard.releaseGlobally() }
        pboard.clearContents()
        pboard.setString("l;ylfu", forType: .string)

        var errMsg: NSString?
        handler.convertSelection(pboard, userData: nil, error: &errMsg)

        #expect(errMsg == nil)
        #expect(pboard.string(forType: .string) == "สวัสดี")
        #expect(switchedTo == .thai)
    }

    @Test("convertSelection translates Thai Kedmanee wrong-layout text to English via utf8-plain-text")
    func convertsThaiTypedTextToEnglish() {
        var switchedTo: Language?
        let handler = ServiceHandler(
            secureInputChecker: MockSecureInputChecker(active: false),
            currentLanguageProvider: { .thai },
            onLanguageConverted: { switchedTo = $0 }
        )

        let pboard = NSPasteboard.withUniqueName()
        defer { pboard.releaseGlobally() }
        pboard.clearContents()
        pboard.setString("้ำสสน", forType: ServiceHandler.utf8PlainTextType)

        var errMsg: NSString?
        handler.convertSelection(pboard, userData: nil, error: &errMsg)

        #expect(errMsg == nil)
        #expect(pboard.string(forType: .string) == "hello")
        #expect(switchedTo == .english)
    }

    @Test("convertSelection sets errorPointer on empty pasteboard")
    func setsErrorOnEmptyPasteboard() {
        let handler = ServiceHandler(
            secureInputChecker: MockSecureInputChecker(active: false)
        )

        let pboard = NSPasteboard.withUniqueName()
        defer { pboard.releaseGlobally() }
        pboard.clearContents()

        var errMsg: NSString?
        handler.convertSelection(pboard, userData: nil, error: &errMsg)

        #expect(errMsg != nil)
        #expect(pboard.string(forType: .string) == nil)
    }

    @Test("convertSelection aborts when secure input is active")
    func abortsUnderSecureInput() {
        let handler = ServiceHandler(
            secureInputChecker: MockSecureInputChecker(active: true)
        )

        let pboard = NSPasteboard.withUniqueName()
        defer { pboard.releaseGlobally() }
        pboard.clearContents()
        pboard.setString("l;ylfu", forType: .string)

        var errMsg: NSString?
        handler.convertSelection(pboard, userData: nil, error: &errMsg)

        #expect(errMsg != nil)
        #expect(pboard.string(forType: .string) == "l;ylfu")
    }

    @Test("convertSelection rejects whitespace-only input without altering pasteboard or switching language")
    func rejectsWhitespaceOnlyInput() {
        var switchedTo: Language?
        let handler = ServiceHandler(
            secureInputChecker: MockSecureInputChecker(active: false),
            currentLanguageProvider: { .english },
            onLanguageConverted: { switchedTo = $0 }
        )

        let pboard = NSPasteboard.withUniqueName()
        defer { pboard.releaseGlobally() }
        pboard.clearContents()
        pboard.setString("   \t\n", forType: .string)
        let beforeCount = pboard.changeCount

        var errMsg: NSString?
        handler.convertSelection(pboard, userData: nil, error: &errMsg)

        #expect(errMsg != nil)
        #expect(pboard.changeCount == beforeCount)
        #expect(pboard.string(forType: .string) == "   \t\n")
        #expect(switchedTo == nil)
    }

    @Test("convertSelection leaves pasteboard and language untouched on emoji-only no-op input")
    func leavesEmojiOnlyNoOpUntouched() {
        var switchedTo: Language?
        let handler = ServiceHandler(
            secureInputChecker: MockSecureInputChecker(active: false),
            currentLanguageProvider: { .english },
            onLanguageConverted: { switchedTo = $0 }
        )

        let pboard = NSPasteboard.withUniqueName()
        defer { pboard.releaseGlobally() }
        pboard.clearContents()
        let emojiString = "\u{1F389}\u{1F680}"
        let item = NSPasteboardItem()
        item.setString(emojiString, forType: .string)
        item.setData(Data([0x01, 0x02, 0x03]), forType: NSPasteboard.PasteboardType("public.rtf"))
        pboard.writeObjects([item])
        let beforeCount = pboard.changeCount

        var errMsg: NSString?
        handler.convertSelection(pboard, userData: nil, error: &errMsg)

        #expect(errMsg != nil)
        #expect(pboard.changeCount == beforeCount)
        #expect(pboard.string(forType: .string) == emojiString)
        #expect(pboard.data(forType: NSPasteboard.PasteboardType("public.rtf")) == Data([0x01, 0x02, 0x03]))
        #expect(switchedTo == nil)
    }

    @Test("convertSelection translates ASCII QWERTY punctuation-only string under Thai TIS to Thai")
    func convertsQWERTYPunctuationUnderThaiTIS() {
        var switchedTo: Language?
        let handler = ServiceHandler(
            secureInputChecker: MockSecureInputChecker(active: false),
            currentLanguageProvider: { .thai },
            onLanguageConverted: { switchedTo = $0 }
        )

        let pboard = NSPasteboard.withUniqueName()
        defer { pboard.releaseGlobally() }
        pboard.clearContents()
        pboard.setString("[]';", forType: .string)

        var errMsg: NSString?
        handler.convertSelection(pboard, userData: nil, error: &errMsg)

        #expect(errMsg == nil)
        #expect(pboard.string(forType: .string) == "บลงว")
        #expect(switchedTo == .thai)
    }
}
