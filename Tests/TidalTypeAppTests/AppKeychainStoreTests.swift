import Foundation
import Testing
@testable import TidalTypeAppCore
import VoiceKit

@Suite("AppKeychainStore Tests")
struct AppKeychainStoreTests {
    @Test("Default service and account match VoiceKit Keychain contract")
    func defaultsMatchContract() {
        let store = AppKeychainStore()
        #expect(store.service == "tidaltype.gemini-api-key")
        #expect(store.account == "mac")
    }

    @Test("Isolated Keychain CRUD, trimming, overwrite, and idempotent delete")
    func isolatedKeychainCRUD() throws {
        let store = AppKeychainStore(
            service: "com.tidaltype.tests.keychain.\(UUID().uuidString)",
            account: "unit-test"
        )
        defer { try? store.deleteAPIKey() }

        #expect(store.hasAPIKey() == false)
        #expect(try store.readAPIKey() == nil)
        try store.deleteAPIKey()

        try store.saveAPIKey("  DUMMY_TEST_KEY_1  \n")
        #expect(store.hasAPIKey() == true)
        #expect(try store.readAPIKey() == "DUMMY_TEST_KEY_1")

        try store.saveAPIKey("DUMMY_TEST_KEY_2")
        #expect(store.hasAPIKey() == true)
        #expect(try store.readAPIKey() == "DUMMY_TEST_KEY_2")

        try store.saveAPIKey("   \n\t ")
        #expect(store.hasAPIKey() == false)
        #expect(try store.readAPIKey() == nil)

        try store.saveAPIKey("DUMMY_TEST_KEY_3")
        #expect(store.hasAPIKey() == true)
        #expect(try store.readAPIKey() == "DUMMY_TEST_KEY_3")

        try store.deleteAPIKey()
        #expect(store.hasAPIKey() == false)
        #expect(try store.readAPIKey() == nil)
        try store.deleteAPIKey()
        #expect(try store.readAPIKey() == nil)
    }

    @Test("Concurrent Keychain save, delete, and read operations succeed without -25300 or stall")
    func concurrentKeychainSaveDeleteRead() async throws {
        let store = AppKeychainStore(
            service: "com.tidaltype.tests.keychain.concurrent.\(UUID().uuidString)",
            account: "concurrent-test"
        )
        defer { try? store.deleteAPIKey() }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for iteration in 0..<10 {
                        switch (worker + iteration) % 3 {
                        case 0:
                            try store.saveAPIKey("DUMMY_CONCURRENT_\(worker)_\(iteration)")
                        case 1:
                            try store.deleteAPIKey()
                        default:
                            _ = try store.readAPIKey()
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        try store.saveAPIKey("DUMMY_FINAL_CHECK")
        #expect(try store.readAPIKey() == "DUMMY_FINAL_CHECK")
    }

    @Test("External Keychain deletion invalidates AppKeychainStore hasAPIKey and readAPIKey cache")
    func externalDeletionInvalidatesCache() throws {
        let service = "com.tidaltype.tests.keychain.external.\(UUID().uuidString)"
        let account = "unit-test"
        let appStore = AppKeychainStore(service: service, account: account)
        let externalStore = KeychainStore(service: service, account: account)
        defer { try? externalStore.deleteAPIKey() }

        try appStore.saveAPIKey("DUMMY_CACHED_KEY")
        #expect(appStore.hasAPIKey() == true)
        #expect(try appStore.readAPIKey() == "DUMMY_CACHED_KEY")

        // Delete directly via underlying KeychainStore (simulating external Keychain Access deletion)
        try externalStore.deleteAPIKey()
        #expect(appStore.hasAPIKey() == false)
        #expect(try appStore.readAPIKey() == nil)
    }

    @Test("Audit #3: AppKeychainStore preserves in-memory cache on .present(modifiedAt: nil) and .unavailable without interactive read")
    func preservesCacheOnLockedOrUnavailableKeychainAndInvalidatesOnExternalModify() throws {
        final class FakeKeychainBacking: AppKeychainBacking, @unchecked Sendable {
            private let lock = NSLock()
            let service = "com.tidaltype.tests.fake"
            let account = "unit"
            var presence: KeychainItemPresence = .missing
            var storedKey: String?
            var readError: (any Error)?
            var readCount = 0

            func itemPresence() -> KeychainItemPresence {
                lock.withLock { presence }
            }

            func readAPIKey() throws -> String? {
                try lock.withLock {
                    readCount += 1
                    if let readError {
                        throw readError
                    }
                    return storedKey
                }
            }

            func saveAPIKey(_ key: String) throws {
                lock.withLock {
                    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    storedKey = trimmed.isEmpty ? nil : trimmed
                }
            }

            func deleteAPIKey() throws {
                lock.withLock {
                    storedKey = nil
                    presence = .missing
                }
            }
        }

        let backing = FakeKeychainBacking()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_060)
        backing.presence = .present(modifiedAt: t1)

        let store = AppKeychainStore(underlying: backing)
        try store.saveAPIKey("DUMMY_CACHED_SECRET")
        #expect(try store.readAPIKey() == "DUMMY_CACHED_SECRET")
        #expect(backing.readCount == 0)

        // Locked keychain -> itemPresence() returns .present(modifiedAt: nil)
        backing.presence = .present(modifiedAt: nil)
        backing.readError = KeychainError.unexpectedStatus(errSecInteractionNotAllowed)
        #expect(store.hasAPIKey() == true)
        #expect(try store.readAPIKey() == "DUMMY_CACHED_SECRET")
        #expect(backing.readCount == 0)

        // Transient Keychain error -> .unavailable
        backing.presence = .unavailable(errSecAuthFailed)
        #expect(store.hasAPIKey() == true)
        #expect(try store.readAPIKey() == "DUMMY_CACHED_SECRET")
        #expect(backing.readCount == 0)

        // External modification (non-nil modifiedAt != cachedMod) invalidates and re-reads
        backing.readError = nil
        backing.storedKey = "DUMMY_UPDATED_SECRET"
        backing.presence = .present(modifiedAt: t2)
        #expect(try store.readAPIKey() == "DUMMY_UPDATED_SECRET")
        #expect(backing.readCount == 1)

        // Subsequent locked read uses newly cached key without interactive read
        backing.presence = .present(modifiedAt: nil)
        backing.readError = KeychainError.unexpectedStatus(errSecInteractionNotAllowed)
        #expect(try store.readAPIKey() == "DUMMY_UPDATED_SECRET")
        #expect(backing.readCount == 1)

        // External deletion (.missing) invalidates cache
        backing.presence = .missing
        #expect(store.hasAPIKey() == false)
        #expect(try store.readAPIKey() == nil)
    }

    @Test("Audit #3: hasAPIKey() returns immediately without blocking while an interactive readAPIKey() is in flight")
    func hasAPIKeyDoesNotBlockDuringSlowInteractiveRead() async throws {
        final class BlockingKeychainBacking: AppKeychainBacking, @unchecked Sendable {
            let service = "com.tidaltype.tests.blocking"
            let account = "unit"
            private let started = DispatchSemaphore(value: 0)
            private let release = DispatchSemaphore(value: 0)
            private let presenceLock = NSLock()

            func itemPresence() -> KeychainItemPresence {
                // Mirror KeychainStore.operationLock contention if itemPresence were called during readAPIKey.
                presenceLock.lock()
                defer { presenceLock.unlock() }
                return .present(modifiedAt: nil)
            }

            func readAPIKey() throws -> String? {
                presenceLock.lock()
                defer { presenceLock.unlock() }
                started.signal()
                release.wait()
                return "DUMMY_UNLOCKED_KEY"
            }

            func waitUntilReadStarted() {
                _ = started.wait(timeout: .now() + 2)
            }

            func allowReadToComplete() {
                release.signal()
            }

            func saveAPIKey(_ key: String) throws { _ = key }
            func deleteAPIKey() throws {}
        }

        let backing = BlockingKeychainBacking()
        let store = AppKeychainStore(underlying: backing)

        let readTask = Task.detached(priority: .userInitiated) {
            try store.readAPIKey()
        }
        backing.waitUntilReadStarted()

        // Must NOT deadlock or block waiting for presenceLock held by readAPIKey().
        let start = ContinuousClock.now
        let hasKey = store.hasAPIKey()
        let elapsed = ContinuousClock.now - start
        #expect(hasKey == true)
        #expect(elapsed < .milliseconds(250))

        backing.allowReadToComplete()
        let fetched = try await readTask.value
        #expect(fetched == "DUMMY_UNLOCKED_KEY")
    }
}
