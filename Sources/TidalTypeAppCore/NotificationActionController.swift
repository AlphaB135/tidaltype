import Foundation
import LayoutKit
@preconcurrency import UserNotifications

public protocol UserNotificationPosting: Sendable {
    func configure(onUndoRequested: @escaping @Sendable () -> Void)
    func requestAuthorizationIfNeeded()
    func postCorrectionNotification(original: String, replacement: String, targetLanguage: Language)
}

public final class SystemUserNotificationController: NSObject, UserNotificationPosting, UNUserNotificationCenterDelegate, @unchecked Sendable {
    public static let correctionCategoryIdentifier = "TIDALTYPE_CORRECTION_APPLIED"
    public static let undoActionIdentifier = "UNDO_CORRECTION"

    private let lock = NSLock()
    private var undoHandler: (@Sendable () -> Void)?
    private var isConfigured = false

    public override init() {
        super.init()
    }

    public static func isBundledApp(_ bundle: Bundle = .main) -> Bool {
        bundle.bundleURL.pathExtension == "app" && bundle.bundleIdentifier != nil
    }

    public func configure(onUndoRequested: @escaping @Sendable () -> Void) {
        lock.lock()
        undoHandler = onUndoRequested
        let alreadyConfigured = isConfigured
        isConfigured = true
        lock.unlock()

        guard Self.isBundledApp(), !alreadyConfigured else {
            return
        }

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let undoAction = UNNotificationAction(
            identifier: Self.undoActionIdentifier,
            title: "Undo Correction",
            options: []
        )
        let category = UNNotificationCategory(
            identifier: Self.correctionCategoryIdentifier,
            actions: [undoAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
    }

    public func requestAuthorizationIfNeeded() {
        guard Self.isBundledApp() else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }

    public func postCorrectionNotification(
        original: String,
        replacement: String,
        targetLanguage: Language
    ) {
        guard Self.isBundledApp() else { return }
        let content = UNMutableNotificationContent()
        content.title = targetLanguage == .thai ? "Switched to Thai" : "Switched to English"
        content.body = "\(original) -> \(replacement)"
        content.categoryIdentifier = Self.correctionCategoryIdentifier

        let request = UNNotificationRequest(
            identifier: "tidaltype.correction.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier == Self.undoActionIdentifier {
            lock.lock()
            let handler = undoHandler
            lock.unlock()
            handler?()
        }
        completionHandler()
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner])
    }
}
