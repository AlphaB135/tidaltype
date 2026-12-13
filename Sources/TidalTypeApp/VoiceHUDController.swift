import AppKit
import Foundation
import QuartzCore
import TidalTypeAppCore
import VoiceKit

private final class VoiceHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class VoiceHUDController {
    private static let pulseAnimationKey = "tidaltype.voicehud.pulse"

    private let panel: VoiceHUDPanel
    private let effectView: NSVisualEffectView
    private let iconView: NSImageView
    private let titleLabel: NSTextField
    private let caretProvider: any CaretRectProviding
    private let onErrorAutoDismissed: (@MainActor () -> Void)?

    private var errorDismissTask: Task<Void, Never>?
    private var cachedAnchorCaretRect: CGRect?
    private var cachedMouseLocation: CGPoint?
    private var isVisible = false
    private var isShowingErrorHUD = false

    init(
        caretProvider: any CaretRectProviding = SystemCaretRectProvider(),
        onErrorAutoDismissed: (@MainActor () -> Void)? = nil
    ) {
        self.caretProvider = caretProvider
        self.onErrorAutoDismissed = onErrorAutoDismissed

        let panel = VoiceHUDPanel(
            contentRect: CGRect(x: 0, y: 0, width: 140, height: 34),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none

        let effectView = NSVisualEffectView()
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 17
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1

        let iconView = NSImageView()
        iconView.wantsLayer = true
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let titleLabel = NSTextField(wrappingLabelWithString: "")
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.maximumNumberOfLines = 2
        titleLabel.preferredMaxLayoutWidth = 260
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        let stack = NSStackView(views: [iconView, titleLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 13)
        stack.translatesAutoresizingMaskIntoConstraints = false

        effectView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: effectView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
        ])

        panel.contentView = effectView

        self.panel = panel
        self.effectView = effectView
        self.iconView = iconView
        self.titleLabel = titleLabel
    }

    func update(for state: VoiceSessionState) {
        errorDismissTask?.cancel()
        errorDismissTask = nil

        guard let presentation = VoiceHUDPresentation.from(state) else {
            hide()
            return
        }

        let screens = VoiceHUDPlacement.currentScreens()
        if VoiceHUDPlacement.shouldRefreshAnchor(
            isVisible: isVisible,
            hasCachedMouse: cachedMouseLocation != nil,
            wasErrorHUD: isShowingErrorHUD,
            nextState: state
        ) {
            cachedAnchorCaretRect = caretProvider.focusedCaretRect(screens: screens)
            cachedMouseLocation = NSEvent.mouseLocation
        }

        apply(presentation: presentation)

        effectView.layoutSubtreeIfNeeded()
        let fitted = effectView.fittingSize
        let hudSize = CGSize(
            width: max(110, ceil(fitted.width)),
            height: max(30, ceil(fitted.height))
        )
        effectView.layer?.cornerRadius = hudSize.height / 2.0

        let frame = VoiceHUDPlacement.computeFrame(
            hudSize: hudSize,
            caretAppKitRect: cachedAnchorCaretRect,
            mouseLocation: cachedMouseLocation ?? NSEvent.mouseLocation,
            screens: screens
        )
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        isVisible = true
        isShowingErrorHUD = (presentation.tone == .error)

        if let dismissInterval = presentation.autoDismissInterval {
            errorDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(dismissInterval))
                guard !Task.isCancelled, let self else { return }
                self.hide()
                self.onErrorAutoDismissed?()
            }
        }
    }

    func hide() {
        errorDismissTask?.cancel()
        errorDismissTask = nil
        iconView.layer?.removeAnimation(forKey: Self.pulseAnimationKey)
        iconView.layer?.opacity = 1.0
        panel.orderOut(nil)
        cachedAnchorCaretRect = nil
        cachedMouseLocation = nil
        isVisible = false
        isShowingErrorHUD = false
    }

    private func apply(presentation: VoiceHUDPresentation) {
        iconView.image = NSImage(
            systemSymbolName: presentation.symbolName,
            accessibilityDescription: presentation.title
        )
        iconView.contentTintColor = tintColor(for: presentation.tone)
        titleLabel.stringValue = presentation.title
        effectView.effectiveAppearance.performAsCurrentDrawingAppearance {
            effectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }

        iconView.layer?.removeAnimation(forKey: Self.pulseAnimationKey)
        iconView.layer?.opacity = 1.0
        if presentation.isPulsing {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.35
            pulse.duration = 0.65
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            iconView.layer?.add(pulse, forKey: Self.pulseAnimationKey)
        }
    }

    private func tintColor(for tone: VoiceHUDPresentation.Tone) -> NSColor {
        switch tone {
        case .neutral:
            return .secondaryLabelColor
        case .recording:
            return .systemRed
        case .processing:
            return .controlAccentColor
        case .error:
            return .systemOrange
        }
    }
}
