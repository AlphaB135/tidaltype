import Carbon
import Foundation
import LayoutKit

public struct TISInputSourceDescriptor: Equatable, Sendable {
    public let sourceID: String
    public let primaryLanguage: String?
    public let isSelectCapable: Bool
    public let isEnabled: Bool

    public init(
        sourceID: String,
        primaryLanguage: String?,
        isSelectCapable: Bool = true,
        isEnabled: Bool = true
    ) {
        self.sourceID = sourceID
        self.primaryLanguage = primaryLanguage
        self.isSelectCapable = isSelectCapable
        self.isEnabled = isEnabled
    }
}

public enum InputSourceError: Error, Equatable, Sendable {
    case missingInputSource(Language)
    case selectionFailed(OSStatus)
}

public protocol TISSystemBackend: Sendable {
    func enabledSelectableSources() -> [TISInputSourceDescriptor]
    func currentSourceDescriptor() -> TISInputSourceDescriptor?
    func selectSource(withID sourceID: String) throws
    func startObservingSourceChanges(_ handler: @escaping @Sendable () -> Void) -> AnyObject?
    func stopObservingSourceChanges(_ token: AnyObject)
    func currentKeyboardLayoutSnapshot(language: Language?) -> KeyboardLayoutSnapshot?
}

public extension TISSystemBackend {
    func currentKeyboardLayoutSnapshot(language: Language?) -> KeyboardLayoutSnapshot? {
        nil
    }
}

private final class TISNotificationObserverToken: @unchecked Sendable {
    let handler: @Sendable () -> Void
    var isRemoved = false

    init(handler: @escaping @Sendable () -> Void) {
        self.handler = handler
    }
}

public final class SystemTISBackend: TISSystemBackend, @unchecked Sendable {
    public init() {}

    public func enabledSelectableSources() -> [TISInputSourceDescriptor] {
        runOnMainSync {
            let filter: [CFString: Any] = [
                kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource!,
                kTISPropertyInputSourceIsSelectCapable: kCFBooleanTrue!,
                kTISPropertyInputSourceIsEnabled: kCFBooleanTrue!,
            ]
            guard let unmanagedList = TISCreateInputSourceList(filter as CFDictionary, false) else {
                return []
            }
            let sources = unmanagedList.takeRetainedValue() as? [TISInputSource] ?? []
            return sources.compactMap { Self.descriptor(for: $0) }
        }
    }

    public func currentSourceDescriptor() -> TISInputSourceDescriptor? {
        runOnMainSync {
            let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
            return Self.descriptor(for: current)
        }
    }

    public func selectSource(withID sourceID: String) throws {
        try runOnMainSync {
            let filter: [CFString: Any] = [
                kTISPropertyInputSourceID: sourceID as CFString,
            ]
            guard let unmanagedList = TISCreateInputSourceList(filter as CFDictionary, false),
                  let sources = unmanagedList.takeRetainedValue() as? [TISInputSource],
                  let target = sources.first else {
                throw InputSourceError.selectionFailed(OSStatus(paramErr))
            }
            let status = TISSelectInputSource(target)
            if status != noErr {
                throw InputSourceError.selectionFailed(status)
            }
        }
    }

    public func startObservingSourceChanges(_ handler: @escaping @Sendable () -> Void) -> AnyObject? {
        let token: TISNotificationObserverToken = runOnMainSync {
            let token = TISNotificationObserverToken(handler: handler)
            let observerPtr = Unmanaged.passRetained(token).toOpaque()
            let callback: CFNotificationCallback = { _, observer, _, _, _ in
                guard let observer else { return }
                let box = Unmanaged<TISNotificationObserverToken>.fromOpaque(observer).takeUnretainedValue()
                box.handler()
            }
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDistributedCenter(),
                observerPtr,
                callback,
                kTISNotifySelectedKeyboardInputSourceChanged,
                nil,
                .deliverImmediately
            )
            return token
        }
        return token
    }

    public func stopObservingSourceChanges(_ token: AnyObject) {
        guard let box = token as? TISNotificationObserverToken else { return }
        runOnMainSync {
            guard !box.isRemoved else { return }
            box.isRemoved = true
            let observerPtr = Unmanaged.passUnretained(box).toOpaque()
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDistributedCenter(),
                observerPtr,
                CFNotificationName(kTISNotifySelectedKeyboardInputSourceChanged),
                nil
            )
            Unmanaged.passUnretained(box).release()
        }
    }

    public func currentKeyboardLayoutSnapshot(language: Language?) -> KeyboardLayoutSnapshot? {
        runOnMainSync {
            let layoutSource = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
            let sourceID = Self.stringProperty(layoutSource, kTISPropertyInputSourceID) ?? ""
            let languages = Self.stringArrayProperty(layoutSource, kTISPropertyInputSourceLanguages)
            let primaryLang = languages.first
            let descriptor = TISInputSourceDescriptor(
                sourceID: sourceID,
                primaryLanguage: primaryLang,
                isSelectCapable: true,
                isEnabled: true
            )
            let resolvedLanguage = language
                ?? TISInputSourceController.classifyLanguage(descriptor)
                ?? .english

            let layoutID: KeyboardLayoutID
            switch sourceID {
            case "com.apple.keylayout.Thai-PattaChote":
                layoutID = .thaiPattachote
            case "com.apple.keylayout.Dvorak", "com.apple.keylayout.DVORAK-QWERTYCMD":
                layoutID = .dvorak
            default:
                layoutID = (resolvedLanguage == .thai) ? .thaiKedmanee : .usQwerty
            }

            let data = Self.dataProperty(layoutSource, kTISPropertyUnicodeKeyLayoutData)
            return KeyboardLayoutSnapshot(
                layoutID: layoutID,
                language: resolvedLanguage,
                keyboardType: UInt32(LMGetKbdType()),
                unicodeLayoutData: data
            )
        }
    }

    private func runOnMainSync<T: Sendable>(_ work: @Sendable () throws -> T) rethrows -> T {
        if Thread.isMainThread {
            return try work()
        }
        return try DispatchQueue.main.sync {
            try work()
        }
    }

    private static func descriptor(for source: TISInputSource) -> TISInputSourceDescriptor? {
        guard let sourceID = stringProperty(source, kTISPropertyInputSourceID) else {
            return nil
        }
        let languages = stringArrayProperty(source, kTISPropertyInputSourceLanguages)
        let primaryLanguage = languages.first
        let isSelectCapable = boolProperty(source, kTISPropertyInputSourceIsSelectCapable)
        let isEnabled = boolProperty(source, kTISPropertyInputSourceIsEnabled)
        return TISInputSourceDescriptor(
            sourceID: sourceID,
            primaryLanguage: primaryLanguage,
            isSelectCapable: isSelectCapable,
            isEnabled: isEnabled
        )
    }

    private static func stringProperty(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let ptr = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFTypeRef>.fromOpaque(ptr).takeUnretainedValue() as? String
    }

    private static func stringArrayProperty(_ source: TISInputSource, _ key: CFString) -> [String] {
        guard let ptr = TISGetInputSourceProperty(source, key) else { return [] }
        return Unmanaged<CFTypeRef>.fromOpaque(ptr).takeUnretainedValue() as? [String] ?? []
    }

    private static func boolProperty(_ source: TISInputSource, _ key: CFString) -> Bool {
        guard let ptr = TISGetInputSourceProperty(source, key) else { return false }
        return Unmanaged<CFTypeRef>.fromOpaque(ptr).takeUnretainedValue() as? Bool ?? false
    }

    private static func dataProperty(_ source: TISInputSource, _ key: CFString) -> Data? {
        guard let ptr = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFTypeRef>.fromOpaque(ptr).takeUnretainedValue() as? Data
    }
}

public final class TISInputSourceController: InputSourceControlling, @unchecked Sendable {
    private static let defaultSessionID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    private let lock = NSCondition()
    private let backend: any TISSystemBackend
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let selfNotificationWindow: Duration

    private var cachedLanguage: Language?
    private var confirmedLanguage: Language?
    private var hasCachedLanguage = false
    private var cacheGeneration: UInt64 = 0
    private var latestWorkerRequestID: UInt64 = 0
    private var pendingWorkerRequestID: UInt64?
    private var cachedSources: [TISInputSourceDescriptor] = []
    private var _preferredThaiLayout: KeyboardLayoutID = .thaiKedmanee
    private var _preferredEnglishLayout: KeyboardLayoutID = .usQwerty
    private var hasExplicitThaiLayout = false
    private var hasExplicitEnglishLayout = false
    private var recentSelfSwitches: [Language: ContinuousClock.Instant] = [:]
    private var observerToken: AnyObject?
    private var activeSessions: Set<UUID> = []

    private var _onExternalLanguageChange: (@Sendable (Language?) -> Void)?
    private var _onLayoutSnapshotChanged: (@Sendable (KeyboardLayoutSnapshot) -> Void)?
    private var _onPreferredLayoutsChanged: (@Sendable (KeyboardLayoutID, KeyboardLayoutID) -> Void)?

    public var onExternalLanguageChange: (@Sendable (Language?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onExternalLanguageChange
        }
        set {
            lock.lock()
            _onExternalLanguageChange = newValue
            lock.unlock()
        }
    }

    public var onLayoutSnapshotChanged: (@Sendable (KeyboardLayoutSnapshot) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onLayoutSnapshotChanged
        }
        set {
            lock.lock()
            _onLayoutSnapshotChanged = newValue
            lock.unlock()
        }
    }

    public var onPreferredLayoutsChanged: (@Sendable (KeyboardLayoutID, KeyboardLayoutID) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onPreferredLayoutsChanged
        }
        set {
            lock.lock()
            _onPreferredLayoutsChanged = newValue
            lock.unlock()
        }
    }

    public func preferredLayouts() -> (thai: KeyboardLayoutID, english: KeyboardLayoutID) {
        lock.lock()
        defer { lock.unlock() }
        return (thai: _preferredThaiLayout, english: _preferredEnglishLayout)
    }

    public init(
        backend: any TISSystemBackend = SystemTISBackend(),
        selfNotificationWindow: Duration = .milliseconds(400),
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.backend = backend
        self.selfNotificationWindow = selfNotificationWindow
        self.clock = clock
    }

    deinit {
        stopObserving()
    }

    public func startObserving() {
        startObserving(sessionID: Self.defaultSessionID)
    }

    internal func startObserving(sessionID: UUID) {
        lock.lock()
        activeSessions.insert(sessionID)
        let alreadyObserving = (observerToken != nil)
        let alreadyHasCached = hasCachedLanguage
        lock.unlock()

        if alreadyObserving {
            if !alreadyHasCached {
                let sources = backend.enabledSelectableSources()
                let initialDesc = backend.currentSourceDescriptor()
                let initialLang = initialDesc.flatMap { Self.classifyLanguage($0) }
                var layoutsUpdate: (thai: KeyboardLayoutID, english: KeyboardLayoutID)?
                var preferredLayoutsCb: (@Sendable (KeyboardLayoutID, KeyboardLayoutID) -> Void)?
                lock.lock()
                if activeSessions.contains(sessionID) && !hasCachedLanguage {
                    cachedSources = sources
                    cachedLanguage = initialLang
                    confirmedLanguage = initialLang
                    hasCachedLanguage = true
                    cacheGeneration &+= 1
                    let synced = syncPreferredLayoutsLocked(sources: sources, activeDescriptor: initialDesc)
                    layoutsUpdate = (synced.thai, synced.english)
                    preferredLayoutsCb = _onPreferredLayoutsChanged
                }
                lock.unlock()
                if let layoutsUpdate {
                    preferredLayoutsCb?(layoutsUpdate.thai, layoutsUpdate.english)
                }
            }
            return
        }

        let token = backend.startObservingSourceChanges { [weak self] in
            self?.processInputSourceChangedNotification()
        }

        lock.lock()
        guard activeSessions.contains(sessionID) else {
            lock.unlock()
            if let token {
                backend.stopObservingSourceChanges(token)
            }
            return
        }
        let installedToken: Bool
        if observerToken == nil {
            observerToken = token
            installedToken = true
        } else {
            installedToken = false
        }
        lock.unlock()

        if !installedToken, let token {
            backend.stopObservingSourceChanges(token)
        }

        let sources = backend.enabledSelectableSources()
        let initialDesc = backend.currentSourceDescriptor()
        let initialLang = initialDesc.flatMap { Self.classifyLanguage($0) }

        lock.lock()
        guard activeSessions.contains(sessionID) else {
            lock.unlock()
            return
        }
        let syncedLayouts: (changed: Bool, thai: KeyboardLayoutID, english: KeyboardLayoutID)
        if installedToken || !hasCachedLanguage {
            cachedSources = sources
            cachedLanguage = initialLang
            confirmedLanguage = initialLang
            hasCachedLanguage = true
            cacheGeneration &+= 1
            syncedLayouts = syncPreferredLayoutsLocked(sources: sources, activeDescriptor: initialDesc)
        } else {
            syncedLayouts = (false, _preferredThaiLayout, _preferredEnglishLayout)
        }
        let layoutCb = _onLayoutSnapshotChanged
        let preferredLayoutsCb = _onPreferredLayoutsChanged
        lock.unlock()

        if installedToken || syncedLayouts.changed {
            preferredLayoutsCb?(syncedLayouts.thai, syncedLayouts.english)
        }
        if installedToken,
           let initialLang,
           let snap = backend.currentKeyboardLayoutSnapshot(language: initialLang) {
            layoutCb?(snap)
        }
    }

    public func stopObserving() {
        lock.lock()
        activeSessions.removeAll()
        let token = observerToken
        observerToken = nil
        hasCachedLanguage = false
        cachedLanguage = nil
        confirmedLanguage = nil
        hasExplicitThaiLayout = false
        hasExplicitEnglishLayout = false
        recentSelfSwitches.removeAll()
        cacheGeneration &+= 1
        latestWorkerRequestID &+= 1
        pendingWorkerRequestID = nil
        lock.broadcast()
        lock.unlock()
        if let token {
            backend.stopObservingSourceChanges(token)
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
        hasCachedLanguage = false
        cachedLanguage = nil
        confirmedLanguage = nil
        hasExplicitThaiLayout = false
        hasExplicitEnglishLayout = false
        recentSelfSwitches.removeAll()
        cacheGeneration &+= 1
        latestWorkerRequestID &+= 1
        pendingWorkerRequestID = nil
        lock.broadcast()
        lock.unlock()
        if let token {
            backend.stopObservingSourceChanges(token)
        }
    }

    public func cachedOrCurrentLanguage() -> Language? {
        lock.lock()
        let observing = (observerToken != nil)
        let hasCached = hasCachedLanguage
        let cached = cachedLanguage
        lock.unlock()
        if observing && hasCached {
            return cached
        }
        return currentLanguage()
    }

    public func currentLanguage() -> Language? {
        guard let desc = backend.currentSourceDescriptor() else {
            lock.lock()
            let fallback = cachedLanguage
            lock.unlock()
            return fallback
        }
        let lang = Self.classifyLanguage(desc)
        lock.lock()
        cachedLanguage = lang
        confirmedLanguage = lang
        hasCachedLanguage = true
        cacheGeneration &+= 1
        let synced = syncPreferredLayoutsLocked(activeDescriptor: desc)
        let preferredLayoutsCb = _onPreferredLayoutsChanged
        lock.unlock()
        if synced.changed {
            preferredLayoutsCb?(synced.thai, synced.english)
        }
        return lang
    }

    public func selectLanguage(_ language: Language) throws {
        let sources = backend.enabledSelectableSources()
        lock.lock()
        cachedSources = sources
        let seeded = syncPreferredLayoutsLocked(sources: sources)
        let seededCb = _onPreferredLayoutsChanged
        lock.unlock()
        if seeded.changed {
            seededCb?(seeded.thai, seeded.english)
        }
        guard let target = Self.preferredSource(for: language, from: sources) else {
            throw InputSourceError.missingInputSource(language)
        }

        if let currentDesc = backend.currentSourceDescriptor() {
            let currentLang = Self.classifyLanguage(currentDesc)
            let alreadySelected = (currentDesc.sourceID == target.sourceID || currentLang == language)
            lock.lock()
            cachedLanguage = currentLang
            confirmedLanguage = currentLang
            hasCachedLanguage = true
            cacheGeneration &+= 1
            let syncedCurrent = syncPreferredLayoutsLocked(activeDescriptor: currentDesc)
            let currentLayoutsCb = _onPreferredLayoutsChanged
            if alreadySelected {
                latestWorkerRequestID &+= 1
                pendingWorkerRequestID = nil
                lock.broadcast()
            }
            lock.unlock()
            if syncedCurrent.changed {
                currentLayoutsCb?(syncedCurrent.thai, syncedCurrent.english)
            }
            if alreadySelected {
                return
            }
        } else {
            lock.lock()
            let alreadySelected = (hasCachedLanguage && cachedLanguage == language)
            if alreadySelected {
                latestWorkerRequestID &+= 1
                pendingWorkerRequestID = nil
                lock.broadcast()
            }
            lock.unlock()
            if alreadySelected {
                return
            }
        }

        let now = clock()
        let deadline = now + selfNotificationWindow
        lock.lock()
        recentSelfSwitches = recentSelfSwitches.filter { $0.value >= now }
        recentSelfSwitches[language] = deadline
        latestWorkerRequestID &+= 1
        let syncRequestID = latestWorkerRequestID
        pendingWorkerRequestID = syncRequestID
        lock.unlock()

        defer {
            lock.lock()
            if pendingWorkerRequestID == syncRequestID {
                pendingWorkerRequestID = nil
                lock.broadcast()
            }
            lock.unlock()
        }

        do {
            try backend.selectSource(withID: target.sourceID)
        } catch {
            clearPendingSelfSwitch(for: language)
            throw error
        }

        lock.lock()
        cachedLanguage = language
        confirmedLanguage = language
        hasCachedLanguage = true
        cacheGeneration &+= 1
        let syncedTarget = syncPreferredLayoutsLocked(activeDescriptor: target)
        if pendingWorkerRequestID == syncRequestID {
            pendingWorkerRequestID = nil
            lock.broadcast()
        }
        let layoutCb = _onLayoutSnapshotChanged
        let preferredLayoutsCb = _onPreferredLayoutsChanged
        lock.unlock()

        if syncedTarget.changed {
            preferredLayoutsCb?(syncedTarget.thai, syncedTarget.english)
        }
        if let snap = backend.currentKeyboardLayoutSnapshot(language: language) {
            layoutCb?(snap)
        }
    }

    public func selectLanguageFromWorker(
        _ language: Language,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws {
        guard !isCancelled() else { return }

        if Thread.isMainThread {
            try selectLanguage(language)
            return
        }

        lock.lock()
        let observing = (observerToken != nil)
        let hasCached = hasCachedLanguage
        let confirmed = confirmedLanguage
        let cached = cachedLanguage
        let knownSources = cachedSources
        if observing && hasCached && confirmed == language && cached == language {
            lock.unlock()
            return
        }
        lock.unlock()

        let resolvedTargetID: String?
        if !knownSources.isEmpty,
           let target = Self.preferredSource(for: language, from: knownSources) {
            resolvedTargetID = target.sourceID
        } else {
            resolvedTargetID = nil
        }

        let now = clock()
        let deadline = now + selfNotificationWindow
        lock.lock()
        if observerToken != nil
            && hasCachedLanguage
            && confirmedLanguage == language
            && cachedLanguage == language {
            lock.unlock()
            return
        }
        cacheGeneration &+= 1
        latestWorkerRequestID &+= 1
        let requestID = latestWorkerRequestID
        recentSelfSwitches = recentSelfSwitches.filter { $0.value >= now }
        recentSelfSwitches[language] = deadline
        cachedLanguage = language
        hasCachedLanguage = true
        pendingWorkerRequestID = requestID
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.lock()
                if self.pendingWorkerRequestID == requestID {
                    self.pendingWorkerRequestID = nil
                    self.lock.broadcast()
                }
                self.lock.unlock()
            }
            self.lock.lock()
            let isCurrent = (self.latestWorkerRequestID == requestID)
            self.lock.unlock()
            guard isCurrent else { return }

            if isCancelled() {
                self.restoreAfterWorkerFailure(
                    requestID: requestID,
                    targetLanguage: language,
                    queryLiveSource: false
                )
                return
            }

            let targetDescriptor: TISInputSourceDescriptor?
            let targetID: String
            if let resolvedTargetID {
                targetID = resolvedTargetID
                targetDescriptor = knownSources.first(where: { $0.sourceID == resolvedTargetID })
            } else {
                let loadedSources = self.backend.enabledSelectableSources()
                self.lock.lock()
                guard self.latestWorkerRequestID == requestID else {
                    self.lock.unlock()
                    return
                }
                self.cachedSources = loadedSources
                let syncedLoaded = self.syncPreferredLayoutsLocked(sources: loadedSources)
                let loadedLayoutsCb = self._onPreferredLayoutsChanged
                self.lock.unlock()
                if syncedLoaded.changed {
                    loadedLayoutsCb?(syncedLoaded.thai, syncedLoaded.english)
                }
                guard let target = Self.preferredSource(for: language, from: loadedSources) else {
                    self.restoreAfterWorkerFailure(
                        requestID: requestID,
                        targetLanguage: language,
                        queryLiveSource: true
                    )
                    return
                }
                targetID = target.sourceID
                targetDescriptor = target
            }

            func finishWorkerSwitchSuccess(selectedDescriptor: TISInputSourceDescriptor?) {
                self.lock.lock()
                var syncedSelected: (changed: Bool, thai: KeyboardLayoutID, english: KeyboardLayoutID) = (
                    false,
                    self._preferredThaiLayout,
                    self._preferredEnglishLayout
                )
                if self.latestWorkerRequestID == requestID {
                    self.confirmedLanguage = language
                    self.cachedLanguage = language
                    self.hasCachedLanguage = true
                    self.cacheGeneration &+= 1
                    syncedSelected = self.syncPreferredLayoutsLocked(activeDescriptor: selectedDescriptor)
                }
                let layoutCb = self._onLayoutSnapshotChanged
                let preferredLayoutsCb = self._onPreferredLayoutsChanged
                self.lock.unlock()
                if syncedSelected.changed {
                    preferredLayoutsCb?(syncedSelected.thai, syncedSelected.english)
                }
                if let snap = self.backend.currentKeyboardLayoutSnapshot(language: language) {
                    layoutCb?(snap)
                }
            }

            do {
                try self.backend.selectSource(withID: targetID)
                finishWorkerSwitchSuccess(selectedDescriptor: targetDescriptor)
            } catch {
                var recovered = false
                if resolvedTargetID != nil {
                    let reloadedSources = self.backend.enabledSelectableSources()
                    self.lock.lock()
                    let stillCurrent = (self.latestWorkerRequestID == requestID)
                    var syncedReload: (changed: Bool, thai: KeyboardLayoutID, english: KeyboardLayoutID) = (
                        false,
                        self._preferredThaiLayout,
                        self._preferredEnglishLayout
                    )
                    if stillCurrent {
                        self.cachedSources = reloadedSources
                        syncedReload = self.syncPreferredLayoutsLocked(sources: reloadedSources)
                    }
                    let reloadLayoutsCb = self._onPreferredLayoutsChanged
                    self.lock.unlock()
                    if syncedReload.changed {
                        reloadLayoutsCb?(syncedReload.thai, syncedReload.english)
                    }
                    if stillCurrent,
                       !isCancelled(),
                       let freshTarget = Self.preferredSource(for: language, from: reloadedSources),
                       freshTarget.sourceID != targetID {
                        do {
                            try self.backend.selectSource(withID: freshTarget.sourceID)
                            finishWorkerSwitchSuccess(selectedDescriptor: freshTarget)
                            recovered = true
                        } catch {
                            // Fall through to restoreAfterWorkerFailure below.
                        }
                    }
                }
                if !recovered {
                    self.restoreAfterWorkerFailure(
                        requestID: requestID,
                        targetLanguage: language,
                        queryLiveSource: true,
                        reloadSources: (resolvedTargetID == nil)
                    )
                }
            }
        }
    }

    private func restoreAfterWorkerFailure(
        requestID: UInt64,
        targetLanguage: Language,
        queryLiveSource: Bool,
        reloadSources: Bool = false
    ) {
        let reloadedSources: [TISInputSourceDescriptor]? = reloadSources
            ? backend.enabledSelectableSources()
            : nil
        let liveDesc: TISInputSourceDescriptor? = queryLiveSource
            ? backend.currentSourceDescriptor()
            : nil
        let hasLiveDesc = (liveDesc != nil)
        let liveLanguage = liveDesc.flatMap { Self.classifyLanguage($0) }

        lock.lock()
        guard latestWorkerRequestID == requestID else {
            lock.unlock()
            return
        }
        recentSelfSwitches.removeValue(forKey: targetLanguage)
        if let reloadedSources {
            cachedSources = reloadedSources
        }
        if hasLiveDesc {
            confirmedLanguage = liveLanguage
            cachedLanguage = liveLanguage
            hasCachedLanguage = true
        } else {
            cachedLanguage = confirmedLanguage
        }
        let synced = syncPreferredLayoutsLocked(sources: reloadedSources, activeDescriptor: liveDesc)
        let preferredLayoutsCb = _onPreferredLayoutsChanged
        cacheGeneration &+= 1
        lock.unlock()
        if synced.changed {
            preferredLayoutsCb?(synced.thai, synced.english)
        }
    }

    private func clearPendingSelfSwitch(for language: Language) {
        lock.lock()
        recentSelfSwitches.removeValue(forKey: language)
        lock.unlock()
    }

    public func installedRequiredLanguages() -> (thai: Bool, english: Bool) {
        let sources = backend.enabledSelectableSources()
        lock.lock()
        cachedSources = sources
        let synced = syncPreferredLayoutsLocked(sources: sources)
        let preferredLayoutsCb = _onPreferredLayoutsChanged
        lock.unlock()
        if synced.changed {
            preferredLayoutsCb?(synced.thai, synced.english)
        }
        var hasThai = false
        var hasEnglish = false
        for source in sources {
            switch Self.classifyLanguage(source) {
            case .thai:
                hasThai = true
            case .english:
                hasEnglish = true
            case nil:
                break
            }
        }
        return (thai: hasThai, english: hasEnglish)
    }

    @discardableResult
    public func handleObservedInputSourceChange(_ observedLanguage: Language?) -> Bool {
        let isSelfTriggered: Bool
        let callback: (@Sendable (Language?) -> Void)?
        let now = clock()

        lock.lock()
        recentSelfSwitches = recentSelfSwitches.filter { $0.value >= now }
        if let observedLanguage,
           let deadline = recentSelfSwitches[observedLanguage],
           now <= deadline {
            // Keep suppression active across duplicate/rapid macOS TIS notifications within selfNotificationWindow
            // so rapid Shift+Delete toggles never trigger spurious externalLanguageChanged resets.
            isSelfTriggered = true
            confirmedLanguage = observedLanguage
            let hasNewerPendingTarget: Bool
            if let currentCached = cachedLanguage,
               currentCached != observedLanguage,
               let cachedDeadline = recentSelfSwitches[currentCached],
               cachedDeadline >= deadline {
                hasNewerPendingTarget = true
            } else {
                hasNewerPendingTarget = false
            }
            if !hasNewerPendingTarget {
                cachedLanguage = observedLanguage
            }
        } else {
            recentSelfSwitches.removeAll()
            latestWorkerRequestID &+= 1
            pendingWorkerRequestID = nil
            lock.broadcast()
            isSelfTriggered = false
            cachedLanguage = observedLanguage
            confirmedLanguage = observedLanguage
        }
        hasCachedLanguage = true
        cacheGeneration &+= 1
        callback = _onExternalLanguageChange
        lock.unlock()

        if isSelfTriggered {
            return false
        }
        callback?(observedLanguage)
        return true
    }

    @discardableResult
    public func waitForPendingWorkerSwitch(
        timeout: Duration,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> Bool {
        guard !Thread.isMainThread, timeout > .zero else {
            lock.lock()
            let done = (pendingWorkerRequestID == nil)
            lock.unlock()
            return done
        }
        let deadline = ContinuousClock.now + timeout
        lock.lock()
        defer { lock.unlock() }
        while pendingWorkerRequestID != nil && !isCancelled() {
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { break }
            let slice = min(remaining, .milliseconds(2))
            let comps = slice.components
            let seconds = Double(comps.seconds) + Double(comps.attoseconds) / 1e18
            if seconds <= 0 {
                break
            }
            lock.wait(until: Date(timeIntervalSinceNow: seconds))
        }
        return pendingWorkerRequestID == nil
    }

    private func syncPreferredLayoutsLocked(
        sources: [TISInputSourceDescriptor]? = nil,
        activeDescriptor: TISInputSourceDescriptor? = nil
    ) -> (changed: Bool, thai: KeyboardLayoutID, english: KeyboardLayoutID) {
        let oldThai = _preferredThaiLayout
        let oldEnglish = _preferredEnglishLayout

        if let sources, !sources.isEmpty {
            let eligible = sources.filter { $0.isEnabled && $0.isSelectCapable }
            let thaiLayouts = Set(
                eligible
                    .filter { Self.classifyLanguage($0) == .thai }
                    .compactMap { Self.layoutID(for: $0) }
            )
            if !thaiLayouts.isEmpty && (!hasExplicitThaiLayout || !thaiLayouts.contains(_preferredThaiLayout)) {
                if let seeded = Self.preferredSource(for: .thai, from: sources).flatMap({ Self.layoutID(for: $0) }) {
                    _preferredThaiLayout = seeded
                }
            }

            let englishLayouts = Set(
                eligible
                    .filter { Self.classifyLanguage($0) == .english }
                    .compactMap { Self.layoutID(for: $0) }
            )
            if !englishLayouts.isEmpty && (!hasExplicitEnglishLayout || !englishLayouts.contains(_preferredEnglishLayout)) {
                if let seeded = Self.preferredSource(for: .english, from: sources).flatMap({ Self.layoutID(for: $0) }) {
                    _preferredEnglishLayout = seeded
                }
            }
        }

        if let activeDescriptor,
           let activeLang = Self.classifyLanguage(activeDescriptor),
           let activeLayout = Self.layoutID(for: activeDescriptor) {
            switch activeLang {
            case .thai:
                _preferredThaiLayout = activeLayout
                hasExplicitThaiLayout = true
            case .english:
                _preferredEnglishLayout = activeLayout
                hasExplicitEnglishLayout = true
            }
        }

        return (
            changed: oldThai != _preferredThaiLayout || oldEnglish != _preferredEnglishLayout,
            thai: _preferredThaiLayout,
            english: _preferredEnglishLayout
        )
    }

    private func processInputSourceChangedNotification() {
        let desc = backend.currentSourceDescriptor()
        let observed: Language?
        if let desc {
            observed = Self.classifyLanguage(desc)
            lock.lock()
            let knownContainsDesc = cachedSources.contains(where: { $0.sourceID == desc.sourceID })
            lock.unlock()
            let refreshedSources: [TISInputSourceDescriptor]? = knownContainsDesc
                ? nil
                : backend.enabledSelectableSources()
            lock.lock()
            if let refreshedSources {
                cachedSources = refreshedSources
            }
            let synced = syncPreferredLayoutsLocked(sources: refreshedSources, activeDescriptor: desc)
            let preferredLayoutsCb = _onPreferredLayoutsChanged
            lock.unlock()
            if synced.changed {
                preferredLayoutsCb?(synced.thai, synced.english)
            }
        } else {
            lock.lock()
            observed = cachedLanguage
            lock.unlock()
        }
        let layoutCb = onLayoutSnapshotChanged
        if let snap = backend.currentKeyboardLayoutSnapshot(language: observed) {
            layoutCb?(snap)
        }
        _ = handleObservedInputSourceChange(observed)
    }

    public static func layoutID(for descriptor: TISInputSourceDescriptor) -> KeyboardLayoutID? {
        guard let lang = classifyLanguage(descriptor) else { return nil }
        switch descriptor.sourceID {
        case "com.apple.keylayout.Thai-PattaChote":
            return .thaiPattachote
        case "com.apple.keylayout.Dvorak", "com.apple.keylayout.DVORAK-QWERTYCMD":
            return .dvorak
        default:
            return (lang == .thai) ? .thaiKedmanee : .usQwerty
        }
    }

    public static func classifyLanguage(_ descriptor: TISInputSourceDescriptor) -> Language? {
        let id = descriptor.sourceID
        let primary = descriptor.primaryLanguage?.lowercased()

        // Check Thai first! On macOS 27.0.1, com.apple.keylayout.Thai lists "en" as a secondary language.
        if id.hasPrefix("com.apple.keylayout.Thai")
            || primary == "th"
            || primary?.hasPrefix("th-") == true {
            return .thai
        }

        if id == "com.apple.keylayout.US"
            || id == "com.apple.keylayout.ABC"
            || id == "com.apple.keylayout.Dvorak"
            || id == "com.apple.keylayout.DVORAK-QWERTYCMD"
            || primary == "en"
            || primary?.hasPrefix("en-") == true {
            return .english
        }

        return nil
    }

    public static func preferredSource(
        for language: Language,
        from sources: [TISInputSourceDescriptor]
    ) -> TISInputSourceDescriptor? {
        let eligible = sources.filter { $0.isEnabled && $0.isSelectCapable }
        switch language {
        case .thai:
            let thaiSources = eligible.filter { classifyLanguage($0) == .thai }
            if let kedmanee = thaiSources.first(where: { $0.sourceID == "com.apple.keylayout.Thai" }) {
                return kedmanee
            }
            if let pattachote = thaiSources.first(where: { $0.sourceID == "com.apple.keylayout.Thai-PattaChote" }) {
                return pattachote
            }
            if let nonQwerty = thaiSources.first(where: { $0.sourceID != "com.apple.keylayout.Thai-QWERTY" }) {
                return nonQwerty
            }
            return thaiSources.first

        case .english:
            let enSources = eligible.filter { classifyLanguage($0) == .english }
            if let us = enSources.first(where: { $0.sourceID == "com.apple.keylayout.US" }) {
                return us
            }
            if let abc = enSources.first(where: { $0.sourceID == "com.apple.keylayout.ABC" }) {
                return abc
            }
            return enSources.first
        }
    }
}
