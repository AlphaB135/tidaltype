import AVFoundation
import Foundation
import KeyPipeline
import LangEngine
import LayoutKit
import Testing
@testable import TidalTypeAppCore
import VoiceKit

@Suite("UserDictionaryImporter Tests")
struct UserDictionaryImporterTests {
    private func withTempDir(_ body: (URL, AppPaths) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-importer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths(
            appSupportDirectory: root.appendingPathComponent("TidalType", isDirectory: true)
        )
        try body(root, paths)
    }

    @Test("Imports folder containing user.en.txt and user.th.txt into UserDictionary and live TrieFilter without modifying source files")
    func importsFolderAndLeavesSourceReadOnly() throws {
        try withTempDir { root, paths in
            let sourceDir = root.appendingPathComponent("ImportSource", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
            let nestedDir = sourceDir.appendingPathComponent("Nested", isDirectory: true)
            try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)

            let enURL = sourceDir.appendingPathComponent("user.en.txt")
            let thURL = sourceDir.appendingPathComponent("user.th.txt")
            let ignoredMD = sourceDir.appendingPathComponent("notes.md")
            let nestedTxt = nestedDir.appendingPathComponent("ignored.txt")

            let enContent = "# comment\n\nKubernetes\nkubernetes\n  TidalType \n"
            let thContent = "# thai words\nไทดัลไทป์\nทดสอบคำ\n"
            try enContent.write(to: enURL, atomically: true, encoding: .utf8)
            try thContent.write(to: thURL, atomically: true, encoding: .utf8)
            try "ignoredword\n".write(to: ignoredMD, atomically: true, encoding: .utf8)
            try "nestedword\n".write(to: nestedTxt, atomically: true, encoding: .utf8)

            let enBefore = try Data(contentsOf: enURL)
            let thBefore = try Data(contentsOf: thURL)

            let enDict = try UserDictionary(fileURL: paths.englishUserDictURL)
            let thDict = try UserDictionary(fileURL: paths.thaiUserDictURL)
            let enFilter = TrieFilter(words: [])
            let thFilter = TrieFilter(words: [])

            let importer = UserDictionaryImporter()
            let report = try importer.importUserDictionaries(
                from: [sourceDir],
                englishDictionary: enDict,
                thaiDictionary: thDict,
                englishFilter: enFilter,
                thaiFilter: thFilter
            )

            #expect(report.filesProcessed == 2)
            #expect(report.englishAdded == 2)
            #expect(report.englishSkipped == 1)
            #expect(report.thaiAdded == 2)
            #expect(report.thaiSkipped == 0)
            #expect(report.totalAdded == 4)
            #expect(report.ignoredLines == 0)

            #expect(enDict.contains("kubernetes"))
            #expect(enDict.contains("tidaltype"))
            #expect(!enDict.contains("ignoredword"))
            #expect(!enDict.contains("nestedword"))
            #expect(thDict.contains("ไทดัลไทป์"))

            for scalar in "tidaltype".unicodeScalars {
                enFilter.appendScalar(scalar)
            }
            #expect(enFilter.isExactMatch)

            for scalar in "ไทดัลไทป์".unicodeScalars {
                thFilter.appendScalar(scalar)
            }
            #expect(thFilter.isExactMatch)

            #expect(try Data(contentsOf: enURL) == enBefore)
            #expect(try Data(contentsOf: thURL) == thBefore)
        }
    }

    @Test("Routes mixed-script neutral .txt files by script, ignores non-txt, and deduplicates overlapping selections")
    func routesMixedScriptAndDeduplicatesFiles() throws {
        try withTempDir { root, paths in
            let folder = root.appendingPathComponent("CustomLists", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            let mixedURL = folder.appendingPathComponent("custom-words.txt")
            let thNamedURL = folder.appendingPathComponent("extra_th.txt")
            let jsonURL = folder.appendingPathComponent("ignore.json")

            try "Alpha\nสวัสดี\n12345\n".write(to: mixedURL, atomically: true, encoding: .utf8)
            try "Swift\nคำใหม่\n2026\n".write(to: thNamedURL, atomically: true, encoding: .utf8)
            try #"{"word":"nope"}"#.write(to: jsonURL, atomically: true, encoding: .utf8)

            let enDict = try UserDictionary(fileURL: paths.englishUserDictURL)
            let thDict = try UserDictionary(fileURL: paths.thaiUserDictURL)

            let importer = UserDictionaryImporter()
            let report = try importer.importUserDictionaries(
                from: [folder, mixedURL, jsonURL],
                englishDictionary: enDict,
                thaiDictionary: thDict
            )

            #expect(report.filesProcessed == 2)
            #expect(report.englishAdded == 2)
            #expect(report.thaiAdded == 3)
            #expect(report.ignoredLines == 1)
            #expect(enDict.contains("alpha"))
            #expect(enDict.contains("swift"))
            #expect(!thDict.contains("swift"))
            #expect(thDict.contains("สวัสดี"))
            #expect(thDict.contains("คำใหม่"))
            #expect(thDict.contains("2026"))
        }
    }

    @Test("Handles missing paths and empty folders gracefully")
    func handlesMissingAndEmptyGracefully() throws {
        try withTempDir { root, paths in
            let missing = root.appendingPathComponent("does-not-exist.txt")
            let emptyDir = root.appendingPathComponent("EmptyDir", isDirectory: true)
            try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)

            let enDict = try UserDictionary(fileURL: paths.englishUserDictURL)
            let thDict = try UserDictionary(fileURL: paths.thaiUserDictURL)
            let importer = UserDictionaryImporter()

            let report = try importer.importUserDictionaries(
                from: [missing, emptyDir],
                englishDictionary: enDict,
                thaiDictionary: thDict
            )
            #expect(report.filesProcessed == 0)
            #expect(report.totalAdded == 0)
            #expect(report.summaryText == "No .txt word list files were found.")
        }
    }

    @Test("AppPaths never constructs proprietary main dictionary filenames")
    func appPathsUseUserDictionariesOnly() {
        let paths = AppPaths.live()
        #expect(paths.appSupportDirectory.lastPathComponent == "TidalType")
        #expect(paths.englishUserDictURL.lastPathComponent == "user.en.txt")
        #expect(paths.thaiUserDictURL.lastPathComponent == "user.th.txt")
        #expect(paths.perAppRulesURL.lastPathComponent == "per-app-rules.json")
    }

    @MainActor
    @Test("AppCoordinator.importUserDictionaries(from:) updates published lists, live TrieFilters, and statusMessage")
    func coordinatorImportUpdatesPublishedStateAndLiveFilters() throws {
        let suite = "com.tidaltype.tests.importer.coord.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        try withTempDir { root, paths in
            let coordinator = try AppCoordinator(
                paths: paths,
                settingsStore: AppSettingsStore(defaults: defaults),
                keychainStore: ImporterTestKeychain(),
                launchAtLoginController: ImporterTestLaunchController(),
                permissionChecker: ImporterTestPermissionChecker(),
                sleepObserver: ImporterTestSleepObserver(),
                notificationController: ImporterTestNotificationPoster(),
                inputSourceController: ImporterTestInputController(),
                perAppRuleStore: try PerAppRuleStore(storageURL: paths.perAppRulesURL),
                hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
                injector: ImporterTestTextInjector(),
                trustChecker: ImporterTestTrustChecker(),
                secureInputChecker: ImporterTestSecureChecker(),
                voiceCoordinator: VoiceTypingCoordinator(),
                thaiWords: ["สวัสดี"],
                englishWords: ["hello"],
                prefixWhitelist: ["pre"]
            )
            defer { coordinator.stop() }

            #expect(coordinator.importUserDictionaries(from: []) == nil)

            let fileURL = root.appendingPathComponent("team-glossary.txt")
            try "Codex\nไทดัล\n".write(to: fileURL, atomically: true, encoding: .utf8)

            let report = try #require(coordinator.importUserDictionaries(from: [fileURL]))
            #expect(report.filesProcessed == 1)
            #expect(report.englishAdded == 1)
            #expect(report.thaiAdded == 1)
            #expect(coordinator.englishUserWords.contains("codex"))
            #expect(coordinator.thaiUserWords.contains("ไทดัล"))
            #expect(coordinator.statusMessage == report.summaryText)

            let enFilter = coordinator.pipelineController.wordBuffer.englishFilter
            for scalar in "codex".unicodeScalars {
                enFilter.appendScalar(scalar)
            }
            #expect(enFilter.isExactMatch)

            let thFilter = coordinator.pipelineController.wordBuffer.thaiFilter
            for scalar in "ไทดัล".unicodeScalars {
                thFilter.appendScalar(scalar)
            }
            #expect(thFilter.isExactMatch)
        }
    }

    @MainActor
    @Test("Audit #13: Bulk import batch-persists cleanly, runs asynchronously off MainActor, and syncs published lists on partial error")
    func bulkBatchImportAsyncAndPartialErrorDeferSync() async throws {
        let suite = "com.tidaltype.tests.importer.audit13.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidaltype-importer-audit13-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths(
            appSupportDirectory: root.appendingPathComponent("TidalType", isDirectory: true)
        )

        // 1. Bulk async import of 600 words updates disk, TrieFilter, published word lists, and customVocabularyCount
        let coordinator = try AppCoordinator(
            paths: paths,
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: ImporterTestKeychain(),
            launchAtLoginController: ImporterTestLaunchController(),
            permissionChecker: ImporterTestPermissionChecker(),
            sleepObserver: ImporterTestSleepObserver(),
            notificationController: ImporterTestNotificationPoster(),
            inputSourceController: ImporterTestInputController(),
            perAppRuleStore: try PerAppRuleStore(storageURL: paths.perAppRulesURL),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            injector: ImporterTestTextInjector(),
            trustChecker: ImporterTestTrustChecker(),
            secureInputChecker: ImporterTestSecureChecker(),
            voiceCoordinator: VoiceTypingCoordinator(),
            thaiWords: ["สวัสดี"],
            englishWords: ["hello"],
            prefixWhitelist: ["pre"]
        )
        defer { coordinator.stop() }

        let bulkFile = root.appendingPathComponent("bulk.en.txt")
        let bulkLines = (0..<600).map { "batchword\($0)" }.joined(separator: "\n") + "\n"
        try bulkLines.write(to: bulkFile, atomically: true, encoding: .utf8)

        let asyncReport = try #require(await coordinator.importUserDictionariesAsync(from: [bulkFile]))
        #expect(asyncReport.englishAdded == 600)
        #expect(coordinator.englishUserWords.count == 600)
        #expect(coordinator.customVocabularyCount == 600)
        let persisted = try UserDictionary(fileURL: paths.englishUserDictURL)
        #expect(persisted.count == 600)

        // 2. If a later file fails to read (invalid UTF-8), pre-read aborts cleanly without half-mutating or desyncing UI
        let validFile = root.appendingPathComponent("01_valid.en.txt")
        try "neverpersisted\n".write(to: validFile, atomically: true, encoding: .utf8)
        let corruptFile = root.appendingPathComponent("02_corrupt.en.txt")
        try Data([0xFF, 0xFE, 0x80, 0x81]).write(to: corruptFile)

        let failedReport = coordinator.importUserDictionaries(from: [validFile, corruptFile])
        #expect(failedReport == nil)
        #expect(!coordinator.englishUserDictionary.contains("neverpersisted"))
        #expect(coordinator.englishUserWords == coordinator.englishUserDictionary.allWords())

        // 3. Even if Thai dictionary persistence fails AFTER English batch succeeds, defer keeps published lists synced
        let badThaiURL = root.appendingPathComponent("blocked-parent/user.th.txt")
        try "blocker".write(to: root.appendingPathComponent("blocked-parent"), atomically: true, encoding: .utf8)
        let failingThaiCoordinator = try AppCoordinator(
            paths: paths,
            settingsStore: AppSettingsStore(defaults: defaults),
            keychainStore: ImporterTestKeychain(),
            launchAtLoginController: ImporterTestLaunchController(),
            permissionChecker: ImporterTestPermissionChecker(),
            sleepObserver: ImporterTestSleepObserver(),
            notificationController: ImporterTestNotificationPoster(),
            inputSourceController: ImporterTestInputController(),
            perAppRuleStore: try PerAppRuleStore(storageURL: paths.perAppRulesURL),
            hotkeyRegistry: HotkeyRegistry(carbonBackend: nil),
            injector: ImporterTestTextInjector(),
            trustChecker: ImporterTestTrustChecker(),
            secureInputChecker: ImporterTestSecureChecker(),
            thaiUserDictionary: try UserDictionary(fileURL: badThaiURL),
            englishUserDictionary: try UserDictionary(fileURL: root.appendingPathComponent("partial.en.txt")),
            voiceCoordinator: VoiceTypingCoordinator(),
            thaiWords: ["สวัสดี"],
            englishWords: ["hello"],
            prefixWhitelist: ["pre"]
        )
        defer { failingThaiCoordinator.stop() }

        let mixedFile = root.appendingPathComponent("mixed.txt")
        try "partialok\nคำล้มเหลว\n".write(to: mixedFile, atomically: true, encoding: .utf8)

        let partialResult = failingThaiCoordinator.importUserDictionaries(from: [mixedFile])
        #expect(partialResult == nil)
        #expect(failingThaiCoordinator.englishUserDictionary.contains("partialok"))
        #expect(failingThaiCoordinator.englishUserWords.contains("partialok"))
        #expect(failingThaiCoordinator.englishUserWords == failingThaiCoordinator.englishUserDictionary.allWords())
        #expect(failingThaiCoordinator.thaiUserWords == failingThaiCoordinator.thaiUserDictionary.allWords())
        #expect(failingThaiCoordinator.customVocabularyCount == 1)
    }
}

private struct ImporterTestSleepObserver: WorkspaceSleepObserving {
    func startObserving(onWillSleep: @escaping @Sendable () -> Void, onDidWake: @escaping @Sendable () -> Void) {}
    func stopObserving() {}
}

private struct ImporterTestLaunchController: LaunchAtLoginControlling {
    var status: LaunchAtLoginStatus { .notRegistered }
    func setEnabled(_ enabled: Bool) throws {}
}

private struct ImporterTestPermissionChecker: PermissionChecking {
    func isAccessibilityTrusted(prompt: Bool) -> Bool { true }
    func microphoneAuthorizationStatus() -> AVAuthorizationStatus { .authorized }
    func requestMicrophoneAccess() async -> Bool { true }
    func openAccessibilitySettings() {}
    func openMicrophoneSettings() {}
    func openKeyboardInputSourcesSettings() {}
    func openLoginItemsSettings() {}
}

private struct ImporterTestNotificationPoster: UserNotificationPosting {
    func configure(onUndoRequested: @escaping @Sendable () -> Void) {}
    func requestAuthorizationIfNeeded() {}
    func postCorrectionNotification(original: String, replacement: String, targetLanguage: Language) {}
}

private struct ImporterTestInputController: InputSourceControlling {
    func currentLanguage() -> Language? { .english }
    func selectLanguage(_ language: Language) throws {}
    func installedRequiredLanguages() -> (thai: Bool, english: Bool) { (true, true) }
}

private struct ImporterTestTextInjector: TextInjecting {
    func replaceWord(backspaceCount: Int, text: String) throws {}
    func typeDiff(backspaceCount: Int, appendText: String) throws {}
    func pasteText(_ text: String) throws {}
}

private struct ImporterTestTrustChecker: AccessibilityTrustChecking {
    func isProcessTrusted(prompt: Bool) -> Bool { false }
}

private struct ImporterTestSecureChecker: SecureInputChecking {
    func isSecureInputActive() -> Bool { false }
}

private final class ImporterTestKeychain: KeychainStoring, @unchecked Sendable {
    func hasAPIKey() -> Bool { false }
    func readAPIKey() throws -> String? { nil }
    func saveAPIKey(_ key: String) throws {}
    func deleteAPIKey() throws {}
}
