import AppKit
@preconcurrency import ApplicationServices
import AVFoundation
import Foundation

public protocol PermissionChecking: Sendable {
    func isAccessibilityTrusted(prompt: Bool) -> Bool
    func microphoneAuthorizationStatus() -> AVAuthorizationStatus
    func requestMicrophoneAccess() async -> Bool
    func openAccessibilitySettings()
    func openMicrophoneSettings()
    func openKeyboardInputSourcesSettings()
    func openLoginItemsSettings()
}

public struct SystemPermissionChecker: PermissionChecking {
    public static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )
    public static let microphoneSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
    )
    public static let keyboardSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension"
    )
    public static let loginItemsSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
    )

    public init() {}

    public func isAccessibilityTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public func microphoneAuthorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public func requestMicrophoneAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    public func openAccessibilitySettings() {
        openURL(Self.accessibilitySettingsURL)
    }

    public func openMicrophoneSettings() {
        openURL(Self.microphoneSettingsURL)
    }

    public func openKeyboardInputSourcesSettings() {
        openURL(Self.keyboardSettingsURL)
    }

    public func openLoginItemsSettings() {
        openURL(Self.loginItemsSettingsURL)
    }

    private func openURL(_ url: URL?) {
        guard let url else { return }
        DispatchQueue.main.async {
            NSWorkspace.shared.open(url)
        }
    }
}
