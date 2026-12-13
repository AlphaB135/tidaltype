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
}
