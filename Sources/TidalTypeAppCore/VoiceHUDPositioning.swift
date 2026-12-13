import AppKit
import ApplicationServices
import Foundation
import KeyPipeline
import VoiceKit

public struct VoiceHUDPresentation: Equatable, Sendable {
    public enum Tone: Equatable, Sendable {
        case neutral
        case recording
        case processing
        case error
    }

    public let symbolName: String
    public let title: String
    public let tone: Tone
    public let isPulsing: Bool
    public let autoDismissInterval: TimeInterval?

    public init(
        symbolName: String,
        title: String,
        tone: Tone,
        isPulsing: Bool,
        autoDismissInterval: TimeInterval?
    ) {
        self.symbolName = symbolName
        self.title = title
        self.tone = tone
        self.isPulsing = isPulsing
        self.autoDismissInterval = autoDismissInterval
    }

    public static func from(_ state: VoiceSessionState) -> VoiceHUDPresentation? {
        switch state {
        case .idle:
            return nil
        case .connecting:
            return VoiceHUDPresentation(
                symbolName: "waveform",
                title: "Connecting...",
                tone: .neutral,
                isPulsing: false,
                autoDismissInterval: nil
            )
        case .listening:
            return VoiceHUDPresentation(
                symbolName: "mic.fill",
                title: "Listening...",
                tone: .recording,
                isPulsing: true,
                autoDismissInterval: nil
            )
        case .finishing:
            return VoiceHUDPresentation(
                symbolName: "waveform",
                title: "Transcribing...",
                tone: .processing,
                isPulsing: false,
                autoDismissInterval: nil
            )
        case let .error(rawMessage):
            return VoiceHUDPresentation(
                symbolName: "exclamationmark.triangle.fill",
                title: conciseErrorMessage(rawMessage),
                tone: .error,
                isPulsing: false,
                autoDismissInterval: 3.0
            )
        }
    }

    public static func conciseErrorMessage(_ rawMessage: String) -> String {
        let scrubbed = SecretScrubber.scrub(rawMessage)
        let collapsed = scrubbed
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else {
            return "Voice typing failed."
        }
        if collapsed.count <= 90 {
            return collapsed
        }
        return String(collapsed.prefix(87)) + "..."
    }
}

public enum VoiceHUDPlacement {
    public struct ScreenBounds: Equatable, Sendable {
        public let frame: CGRect
        public let visibleFrame: CGRect

        public init(frame: CGRect, visibleFrame: CGRect) {
            self.frame = frame
            self.visibleFrame = visibleFrame
        }
    }

    public static let caretGap: CGFloat = 10
    public static let edgeMargin: CGFloat = 12
    public static let mouseOffsetX: CGFloat = 14
    public static let mouseOffsetY: CGFloat = 18
    public static let maxValidCaretHeight: CGFloat = 200
    public static let screenProximityTolerance: CGFloat = 50

    @MainActor
    public static func currentScreens() -> [ScreenBounds] {
        NSScreen.screens.map { ScreenBounds(frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }

    public static func primaryScreenHeight(from screens: [ScreenBounds]) -> CGFloat? {
        screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? screens.first?.frame.height
    }

    public static func isValidAXCaretRect(_ rect: CGRect) -> Bool {
        guard !rect.isNull, !rect.isInfinite else { return false }
        guard rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.width.isFinite,
              rect.height.isFinite else {
            return false
        }
        guard rect != .zero else { return false }
        guard rect.width >= 0, rect.height > 0, rect.height <= maxValidCaretHeight else {
            return false
        }
        return true
    }

    public static func convertAXRectToAppKit(_ axRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: axRect.minX,
            y: primaryScreenHeight - axRect.maxY,
            width: axRect.width,
            height: axRect.height
        )
    }

    public static func caretLocation(from range: CFRange) -> CFIndex? {
        guard range.location >= 0, range.length >= 0 else {
            return nil
        }
        let (end, overflow) = range.location.addingReportingOverflow(range.length)
        guard !overflow else {
            return nil
        }
        return end
    }

    public static func screen(
        containing rect: CGRect,
        in screens: [ScreenBounds],
        tolerance: CGFloat = screenProximityTolerance
    ) -> ScreenBounds? {
        guard !screens.isEmpty else { return nil }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let exact = screens.first(where: { $0.frame.contains(center) }) {
            return exact
        }
        let expanded = rect.insetBy(dx: -tolerance, dy: -tolerance)
        var bestScreen: ScreenBounds?
        var bestArea: CGFloat = 0
        for screen in screens {
            let intersection = screen.frame.intersection(expanded)
            if !intersection.isNull {
                let area = intersection.width * intersection.height
                if area > bestArea {
                    bestArea = area
                    bestScreen = screen
                }
            }
        }
        return bestScreen
    }

    public static func screen(for point: CGPoint, in screens: [ScreenBounds]) -> ScreenBounds? {
        guard !screens.isEmpty else { return nil }
        if let exact = screens.first(where: { $0.frame.contains(point) }) {
            return exact
        }
        return screens.min { lhs, rhs in
            squaredDistance(from: point, to: lhs.frame) < squaredDistance(from: point, to: rhs.frame)
        }
    }

    public static func shouldRefreshAnchor(
        isVisible: Bool,
        hasCachedMouse: Bool,
        wasErrorHUD: Bool,
        nextState: VoiceSessionState
    ) -> Bool {
        !isVisible || !hasCachedMouse || wasErrorHUD || nextState == .connecting
    }

    public static func computeFrame(
        hudSize: CGSize,
        caretAppKitRect: CGRect?,
        mouseLocation: CGPoint,
        screens: [ScreenBounds]
    ) -> CGRect {
        let validCaret: CGRect?
        let targetScreen: ScreenBounds?
        if let caret = caretAppKitRect,
           isValidAXCaretRect(caret),
           let caretScreen = screen(containing: caret, in: screens) {
            validCaret = caret
            targetScreen = caretScreen
        } else {
            validCaret = nil
            targetScreen = screen(for: mouseLocation, in: screens) ?? screens.first
        }

        let originX: CGFloat
        let originY: CGFloat
        if let caret = validCaret {
            originX = caret.midX - (hudSize.width / 2.0)
            let aboveY = caret.maxY + caretGap
            let belowY = caret.minY - caretGap - hudSize.height
            if let visible = targetScreen?.visibleFrame {
                if aboveY + hudSize.height <= visible.maxY - edgeMargin {
                    originY = aboveY
                } else if belowY >= visible.minY + edgeMargin {
                    originY = belowY
                } else {
                    originY = aboveY
                }
            } else {
                originY = aboveY
            }
        } else {
            var candidateX = mouseLocation.x + mouseOffsetX
            var candidateY = mouseLocation.y + mouseOffsetY
            if let visible = targetScreen?.visibleFrame {
                if candidateX + hudSize.width > visible.maxX - edgeMargin {
                    candidateX = mouseLocation.x - hudSize.width - mouseOffsetX
                }
                if candidateY + hudSize.height > visible.maxY - edgeMargin {
                    candidateY = mouseLocation.y - hudSize.height - mouseOffsetY
                }
            }
            originX = candidateX
            originY = candidateY
        }

        guard let visible = targetScreen?.visibleFrame else {
            return CGRect(origin: CGPoint(x: originX, y: originY), size: hudSize)
        }

        let minX = visible.minX + edgeMargin
        let maxX = visible.maxX - edgeMargin - hudSize.width
        let clampedX = (minX <= maxX)
            ? min(max(originX, minX), maxX)
            : visible.minX

        let minY = visible.minY + edgeMargin
        let maxY = visible.maxY - edgeMargin - hudSize.height
        let clampedY = (minY <= maxY)
            ? min(max(originY, minY), maxY)
            : visible.minY

        return CGRect(x: clampedX, y: clampedY, width: hudSize.width, height: hudSize.height)
    }

    private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx: CGFloat
        if point.x < rect.minX {
            dx = rect.minX - point.x
        } else if point.x > rect.maxX {
            dx = point.x - rect.maxX
        } else {
            dx = 0
        }
        let dy: CGFloat
        if point.y < rect.minY {
            dy = rect.minY - point.y
        } else if point.y > rect.maxY {
            dy = point.y - rect.maxY
        } else {
            dy = 0
        }
        return (dx * dx) + (dy * dy)
    }
}

public protocol CaretRectProviding: Sendable {
    func focusedCaretRect(screens: [VoiceHUDPlacement.ScreenBounds]) -> CGRect?
}

public struct SystemCaretRectProvider: CaretRectProviding {
    private let messagingTimeout: Float
    private let secureInputChecker: any SecureInputChecking

    public init(
        messagingTimeout: Float = 0.04,
        secureInputChecker: any SecureInputChecking = SystemSecureInputChecker()
    ) {
        self.messagingTimeout = messagingTimeout
        self.secureInputChecker = secureInputChecker
    }

    public func focusedCaretRect(screens: [VoiceHUDPlacement.ScreenBounds]) -> CGRect? {
        guard secureInputChecker.isFastInProcessSecureInputActive() != true else {
            return nil
        }
        guard let primaryHeight = VoiceHUDPlacement.primaryScreenHeight(from: screens) else {
            return nil
        }

        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)

        var focusedRef: CFTypeRef?
        let focusedStatus = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )
        guard focusedStatus == .success,
              let focusedRef,
              CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let focused = unsafeDowncast(focusedRef, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(focused, messagingTimeout)

        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focused, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String,
           subrole == (kAXSecureTextFieldSubrole as String) {
            return nil
        }

        var selectedRangeRef: CFTypeRef?
        let rangeStatus = AXUIElementCopyAttributeValue(
            focused,
            kAXSelectedTextRangeAttribute as CFString,
            &selectedRangeRef
        )
        guard rangeStatus == .success,
              let selectedRangeRef,
              CFGetTypeID(selectedRangeRef) == AXValueGetTypeID() else {
            return nil
        }
        let rangeValue = unsafeDowncast(selectedRangeRef, to: AXValue.self)
        guard AXValueGetType(rangeValue) == .cfRange else {
            return nil
        }
        var selectedRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(rangeValue, .cfRange, &selectedRange) else {
            return nil
        }

        guard let caretLocation = VoiceHUDPlacement.caretLocation(from: selectedRange) else {
            return nil
        }
        let axRect: CGRect?
        if let zeroRect = boundsForRange(CFRange(location: caretLocation, length: 0), on: focused),
           VoiceHUDPlacement.isValidAXCaretRect(zeroRect) {
            axRect = zeroRect
        } else if caretLocation > 0,
                  let charRect = boundsForRange(CFRange(location: caretLocation - 1, length: 1), on: focused),
                  VoiceHUDPlacement.isValidAXCaretRect(charRect) {
            axRect = CGRect(x: charRect.maxX, y: charRect.minY, width: 2, height: charRect.height)
        } else {
            axRect = nil
        }

        guard let axRect else {
            return nil
        }
        let appKitRect = VoiceHUDPlacement.convertAXRectToAppKit(axRect, primaryScreenHeight: primaryHeight)
        guard VoiceHUDPlacement.isValidAXCaretRect(appKitRect),
              VoiceHUDPlacement.screen(containing: appKitRect, in: screens) != nil else {
            return nil
        }
        return appKitRect
    }

    private func boundsForRange(_ range: CFRange, on element: AXUIElement) -> CGRect? {
        var mutableRange = range
        guard let rangeParam = AXValueCreate(.cfRange, &mutableRange) else {
            return nil
        }
        var boundsRef: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeParam,
            &boundsRef
        )
        guard status == .success,
              let boundsRef,
              CFGetTypeID(boundsRef) == AXValueGetTypeID() else {
            return nil
        }
        let boundsValue = unsafeDowncast(boundsRef, to: AXValue.self)
        guard AXValueGetType(boundsValue) == .cgRect else {
            return nil
        }
        var rect = CGRect.zero
        guard AXValueGetValue(boundsValue, .cgRect, &rect) else {
            return nil
        }
        return rect
    }
}
