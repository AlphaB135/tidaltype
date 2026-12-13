import AppKit
import AVFoundation
import Foundation
import KeyPipeline
import LayoutKit
import Testing
@testable import TidalTypeAppCore
import VoiceKit

private final class FlippingPermissionChecker: PermissionChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _trusted = false
    private var _micStatus: AVAuthorizationStatus = .notDetermined

    var trusted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _trusted }
        set { lock.lock(); _trusted = newValue; lock.unlock() }
    }

    var micStatus: AVAuthorizationStatus {
        get { lock.lock(); defer { lock.unlock() }; return _micStatus }
        set { lock.lock(); _micStatus = newValue; lock.unlock() }
    }

    func isAccessibilityTrusted(prompt: Bool) -> Bool {
        _ = prompt
        return trusted
    }

    func microphoneAuthorizationStatus() -> AVAuthorizationStatus {
        micStatus
    }

    func requestMicrophoneAccess() async -> Bool {
        micStatus = .authorized
        return true
    }

    func openAccessibilitySettings() {}
    func openMicrophoneSettings() {}
    func openKeyboardInputSourcesSettings() {}
    func openLoginItemsSettings() {}
}

private struct UntrustedPipelineChecker: AccessibilityTrustChecking {
    func isProcessTrusted(prompt: Bool) -> Bool {
        _ = prompt
        return false
    }
}

private struct NoopKeychainStore: KeychainStoring {
    func saveAPIKey(_ apiKey: String) throws { _ = apiKey }
    func readAPIKey() throws -> String? { nil }
    func deleteAPIKey() throws {}
}

private struct NoopLaunchController: LaunchAtLoginControlling {
    var status: LaunchAtLoginStatus { .notRegistered }
    func setEnabled(_ enabled: Bool) throws { _ = enabled }
}

private struct NoopSleepObserver: WorkspaceSleepObserving {
    func startObserving(onWillSleep: @escaping @Sendable () -> Void, onDidWake: @escaping @Sendable () -> Void) {
        _ = onWillSleep
        _ = onDidWake
    }
    func stopObserving() {}
}

private struct NoopNotificationController: UserNotificationPosting {
    func configure(onUndoRequested: @escaping @Sendable () -> Void) { _ = onUndoRequested }
    func requestAuthorizationIfNeeded() {}
    func postCorrectionNotification(original: String, replacement: String, targetLanguage: Language) {
        _ = original
        _ = replacement
        _ = targetLanguage
    }
}

private struct NoopInputController: InputSourceControlling {
    func currentLanguage() -> Language? { .english }
    func selectLanguage(_ language: Language) throws { _ = language }
    func installedRequiredLanguages() -> (thai: Bool, english: Bool) { (true, true) }
}

@Suite("StatusBarIconLoader and Live Permission Watcher")
struct StatusBarIconTests {
    @Test("StatusBarIconLoader loads 1x, 2x, and 3x 18pt template PNG representations")
    @MainActor
    func loadsMultiScaleMenuBarTemplateIcons() throws {
        let repoIconsDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Icons/MenuBar", isDirectory: true)

        let loader = StatusBarIconLoader(extraSearchDirectories: [repoIconsDir])

        for kind in [StatusBarIconKind.idle, .listening, .disabled] {
            let image = try #require(loader.image(for: kind, accessibilityDescription: kind.rawValue))
            #expect(image.isTemplate == true)
            #expect(image.size == StatusBarIconLoader.iconPointSize)
            #expect(image.representations.count == 3)
            let pixelWidths = Set(image.representations.map(\.pixelsWide))
            #expect(pixelWidths == Set([18, 36, 54]))
        }
    }

    @Test("AppCoordinator live permission watcher automatically detects newly granted Accessibility and Microphone")
    @MainActor
    func livePermissionWatcherDetectsNewlyGrantedPermissions() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-perm-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let defaultsSuite = "tidaltype.permwatch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let checker = FlippingPermissionChecker()
        let coordinator = try AppCoordinator(
            paths: AppPaths(appSupportDirectory: tempDir),
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: NoopKeychainStore(),
            launchAtLoginController: NoopLaunchController(),
            permissionChecker: checker,
            sleepObserver: NoopSleepObserver(),
            notificationController: NoopNotificationController(),
            inputSourceController: NoopInputController(),
            trustChecker: UntrustedPipelineChecker(),
            thaiWords: ["สวัสดี"],
            englishWords: ["hello"],
            prefixWhitelist: [],
            permissionWatchInterval: .milliseconds(25)
        )

        coordinator.start()
        defer { coordinator.stop() }

        #expect(coordinator.accessibilityGranted == false)
        #expect(coordinator.microphoneStatus == .notDetermined)

        checker.trusted = true
        checker.micStatus = .authorized

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if coordinator.accessibilityGranted && coordinator.microphoneStatus == .authorized {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(coordinator.accessibilityGranted == true)
        #expect(coordinator.microphoneStatus == .authorized)
    }
}
