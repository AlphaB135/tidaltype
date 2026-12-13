import AppKit
import Foundation

public protocol WorkspaceSleepObserving: Sendable {
    func startObserving(
        onWillSleep: @escaping @Sendable () -> Void,
        onDidWake: @escaping @Sendable () -> Void
    )
    func stopObserving()
}

public final class SystemWorkspaceSleepObserver: WorkspaceSleepObserving, @unchecked Sendable {
    private let lock = NSLock()
    private let notificationCenter: NotificationCenter
    private var sleepToken: NSObjectProtocol?
    private var wakeToken: NSObjectProtocol?

    public init(notificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.notificationCenter = notificationCenter
    }

    deinit {
        stopObserving()
    }

    public func startObserving(
        onWillSleep: @escaping @Sendable () -> Void,
        onDidWake: @escaping @Sendable () -> Void
    ) {
        stopObserving()

        let newSleepToken = notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { _ in
            onWillSleep()
        }

        let newWakeToken = notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { _ in
            onDidWake()
        }

        lock.lock()
        sleepToken = newSleepToken
        wakeToken = newWakeToken
        lock.unlock()
    }

    public func stopObserving() {
        lock.lock()
        let oldSleep = sleepToken
        let oldWake = wakeToken
        sleepToken = nil
        wakeToken = nil
        lock.unlock()

        if let oldSleep {
            notificationCenter.removeObserver(oldSleep)
        }
        if let oldWake {
            notificationCenter.removeObserver(oldWake)
        }
    }
}
