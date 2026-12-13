import AppKit
import Foundation
import LayoutKit

public typealias DeletionGranularity = LayoutKit.DeletionGranularity

public struct PerAppRule: Codable, Equatable, Sendable {
    public var bundleIdentifier: String
    public var correctionMode: CorrectionMode?
    public var preferredLanguage: Language?
    public var pasteboardOnRelease: Bool
    public var deletionGranularity: DeletionGranularity?
    public var preferAXRangeReplacement: Bool

    public init(
        bundleIdentifier: String,
        correctionMode: CorrectionMode? = nil,
        preferredLanguage: Language? = nil,
        pasteboardOnRelease: Bool? = nil,
        deletionGranularity: DeletionGranularity? = nil,
        preferAXRangeReplacement: Bool? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.correctionMode = correctionMode
        self.preferredLanguage = preferredLanguage
        self.pasteboardOnRelease = pasteboardOnRelease
            ?? PerAppRuleStore.defaultPasteboardOnReleaseBundleIDs.contains(bundleIdentifier)
        self.deletionGranularity = deletionGranularity
        self.preferAXRangeReplacement = preferAXRangeReplacement
            ?? PerAppRuleStore.defaultPreferAXRangeReplacement(for: bundleIdentifier)
    }

    private enum CodingKeys: String, CodingKey {
        case bundleIdentifier
        case correctionMode
        case preferredLanguage
        case pasteboardOnRelease
        case deletionGranularity
        case preferAXRangeReplacement
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let bundleID = try container.decode(String.self, forKey: .bundleIdentifier)
        self.bundleIdentifier = bundleID
        self.correctionMode = try container.decodeIfPresent(CorrectionMode.self, forKey: .correctionMode)
        self.preferredLanguage = try container.decodeIfPresent(Language.self, forKey: .preferredLanguage)
        self.pasteboardOnRelease = try container.decodeIfPresent(Bool.self, forKey: .pasteboardOnRelease)
            ?? PerAppRuleStore.defaultPasteboardOnReleaseBundleIDs.contains(bundleID)
        self.deletionGranularity = try container.decodeIfPresent(DeletionGranularity.self, forKey: .deletionGranularity)
        self.preferAXRangeReplacement = try container.decodeIfPresent(Bool.self, forKey: .preferAXRangeReplacement)
            ?? PerAppRuleStore.defaultPreferAXRangeReplacement(for: bundleID)
    }
}

public protocol WorkspaceObserving: Sendable {
    func frontmostBundleIdentifier() -> String?
    func startObservingActivations(_ handler: @escaping @Sendable (String?) -> Void) -> AnyObject?
    func stopObservingActivations(_ token: AnyObject)
}

private final class WorkspaceObserverToken: @unchecked Sendable {
    let observer: NSObjectProtocol

    init(observer: NSObjectProtocol) {
        self.observer = observer
    }
}

public final class SystemWorkspaceObserver: WorkspaceObserving, @unchecked Sendable {
    public init() {}

    public func frontmostBundleIdentifier() -> String? {
        if Thread.isMainThread {
            return NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        return DispatchQueue.main.sync {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
    }

    public func startObservingActivations(_ handler: @escaping @Sendable (String?) -> Void) -> AnyObject? {
        let token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            handler(app?.bundleIdentifier)
        }
        return WorkspaceObserverToken(observer: token)
    }

    public func stopObservingActivations(_ token: AnyObject) {
        guard let box = token as? WorkspaceObserverToken else { return }
        NSWorkspace.shared.notificationCenter.removeObserver(box.observer)
    }
}

public final class PerAppRuleStore: @unchecked Sendable {
    public static let defaultPasteboardOnReleaseBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "com.cmuxterm.app",
        "dev.warp.Warp-Stable",
    ]

    // Terminals forward raw 0x7F to PTYs where TUI clients (agy, claude, codex, editors) delete
    // Thai by Unicode scalar, matching AppKit, Blink, WebKit, and Monaco. Grapheme-cluster
    // deletion remains opt-in via an explicit PerAppRule(deletionGranularity: .graphemeCluster).
    public static let defaultGraphemeDeletionBundleIDs: Set<String> = []

    public static let defaultAXRangeReplacementBundleIDs: Set<String> = [
        "com.apple.TextEdit",
        "com.apple.Stickies",
    ]

    private static let defaultSessionID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    private let lock = NSLock()
    private var rulesByBundleID: [String: PerAppRule] = [:]
    private var _activeBundleIdentifier: String?
    private var observerToken: AnyObject?
    private var activeSessions: Set<UUID> = []
    private var _onActiveAppChanged: (@Sendable (String?) -> Void)?

    public let workspaceObserver: any WorkspaceObserving
    public let storageURL: URL?
    public var onActiveAppChanged: (@Sendable (String?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onActiveAppChanged
        }
        set {
            lock.lock()
            _onActiveAppChanged = newValue
            lock.unlock()
        }
    }

    public init(
        rules: [PerAppRule] = [],
        workspaceObserver: any WorkspaceObserving = SystemWorkspaceObserver(),
        storageURL: URL? = nil
    ) throws {
        self.workspaceObserver = workspaceObserver
        self.storageURL = storageURL
        for rule in rules {
            self.rulesByBundleID[rule.bundleIdentifier] = rule
        }
        if let storageURL, FileManager.default.fileExists(atPath: storageURL.path) {
            try load(from: storageURL)
        }
    }

    public convenience init(
        rules: [PerAppRule] = [],
        workspaceObserver: any WorkspaceObserving = SystemWorkspaceObserver()
    ) {
        try! self.init(rules: rules, workspaceObserver: workspaceObserver, storageURL: nil)
    }

    deinit {
        stopObserving()
    }

    public var activeBundleIdentifier: String? {
        lock.lock()
        defer { lock.unlock() }
        return _activeBundleIdentifier
    }

    public func startObserving() {
        startObserving(sessionID: Self.defaultSessionID)
    }

    internal func startObserving(sessionID: UUID) {
        lock.lock()
        activeSessions.insert(sessionID)
        let alreadyObserving = (observerToken != nil)
        lock.unlock()
        guard !alreadyObserving else { return }

        let initialBundle = workspaceObserver.frontmostBundleIdentifier()
        let token = workspaceObserver.startObservingActivations { [weak self] bundleID in
            self?.handleApplicationActivation(bundleID)
        }

        lock.lock()
        guard activeSessions.contains(sessionID) else {
            lock.unlock()
            if let token {
                workspaceObserver.stopObservingActivations(token)
            }
            return
        }
        if observerToken == nil {
            _activeBundleIdentifier = initialBundle
            observerToken = token
            lock.unlock()
        } else {
            lock.unlock()
            if let token {
                workspaceObserver.stopObservingActivations(token)
            }
        }
    }

    public func stopObserving() {
        lock.lock()
        activeSessions.removeAll()
        let token = observerToken
        observerToken = nil
        lock.unlock()
        if let token {
            workspaceObserver.stopObservingActivations(token)
        }
    }

    internal func stopObserving(sessionID: UUID) {
        lock.lock()
        activeSessions.remove(sessionID)
        guard activeSessions.isEmpty else {
            lock.unlock()
            return
        }
        let token = observerToken
        observerToken = nil
        lock.unlock()
        if let token {
            workspaceObserver.stopObservingActivations(token)
        }
    }

    public func simulateApplicationActivation(bundleIdentifier: String?) {
        handleApplicationActivation(bundleIdentifier)
    }

    private func handleApplicationActivation(_ bundleIdentifier: String?) {
        let callback: (@Sendable (String?) -> Void)?
        lock.lock()
        _activeBundleIdentifier = bundleIdentifier
        callback = _onActiveAppChanged
        lock.unlock()
        callback?(bundleIdentifier)
    }

    public func setRule(_ rule: PerAppRule) {
        lock.lock()
        rulesByBundleID[rule.bundleIdentifier] = rule
        lock.unlock()
    }

    public func removeRule(forBundleIdentifier bundleID: String) {
        lock.lock()
        rulesByBundleID.removeValue(forKey: bundleID)
        lock.unlock()
    }

    public func rule(forBundleIdentifier bundleID: String) -> PerAppRule? {
        lock.lock()
        defer { lock.unlock() }
        return rulesByBundleID[bundleID]
    }

    public func allRules() -> [PerAppRule] {
        lock.lock()
        defer { lock.unlock() }
        return rulesByBundleID.values.sorted { $0.bundleIdentifier < $1.bundleIdentifier }
    }

    public func resolvedCorrectionMode(
        for bundleID: String?,
        globalMode: CorrectionMode
    ) -> CorrectionMode {
        guard let bundleID else { return globalMode }
        lock.lock()
        let mode = rulesByBundleID[bundleID]?.correctionMode
        lock.unlock()
        return mode ?? globalMode
    }

    public func resolvedPreferredLanguage(for bundleID: String?) -> Language? {
        guard let bundleID else { return nil }
        lock.lock()
        let lang = rulesByBundleID[bundleID]?.preferredLanguage
        lock.unlock()
        return lang
    }

    public func resolvedPasteboardOnRelease(for bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        lock.lock()
        let rule = rulesByBundleID[bundleID]
        lock.unlock()
        if let rule {
            return rule.pasteboardOnRelease
        }
        return Self.defaultPasteboardOnReleaseBundleIDs.contains(bundleID)
    }

    public func isPasteboardOnReleaseEnabledForActiveApp() -> Bool {
        resolvedPasteboardOnRelease(for: activeBundleIdentifier)
    }

    public func resolvedDeletionGranularity(for bundleID: String?) -> DeletionGranularity {
        guard let bundleID else { return .unicodeScalar }
        lock.lock()
        let explicit = rulesByBundleID[bundleID]?.deletionGranularity
        lock.unlock()
        if let explicit {
            return explicit
        }
        if Self.defaultGraphemeDeletionBundleIDs.contains(bundleID) {
            return .graphemeCluster
        }
        return .unicodeScalar
    }

    public static func defaultPreferAXRangeReplacement(for bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return defaultAXRangeReplacementBundleIDs.contains(bundleID)
    }

    public func resolvedPreferAXRangeReplacement(for bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        lock.lock()
        let rule = rulesByBundleID[bundleID]
        lock.unlock()
        if let rule {
            return rule.preferAXRangeReplacement
        }
        return Self.defaultAXRangeReplacementBundleIDs.contains(bundleID)
    }

    public func save(to url: URL? = nil) throws {
        guard let targetURL = url ?? storageURL else { return }
        let rules = allRules()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(rules)
        let dir = targetURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try data.write(to: targetURL, options: .atomic)
    }

    public func load(from url: URL? = nil) throws {
        guard let sourceURL = url ?? storageURL else { return }
        let data = try Data(contentsOf: sourceURL)
        let decoded = try JSONDecoder().decode([PerAppRule].self, from: data)
        lock.lock()
        rulesByBundleID.removeAll()
        for rule in decoded {
            rulesByBundleID[rule.bundleIdentifier] = rule
        }
        lock.unlock()
    }
}
