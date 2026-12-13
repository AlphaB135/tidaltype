import Foundation
import VoiceKit

internal protocol AppKeychainBacking: Sendable {
    var service: String { get }
    var account: String { get }
    func itemPresence() -> KeychainItemPresence
    func readAPIKey() throws -> String?
    func saveAPIKey(_ key: String) throws
    func deleteAPIKey() throws
}

extension KeychainStore: AppKeychainBacking {}

public struct AppKeychainStore: KeychainStoring {
    private final class CacheBox: @unchecked Sendable {
        let lock = NSLock()
        let mutationLock = NSLock()
        var cachedKey: String?
        var cachedModifiedAt: Date?
        var lastKnownPresent = false
        var generation: UInt64 = 0
        var activeInteractiveReads = 0
    }

    private let underlying: any AppKeychainBacking
    private let cache = CacheBox()

    public var service: String { underlying.service }
    public var account: String { underlying.account }

    public init(
        service: String = KeychainStore.defaultService,
        account: String = KeychainStore.defaultAccount
    ) {
        self.underlying = KeychainStore(service: service, account: account)
    }

    internal init(underlying: any AppKeychainBacking) {
        self.underlying = underlying
    }

    public func hasAPIKey() -> Bool {
        let snapshot: (fastResult: Bool?, generation: UInt64) = cache.lock.withLock {
            if cache.activeInteractiveReads > 0 {
                return ((cache.cachedKey != nil) || cache.lastKnownPresent, cache.generation)
            }
            return (nil, cache.generation)
        }
        if let fastResult = snapshot.fastResult {
            return fastResult
        }

        let presence = underlying.itemPresence()
        return cache.lock.withLock {
            guard cache.generation == snapshot.generation else {
                return (cache.cachedKey != nil) || cache.lastKnownPresent
            }
            switch presence {
            case .missing:
                cache.cachedKey = nil
                cache.cachedModifiedAt = nil
                cache.lastKnownPresent = false
                return false
            case let .present(modifiedAt):
                if let modifiedAt, let cachedMod = cache.cachedModifiedAt, modifiedAt != cachedMod {
                    cache.cachedKey = nil
                    cache.cachedModifiedAt = nil
                }
                cache.lastKnownPresent = true
                return true
            case .unavailable:
                return cache.cachedKey != nil
            }
        }
    }

    public func readAPIKey() throws -> String? {
        let prePresenceGen = cache.lock.withLock { cache.generation }
        let presence = underlying.itemPresence()

        enum Decision {
            case returnValue(String?)
            case fetch(startGeneration: UInt64, presentModifiedAt: Date?, invalidatedExternalChange: Bool)
        }

        let decision: Decision = cache.lock.withLock {
            if cache.generation != prePresenceGen {
                if let cached = cache.cachedKey {
                    return .returnValue(cached)
                }
                if !cache.lastKnownPresent {
                    return .returnValue(nil)
                }
                cache.activeInteractiveReads += 1
                return .fetch(
                    startGeneration: cache.generation,
                    presentModifiedAt: nil,
                    invalidatedExternalChange: false
                )
            }
            switch presence {
            case .missing:
                cache.cachedKey = nil
                cache.cachedModifiedAt = nil
                cache.lastKnownPresent = false
                return .returnValue(nil)
            case let .present(modifiedAt):
                cache.lastKnownPresent = true
                if let cached = cache.cachedKey {
                    if let modifiedAt, let cachedMod = cache.cachedModifiedAt {
                        if modifiedAt == cachedMod {
                            return .returnValue(cached)
                        }
                        cache.activeInteractiveReads += 1
                        return .fetch(
                            startGeneration: cache.generation,
                            presentModifiedAt: modifiedAt,
                            invalidatedExternalChange: true
                        )
                    } else {
                        if let modifiedAt {
                            cache.cachedModifiedAt = modifiedAt
                        }
                        return .returnValue(cached)
                    }
                }
                cache.activeInteractiveReads += 1
                return .fetch(
                    startGeneration: cache.generation,
                    presentModifiedAt: modifiedAt,
                    invalidatedExternalChange: false
                )
            case .unavailable:
                if let cached = cache.cachedKey {
                    return .returnValue(cached)
                }
                cache.activeInteractiveReads += 1
                return .fetch(
                    startGeneration: cache.generation,
                    presentModifiedAt: nil,
                    invalidatedExternalChange: false
                )
            }
        }

        switch decision {
        case let .returnValue(value):
            return value
        case let .fetch(startGeneration, presentModifiedAt, invalidatedExternalChange):
            defer {
                cache.lock.withLock {
                    cache.activeInteractiveReads = max(0, cache.activeInteractiveReads - 1)
                }
            }

            do {
                let fetched = try underlying.readAPIKey()
                if let fetched, !fetched.isEmpty {
                    let resolvedModifiedAt: Date?
                    if let presentModifiedAt {
                        resolvedModifiedAt = presentModifiedAt
                    } else if case let .present(refreshedMod) = underlying.itemPresence() {
                        resolvedModifiedAt = refreshedMod
                    } else {
                        resolvedModifiedAt = nil
                    }
                    cache.lock.withLock {
                        if cache.generation == startGeneration {
                            cache.cachedKey = fetched
                            cache.cachedModifiedAt = resolvedModifiedAt
                            cache.lastKnownPresent = true
                        }
                    }
                    return fetched
                }
                cache.lock.withLock {
                    if cache.generation == startGeneration {
                        cache.cachedKey = nil
                        cache.cachedModifiedAt = nil
                        cache.lastKnownPresent = false
                    }
                }
                return nil
            } catch {
                cache.lock.withLock {
                    if cache.generation == startGeneration && invalidatedExternalChange {
                        cache.cachedKey = nil
                        cache.cachedModifiedAt = nil
                    }
                }
                throw error
            }
        }
    }

    public func saveAPIKey(_ key: String) throws {
        cache.mutationLock.lock()
        defer { cache.mutationLock.unlock() }

        cache.lock.withLock {
            cache.generation &+= 1
        }
        try underlying.saveAPIKey(key)
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            cache.lock.withLock {
                cache.generation &+= 1
                cache.cachedKey = nil
                cache.cachedModifiedAt = nil
                cache.lastKnownPresent = false
            }
        } else {
            let refreshedMod: Date?
            if case let .present(modifiedAt) = underlying.itemPresence() {
                refreshedMod = modifiedAt
            } else {
                refreshedMod = nil
            }
            cache.lock.withLock {
                cache.generation &+= 1
                cache.cachedKey = trimmed
                cache.cachedModifiedAt = refreshedMod
                cache.lastKnownPresent = true
            }
        }
    }

    public func deleteAPIKey() throws {
        cache.mutationLock.lock()
        defer { cache.mutationLock.unlock() }

        cache.lock.withLock {
            cache.generation &+= 1
        }
        try underlying.deleteAPIKey()
        cache.lock.withLock {
            cache.generation &+= 1
            cache.cachedKey = nil
            cache.cachedModifiedAt = nil
            cache.lastKnownPresent = false
        }
    }
}
