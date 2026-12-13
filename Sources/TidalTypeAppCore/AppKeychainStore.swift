import Foundation
import VoiceKit

public struct AppKeychainStore: KeychainStoring {
    private final class CacheBox: @unchecked Sendable {
        let lock = NSLock()
        var cachedKey: String?
        var cachedModifiedAt: Date?
    }

    private let underlying: KeychainStore
    private let cache = CacheBox()

    public var service: String { underlying.service }
    public var account: String { underlying.account }

    public init(
        service: String = KeychainStore.defaultService,
        account: String = KeychainStore.defaultAccount
    ) {
        self.underlying = KeychainStore(service: service, account: account)
    }

    public func hasAPIKey() -> Bool {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        switch underlying.itemPresence() {
        case .missing:
            cache.cachedKey = nil
            cache.cachedModifiedAt = nil
            return false
        case let .present(modifiedAt):
            if let modifiedAt, let cachedMod = cache.cachedModifiedAt, modifiedAt != cachedMod {
                cache.cachedKey = nil
                cache.cachedModifiedAt = nil
            }
            return true
        case .unavailable:
            return cache.cachedKey != nil
        }
    }

    public func readAPIKey() throws -> String? {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        let presence = underlying.itemPresence()
        switch presence {
        case .missing:
            cache.cachedKey = nil
            cache.cachedModifiedAt = nil
            return nil
        case let .present(modifiedAt):
            if let cached = cache.cachedKey,
               let mod = modifiedAt,
               let cachedMod = cache.cachedModifiedAt,
               mod == cachedMod {
                return cached
            }
            do {
                let fetched = try underlying.readAPIKey()
                if let fetched, !fetched.isEmpty {
                    cache.cachedKey = fetched
                    if let modifiedAt {
                        cache.cachedModifiedAt = modifiedAt
                    } else if case let .present(refreshedMod) = underlying.itemPresence() {
                        cache.cachedModifiedAt = refreshedMod
                    } else {
                        cache.cachedModifiedAt = nil
                    }
                    return fetched
                }
                cache.cachedKey = nil
                cache.cachedModifiedAt = nil
                return nil
            } catch {
                cache.cachedKey = nil
                cache.cachedModifiedAt = nil
                throw error
            }
        case .unavailable:
            do {
                let fetched = try underlying.readAPIKey()
                if let fetched, !fetched.isEmpty {
                    cache.cachedKey = fetched
                    if case let .present(refreshedMod) = underlying.itemPresence() {
                        cache.cachedModifiedAt = refreshedMod
                    } else {
                        cache.cachedModifiedAt = nil
                    }
                    return fetched
                }
                cache.cachedKey = nil
                cache.cachedModifiedAt = nil
                return nil
            } catch {
                cache.cachedKey = nil
                cache.cachedModifiedAt = nil
                throw error
            }
        }
    }

    public func saveAPIKey(_ key: String) throws {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        try underlying.saveAPIKey(key)
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            cache.cachedKey = nil
            cache.cachedModifiedAt = nil
        } else {
            cache.cachedKey = trimmed
            if case let .present(modifiedAt) = underlying.itemPresence() {
                cache.cachedModifiedAt = modifiedAt
            } else {
                cache.cachedModifiedAt = nil
            }
        }
    }

    public func deleteAPIKey() throws {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        try underlying.deleteAPIKey()
        cache.cachedKey = nil
        cache.cachedModifiedAt = nil
    }
}
