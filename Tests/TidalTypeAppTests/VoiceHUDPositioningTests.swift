import CoreGraphics
import Foundation
import Testing
@testable import TidalTypeAppCore
import VoiceKit

@Suite("VoiceHUD Positioning & Presentation Tests")
struct VoiceHUDPositioningTests {
    private static func containsEmoji(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (v >= 0x1F300 && v <= 0x1FAFF)
                || (v >= 0x2600 && v <= 0x27BF)
                || (v >= 0xFE00 && v <= 0xFE0F) {
                return true
            }
        }
        return false
    }

    @Test("VoiceHUDPresentation maps all VoiceSessionState cases with SF Symbols, zero emojis, and secret redaction")
    func presentationStatesAndRedaction() {
        #expect(VoiceHUDPresentation.from(.idle) == nil)

        let connecting = VoiceHUDPresentation.from(.connecting)
        #expect(connecting?.symbolName == "waveform")
        #expect(connecting?.title == "Connecting...")
        #expect(connecting?.tone == .neutral)
        #expect(connecting?.isPulsing == false)
        #expect(connecting?.autoDismissInterval == nil)

        let listening = VoiceHUDPresentation.from(.listening)
        #expect(listening?.symbolName == "mic.fill")
        #expect(listening?.title == "Listening...")
        #expect(listening?.tone == .recording)
        #expect(listening?.isPulsing == true)
        #expect(listening?.autoDismissInterval == nil)

        let finishing = VoiceHUDPresentation.from(.finishing)
        #expect(finishing?.symbolName == "waveform")
        #expect(finishing?.title == "Transcribing...")
        #expect(finishing?.tone == .processing)
        #expect(finishing?.isPulsing == false)
        #expect(finishing?.autoDismissInterval == nil)

        let errorPres = VoiceHUDPresentation.from(.error("Request failed ?key=AIzaSySecret1234567890 and x-goog-api-key: AIzaSyAnotherSecret"))
        #expect(errorPres?.symbolName == "exclamationmark.triangle.fill")
        #expect(errorPres?.tone == .error)
        #expect(errorPres?.isPulsing == false)
        #expect(errorPres?.autoDismissInterval == 3.0)
        if let title = errorPres?.title {
            #expect(!title.isEmpty)
            #expect(!title.contains("AIzaSySecret1234567890"))
            #expect(!title.contains("AIzaSyAnotherSecret"))
            #expect(!Self.containsEmoji(title))
        }

        let blankErr = VoiceHUDPresentation.from(.error("   \n\t  "))
        #expect(blankErr?.title == "Voice typing failed.")

        for pres in [connecting, listening, finishing, errorPres, blankErr] {
            if let pres {
                #expect(!Self.containsEmoji(pres.title))
                #expect(!Self.containsEmoji(pres.symbolName))
            }
        }
    }

    @Test("AX-to-AppKit coordinate flip works across primary and multi-monitor layouts")
    func axToAppKitMultiMonitorFlip() {
        let primary = VoiceHUDPlacement.ScreenBounds(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 944)
        )
        let secondaryAbove = VoiceHUDPlacement.ScreenBounds(
            frame: CGRect(x: 0, y: 982, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 982, width: 1920, height: 1055)
        )
        let secondaryRight = VoiceHUDPlacement.ScreenBounds(
            frame: CGRect(x: 1512, y: -98, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1512, y: -98, width: 1920, height: 1055)
        )
        let secondaryLeft = VoiceHUDPlacement.ScreenBounds(
            frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1055)
        )
        let primaryHeight = VoiceHUDPlacement.primaryScreenHeight(from: [primary, secondaryAbove, secondaryRight, secondaryLeft])!
        #expect(primaryHeight == 982)

        // Primary screen: AX y=100, height=20 -> AppKit maxY = 982-100 = 882, minY = 862
        let primaryAppKit = VoiceHUDPlacement.convertAXRectToAppKit(
            CGRect(x: 300, y: 100, width: 2, height: 20),
            primaryScreenHeight: primaryHeight
        )
        #expect(primaryAppKit == CGRect(x: 300, y: 862, width: 2, height: 20))

        // Secondary above primary: AX y < 0 (-500, height 20) -> AppKit minY = 982 - (-480) = 1462 (> 982)
        let aboveAppKit = VoiceHUDPlacement.convertAXRectToAppKit(
            CGRect(x: 400, y: -500, width: 2, height: 20),
            primaryScreenHeight: primaryHeight
        )
        #expect(aboveAppKit.minY > primaryHeight)
        #expect(VoiceHUDPlacement.screen(containing: aboveAppKit, in: [primary, secondaryAbove]) == secondaryAbove)

        // Secondary right top-aligned: AX x=1700, y=50, h=20 -> AppKit minY = 982 - 70 = 912
        let rightAppKit = VoiceHUDPlacement.convertAXRectToAppKit(
            CGRect(x: 1700, y: 50, width: 2, height: 20),
            primaryScreenHeight: primaryHeight
        )
        #expect(VoiceHUDPlacement.screen(containing: rightAppKit, in: [primary, secondaryRight]) == secondaryRight)

        // Secondary left: AX x=-400, y=200, h=20 -> AppKit minY = 982 - 220 = 762
        let leftAppKit = VoiceHUDPlacement.convertAXRectToAppKit(
            CGRect(x: -400, y: 200, width: 2, height: 20),
            primaryScreenHeight: primaryHeight
        )
        #expect(VoiceHUDPlacement.screen(containing: leftAppKit, in: [primary, secondaryLeft]) == secondaryLeft)
    }

    @Test("Invalid AX caret rects are rejected and fall back to mouse placement")
    func invalidCaretRejectionAndMouseFallback() {
        let primary = VoiceHUDPlacement.ScreenBounds(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 40, width: 1440, height: 830)
        )
        let hudSize = CGSize(width: 140, height: 34)
        let mouse = CGPoint(x: 500, y: 400)

        let invalidCaretRects: [CGRect] = [
            .zero,
            CGRect(x: CGFloat.nan, y: 200, width: 2, height: 18),
            CGRect(x: 200, y: 200, width: 2, height: 0),
            CGRect(x: 200, y: 200, width: 2, height: 400),
            CGRect(x: -32000, y: -32000, width: 2, height: 18),
        ]

        for invalid in invalidCaretRects {
            let frame = VoiceHUDPlacement.computeFrame(
                hudSize: hudSize,
                caretAppKitRect: invalid,
                mouseLocation: mouse,
                screens: [primary]
            )
            #expect(frame == CGRect(
                x: mouse.x + VoiceHUDPlacement.mouseOffsetX,
                y: mouse.y + VoiceHUDPlacement.mouseOffsetY,
                width: hudSize.width,
                height: hudSize.height
            ))
        }
    }

    @Test("HUD prefers above caret, flips below near menu bar, and clamps inside visibleFrame")
    func caretAboveBelowFlipAndEdgeClamping() {
        let screen = VoiceHUDPlacement.ScreenBounds(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 40, width: 1440, height: 830) // maxY = 870
        )
        let hudSize = CGSize(width: 150, height: 34)

        // Normal middle caret -> placed above caret
        let middleCaret = CGRect(x: 600, y: 400, width: 2, height: 20)
        let aboveFrame = VoiceHUDPlacement.computeFrame(
            hudSize: hudSize,
            caretAppKitRect: middleCaret,
            mouseLocation: .zero,
            screens: [screen]
        )
        #expect(aboveFrame.minY == middleCaret.maxY + VoiceHUDPlacement.caretGap)
        #expect(aboveFrame.midX == middleCaret.midX)

        // Caret near menu bar -> flips below caret
        let topCaret = CGRect(x: 600, y: 840, width: 2, height: 20)
        let belowFrame = VoiceHUDPlacement.computeFrame(
            hudSize: hudSize,
            caretAppKitRect: topCaret,
            mouseLocation: .zero,
            screens: [screen]
        )
        #expect(belowFrame.maxY == topCaret.minY - VoiceHUDPlacement.caretGap)

        // Caret near left and right edges -> clamped inside visibleFrame
        let leftEdgeCaret = CGRect(x: 4, y: 400, width: 2, height: 20)
        let leftClamped = VoiceHUDPlacement.computeFrame(
            hudSize: hudSize,
            caretAppKitRect: leftEdgeCaret,
            mouseLocation: .zero,
            screens: [screen]
        )
        #expect(leftClamped.minX == screen.visibleFrame.minX + VoiceHUDPlacement.edgeMargin)

        let rightEdgeCaret = CGRect(x: 1435, y: 400, width: 2, height: 20)
        let rightClamped = VoiceHUDPlacement.computeFrame(
            hudSize: hudSize,
            caretAppKitRect: rightEdgeCaret,
            mouseLocation: .zero,
            screens: [screen]
        )
        #expect(rightClamped.maxX == screen.visibleFrame.maxX - VoiceHUDPlacement.edgeMargin)

        // Mouse fallback near top-right corner -> flips left & below and stays inside visibleFrame
        let cornerMouse = CGPoint(x: 1420, y: 860)
        let cornerFrame = VoiceHUDPlacement.computeFrame(
            hudSize: hudSize,
            caretAppKitRect: nil,
            mouseLocation: cornerMouse,
            screens: [screen]
        )
        #expect(cornerFrame.maxX <= screen.visibleFrame.maxX - VoiceHUDPlacement.edgeMargin)
        #expect(cornerFrame.maxY <= screen.visibleFrame.maxY - VoiceHUDPlacement.edgeMargin)
        #expect(cornerFrame.minX >= screen.visibleFrame.minX + VoiceHUDPlacement.edgeMargin)
        #expect(cornerFrame.minY >= screen.visibleFrame.minY + VoiceHUDPlacement.edgeMargin)
    }

    @Test("Malformed or overflowing CFRange values return nil instead of trapping")
    func malformedCFRangeRejectedSafely() {
        #expect(VoiceHUDPlacement.caretLocation(from: CFRange(location: -1, length: 0)) == nil)
        #expect(VoiceHUDPlacement.caretLocation(from: CFRange(location: 5, length: -2)) == nil)
        #expect(VoiceHUDPlacement.caretLocation(from: CFRange(location: Int.max, length: 1)) == nil)
        #expect(VoiceHUDPlacement.caretLocation(from: CFRange(location: 10, length: Int.max)) == nil)
        #expect(VoiceHUDPlacement.caretLocation(from: CFRange(location: 0, length: 0)) == 0)
        #expect(VoiceHUDPlacement.caretLocation(from: CFRange(location: 10, length: 4)) == 14)
    }

    @Test("Audit #11: VoiceHUDPlacement refreshes anchor on new session during error HUD and preserves anchor within active session")
    func anchorRefreshDecisionHandlesErrorWindowAndActiveTransitions() {
        // Hidden HUD or missing mouse cache always refreshes
        #expect(VoiceHUDPlacement.shouldRefreshAnchor(isVisible: false, hasCachedMouse: false, wasErrorHUD: false, nextState: .connecting) == true)
        #expect(VoiceHUDPlacement.shouldRefreshAnchor(isVisible: true, hasCachedMouse: false, wasErrorHUD: false, nextState: .listening) == true)

        // Starting a new session while an error HUD is still visible must refresh caret & mouse
        #expect(VoiceHUDPlacement.shouldRefreshAnchor(isVisible: true, hasCachedMouse: true, wasErrorHUD: true, nextState: .connecting) == true)
        #expect(VoiceHUDPlacement.shouldRefreshAnchor(isVisible: true, hasCachedMouse: true, wasErrorHUD: true, nextState: .listening) == true)
        #expect(VoiceHUDPlacement.shouldRefreshAnchor(isVisible: true, hasCachedMouse: true, wasErrorHUD: false, nextState: .connecting) == true)

        // Active session transitions keep stable anchor
        #expect(VoiceHUDPlacement.shouldRefreshAnchor(isVisible: true, hasCachedMouse: true, wasErrorHUD: false, nextState: .listening) == false)
        #expect(VoiceHUDPlacement.shouldRefreshAnchor(isVisible: true, hasCachedMouse: true, wasErrorHUD: false, nextState: .finishing) == false)
        #expect(VoiceHUDPlacement.shouldRefreshAnchor(isVisible: true, hasCachedMouse: true, wasErrorHUD: false, nextState: .error("transient")) == false)
    }
}
