import Foundation
import LangEngine
import Testing
import VoiceKit

@Suite("Tier 2 — F22..F26 TidalTypeApp, Packaging & Clean-Room Hygiene")
struct Tier2AppAndHygieneTests {
    private static let disallowedThirdPartyFiles: Set<String> = [
        "eng.txt",
        "thai.txt",
    ]

    // MARK: - F22: Menu Bar UI, Onboarding & Settings (5 tests)

    @Test("F22/T2: Packaged Info.plist omits main nib/storyboard and sets accessory bundle metadata", .tags(.m0, .tier2))
    func f22_t2_m0_infoPlistOmitsMainNibAndSetsAccessoryBundleMetadata() throws {
        let data = try Data(contentsOf: TestRepoPaths.appInfoPlistURL)
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dict = try #require(raw as? [String: Any])
        #expect((dict["LSUIElement"] as? Bool) == true)
        #expect((dict["CFBundlePackageType"] as? String) == "APPL")
        #expect((dict["LSApplicationCategoryType"] as? String) == "public.app-category.utilities")
        #expect(dict["NSMainNibFile"] == nil)
        #expect(dict["UIMainStoryboardFile"] == nil)
    }

    @Test("F22/T2: Packaged executable matches CFBundleExecutable and targets arm64", .tags(.m0, .tier2))
    func f22_t2_m0_packagedExecutableMatchesPlistAndTargetsArm64() throws {
        let data = try Data(contentsOf: TestRepoPaths.appInfoPlistURL)
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dict = try #require(raw as? [String: Any])
        let exeName = try #require(dict["CFBundleExecutable"] as? String)
        let exeURL = TestRepoPaths.appBundleURL.appendingPathComponent("Contents/MacOS/\(exeName)")

        #expect(FileManager.default.isExecutableFile(atPath: exeURL.path))
        let lipo = try ProcessProbe.run(executable: "/usr/bin/lipo", arguments: ["-archs", exeURL.path])
        #expect(lipo.status == 0)
        #expect(lipo.stdout.contains("arm64"))
    }

    @Test("F22/T2: TidalTypeApp binary includes both Accessibility and Microphone onboarding checks", .tags(.m3, .tier2))
    func f22_t2_appBinaryContainsAccessibilityAndMicOnboardingChecks() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("AXIsProcessTrusted") })
        #expect(symbols.contains { $0.contains("AVCaptureDevice") })
    }

    @Test("F22/T2: TidalTypeApp module implements SwiftUI Settings UI for thresholds, hotkeys, and rules", .tags(.m3, .tier2))
    func f22_t2_appBinaryContainsSettingsUIForThresholdsHotkeysAndRules() throws {
        let out = try ProcessProbe.run(executable: "/usr/bin/nm", arguments: [TestRepoPaths.appBinaryURL.path])
        #expect(out.status == 0)
        let appLines = out.stdout
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { $0.contains("12TidalTypeApp") }
        let hasSwiftUI = out.stdout.contains("NSHostingController")
            || out.stdout.contains("NSHostingView")
            || out.stdout.contains("7SwiftUI4View")
            || out.stdout.contains("7SwiftUI8Settings")
        let hasSettingsSymbols = appLines.contains { line in
            let lower = line.lowercased()
            return lower.contains("settings") || lower.contains("threshold") || lower.contains("hotkey") || lower.contains("rule")
        }
        #expect(hasSwiftUI && hasSettingsSymbols)
    }

    @Test("F22/T2: TidalTypeApp module implements Voice settings controls without AI-slop copy", .tags(.m3, .tier2))
    func f22_t2_appBinaryContainsVoiceSettingsControlsWithoutSlop() throws {
        let out = try ProcessProbe.run(executable: "/usr/bin/nm", arguments: [TestRepoPaths.appBinaryURL.path])
        #expect(out.status == 0)
        let appLines = out.stdout
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { $0.contains("12TidalTypeApp") }
        let hasSwiftUI = out.stdout.contains("NSHostingController")
            || out.stdout.contains("NSHostingView")
            || out.stdout.contains("7SwiftUI4View")
        let hasVoiceUI = appLines.contains { line in
            let lower = line.lowercased()
            return lower.contains("voice") || lower.contains("pushtotalk") || lower.contains("keychain")
        }
        #expect(hasSwiftUI && hasVoiceUI)

        let forbiddenWords = ["Elevate", "Seamless", "Unlock", "Explore", "ครบวงจร", "一站式"]
        let fm = FileManager.default
        let appSource = TestRepoPaths.sourcesDir.appendingPathComponent("TidalTypeApp", isDirectory: true)
        var isAppSourceDir = ObjCBool(false)
        #expect(fm.fileExists(atPath: appSource.path, isDirectory: &isAppSourceDir) && isAppSourceDir.boolValue, "Missing directory \(appSource.path)")
        let enumerator = try #require(
            fm.enumerator(at: appSource, includingPropertiesForKeys: [.isRegularFileKey])
        )
        var auditedFileCount = 0
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent == ".DS_Store" { continue }
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            auditedFileCount += 1
            for word in forbiddenWords {
                #expect(!content.localizedCaseInsensitiveContains(word), "Found AI-slop '\(word)' in \(fileURL.path)")
            }
        }
        #expect(auditedFileCount > 0)
        let embedded = try ProcessProbe.embeddedStrings(inBinaryAt: TestRepoPaths.appBinaryURL)
        for word in ["ครบวงจร", "一站式"] {
            #expect(!embedded.contains(word))
        }
    }

    // MARK: - F23: Launch at Login & Sleep/Wake Recovery (5 tests)

    @Test("F23/T2: Bundle identifier is valid reverse-DNS and binary avoids deprecated LSSharedFileList", .tags(.m0, .tier2))
    func f23_t2_m0_bundleIDValidAndNoDeprecatedLSSharedFileList() throws {
        let data = try Data(contentsOf: TestRepoPaths.appInfoPlistURL)
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dict = try #require(raw as? [String: Any])
        let bundleID = try #require(dict["CFBundleIdentifier"] as? String)
        #expect(bundleID == "com.tidaltype.app")
        #expect(bundleID.split(separator: ".").count >= 3)

        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(!symbols.contains { $0.contains("LSSharedFileList") })
    }

    @Test("F23/T2: Entitlements enable audio-input without App Sandbox blocking CGEventTap", .tags(.m0, .tier2))
    func f23_t2_m0_entitlementsHasNoAppSandboxBlockingEventTap() throws {
        let data = try Data(contentsOf: TestRepoPaths.entitlementsURL)
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dict = try #require(raw as? [String: Any])
        #expect((dict["com.apple.security.device.audio-input"] as? Bool) == true)
        #expect((dict["com.apple.security.app-sandbox"] as? Bool) != true)
    }

    @Test("F23/T2: TidalTypeApp and KeyPipeline link CGEventTapEnable for tap timeout recovery", .tags(.m2, .m3, .tier2))
    func f23_t2_appBinaryHandlesTapDisabledByTimeoutAndUserInput() throws {
        let appSymbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)
        #expect(appSymbols.contains { $0.contains("CGEventTapEnable") })
        #expect(keySymbols.contains { $0.contains("CGEventTapEnable") })
    }

    @Test("F23/T2: TidalTypeApp binary observes both will-sleep and did-wake workspace notifications", .tags(.m3, .tier2))
    func f23_t2_appBinaryObservesBothWillSleepAndDidWakeNotifications() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("NSWorkspaceWillSleepNotification") })
        #expect(symbols.contains { $0.contains("NSWorkspaceDidWakeNotification") })
    }

    @Test("F23/T2: TidalTypeApp binary uses SMAppService mainApp registration and status APIs", .tags(.m3, .tier2))
    func f23_t2_appBinaryUsesSMAppServiceMainAppStatusAndRegistration() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        let strings = try ProcessProbe.embeddedStrings(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("SMAppService") })
        #expect(strings.contains("mainApp") || symbols.contains { $0.contains("register") })
    }

    // MARK: - F24: User Dictionary Importer (5 tests)

    @Test("F24/T2: WordlistLoader throws on missing file and directory URLs", .tags(.m0, .tier2))
    func f24_t2_m0_wordlistLoaderRejectsMissingFileAndDirectoryURL() throws {
        try TempWorkspace.withDirectory(prefix: "tidaltype-f24-missing") { workspace in
            let missing = workspace.directoryURL.appendingPathComponent("missing.txt")
            #expect(throws: (any Error).self) {
                _ = try WordlistLoader.loadLines(from: missing)
            }
            #expect(throws: (any Error).self) {
                _ = try WordlistLoader.loadLines(from: workspace.directoryURL)
            }
        }
    }

    @Test("F24/T2: WordlistLoader handles empty, whitespace, and CRLF files and UserDictionary deduplicates", .tags(.m0, .tier2))
    func f24_t2_m0_wordlistLoaderHandlesEmptyWhitespaceCRLFAndUserDictDedup() throws {
        try TempWorkspace.withDirectory(prefix: "tidaltype-f24-crlf") { workspace in
            let emptyURL = try workspace.writeFile(relativePath: "empty.txt", content: "")
            #expect(try WordlistLoader.loadLines(from: emptyURL).isEmpty)

            let commentOnlyURL = try workspace.writeFile(relativePath: "comments.txt", content: "# one\n   \r\n# two\r\n")
            #expect(try WordlistLoader.loadLines(from: commentOnlyURL).isEmpty)

            let crlfURL = try workspace.writeFile(
                relativePath: "user.en.txt",
                content: "Alpha\r\nalpha\r\n  BETA \r\n"
            )
            let lines = try WordlistLoader.loadLines(from: crlfURL)
            #expect(lines == ["Alpha", "alpha", "BETA"])

            let dict = try UserDictionary(fileURL: crlfURL)
            #expect(dict.allWords() == ["alpha", "beta"])
        }
    }

    @Test("F24/T2: UserDictionary handles missing backing file, empty learns, and zero limits", .tags(.m0, .tier2))
    func f24_t2_m0_userDictionaryHandlesMissingFileEmptyLearnsAndZeroLimits() throws {
        try TempWorkspace.withDirectory(prefix: "tidaltype-f24-dict") { workspace in
            let missingFile = workspace.directoryURL.appendingPathComponent("nonexistent.txt")
            let dict = try UserDictionary(fileURL: missingFile)
            #expect(dict.count == 0)
            #expect(try !dict.learnWord(""))
            #expect(try !dict.learnWord("  \n"))
            #expect(try !dict.unlearnLastWord())
            #expect(dict.allWords(limit: 0).isEmpty)
            #expect(dict.allWords(limit: -1).isEmpty)
        }
    }

    @Test("F24/T2: App or LangEngine embeds user.{en,th}.txt word-list importer support", .tags(.m3, .tier2))
    func f24_t2_importerHandlesMissingSourceGracefully() throws {
        let appStrings = try ProcessProbe.embeddedStrings(inBinaryAt: TestRepoPaths.appBinaryURL)
        let langObj = try #require(TestRepoPaths.objectFileURL(named: "LangEngine"))
        let langStrings = try ProcessProbe.embeddedStrings(inBinaryAt: langObj)
        let combined = appStrings + "\n" + langStrings
        #expect(combined.contains("UserDictionaryImporter"))
        #expect(combined.contains("user.en.txt") && combined.contains("user.th.txt"))
    }

    @Test("F24/T2: User dictionary importer never references proprietary eng.txt or thai.txt", .tags(.m3, .tier2))
    func f24_t2_importerNeverReferencesProprietaryEngOrThaiTxtFilenames() throws {
        let appStrings = try ProcessProbe.embeddedStrings(inBinaryAt: TestRepoPaths.appBinaryURL)
        let langObj = try #require(TestRepoPaths.objectFileURL(named: "LangEngine"))
        let langStrings = try ProcessProbe.embeddedStrings(inBinaryAt: langObj)
        let combined = appStrings + "\n" + langStrings
        #expect(combined.contains("user.en.txt") || combined.contains("user.th.txt"))
        #expect(!combined.contains("eng.txt"))
        #expect(!combined.contains("thai.txt"))
    }

    // MARK: - F25: Keychain API Key Storage & SwiftPM .app Packaging (5 tests)

    @Test("F25/T2: KeychainStore defaults and InMemoryKeychainStore handle whitespace, overwrite, and idempotent delete", .tags(.m0, .tier2))
    func f25_t2_m0_inMemoryKeychainWhitespaceAndOverwriteDeleteIdempotence() throws {
        #expect(KeychainStore.defaultService == "tidaltype.gemini-api-key")
        #expect(KeychainStore.defaultAccount == "mac")
        let defaultStore = KeychainStore()
        #expect(defaultStore.service == KeychainStore.defaultService)
        #expect(defaultStore.account == KeychainStore.defaultAccount)

        let isolatedProbe = KeychainStore(
            service: "com.tidaltype.e2e.nonexistent.\(UUID().uuidString)",
            account: "probe"
        )
        let inMemoryStore = InMemoryKeychainStore(initialValue: "   \n\t ")
        let stores: [any KeychainStoring] = [isolatedProbe, inMemoryStore]
        for s in stores {
            #expect(try s.readAPIKey() == nil)
            try s.deleteAPIKey()
            #expect(try s.readAPIKey() == nil)
        }

        try inMemoryStore.saveAPIKey("  DUMMY_KEY_ONE  ")
        #expect(try inMemoryStore.readAPIKey() == "DUMMY_KEY_ONE")

        try inMemoryStore.saveAPIKey("DUMMY_KEY_TWO")
        #expect(try inMemoryStore.readAPIKey() == "DUMMY_KEY_TWO")

        try inMemoryStore.deleteAPIKey()
        try inMemoryStore.deleteAPIKey()
        #expect(try inMemoryStore.readAPIKey() == nil)
    }

    @Test("F25/T2: KeychainStore isolated probe handles non-existent service and concurrent access", .tags(.m0, .tier2))
    func f25_t2_m0_keychainStoreIsolatedNonExistentServiceAndConcurrency() async throws {
        let probeService = "com.tidaltype.e2e.nonexistent.\(UUID().uuidString)"
        let probe = KeychainStore(service: probeService, account: "probe")
        #expect(try probe.readAPIKey() == nil)
        try probe.deleteAPIKey()

        let mock = InMemoryKeychainStore()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<50 {
                group.addTask {
                    try? mock.saveAPIKey("DUMMY_\(i)")
                    _ = try? mock.readAPIKey()
                    if i % 5 == 0 {
                        try? mock.deleteAPIKey()
                    }
                }
            }
        }
        try mock.saveAPIKey("FINAL_DUMMY")
        #expect(try mock.readAPIKey() == "FINAL_DUMMY")
    }

    @Test("F25/T2: Packaging bundle.sh and Info.plist have valid verification checks and expanded tokens", .tags(.m0, .tier2))
    func f25_t2_m0_bundleScriptAndInfoPlistHaveNoUnexpandedTokens() throws {
        let scriptURL = TestRepoPaths.scriptsDir.appendingPathComponent("bundle.sh")
        let script = try String(contentsOf: scriptURL, encoding: .utf8)
        #expect(script.contains("plutil -lint"))
        #expect(script.contains("codesign --verify --deep --strict"))

        let plistText = try String(contentsOf: TestRepoPaths.appInfoPlistURL, encoding: .utf8)
        #expect(!plistText.contains("__VERSION__"))
        #expect(!plistText.contains("__BUILD__"))
    }

    @Test("F25/T2: Codesign strict verification detects tampered bundle copy in TempWorkspace", .tags(.m0, .tier2))
    func f25_t2_m0_codesignDetectsTamperedBundleCopyInTempWorkspace() throws {
        try TempWorkspace.withDirectory(prefix: "tidaltype-tamper-check") { workspace in
            let copyURL = workspace.directoryURL.appendingPathComponent("TidalType.app", isDirectory: true)
            try FileManager.default.copyItem(at: TestRepoPaths.appBundleURL, to: copyURL)

            let targetFile = copyURL.appendingPathComponent("Contents/Resources/Wordlists/prefix.en.txt")
            var contents = try String(contentsOf: targetFile, encoding: .utf8)
            contents.append("\n# tampered\n")
            try contents.write(to: targetFile, atomically: true, encoding: .utf8)

            let verify = try ProcessProbe.run(
                executable: "/usr/bin/codesign",
                arguments: ["--verify", "--deep", "--strict", copyURL.path]
            )
            #expect(verify.status != 0)
        }
    }

    @Test("F25/T2: Packaged TidalType.app contains zero dev artifacts or proprietary wordlists", .tags(.m0, .tier2))
    func f25_t2_m0_packagedBundleContainsZeroDevArtifactsOrTempFiles() throws {
        let disallowedExtensions: Set<String> = ["p12", "key", "crt", "o", "swiftmodule"]
        let disallowedNames: Set<String> = [".DS_Store", "eng.txt", "thai.txt"]
        let fm = FileManager.default
        let contentsURL = TestRepoPaths.appBundleURL.appendingPathComponent("Contents", isDirectory: true)
        var isContentsDir = ObjCBool(false)
        #expect(fm.fileExists(atPath: contentsURL.path, isDirectory: &isContentsDir) && isContentsDir.boolValue, "Missing directory \(contentsURL.path)")
        let enumerator = try #require(fm.enumerator(at: contentsURL, includingPropertiesForKeys: nil))

        var entryCount = 0
        for case let fileURL as URL in enumerator {
            entryCount += 1
            let name = fileURL.lastPathComponent
            let ext = fileURL.pathExtension.lowercased()
            #expect(!disallowedNames.contains(name), "Unexpected bundle file: \(fileURL.path)")
            #expect(!disallowedExtensions.contains(ext), "Unexpected dev artifact: \(fileURL.path)")
        }
        #expect(entryCount > 0, "Zero entries scanned in \(contentsURL.path)")
    }

    // MARK: - F26: Clean-Room, Security, Zero-Emoji & Project Hygiene (5 tests)

    @Test("F26/T2: All repo trees including root Tests contain zero hardcoded credentials", .tags(.m0, .tier2))
    func f26_t2_m0_repoIncludingRootTestsContainsZeroHardcodedCredentials() throws {
        let keyRegex = try NSRegularExpression(pattern: #"AIza[0-9A-Za-z_-]{20,}"#)
        let skRegex = try NSRegularExpression(pattern: #"sk-[A-Za-z0-9]{20,}"#)
        let privKeyRegex = try NSRegularExpression(pattern: #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#)
        let fm = FileManager.default

        let scanDirs = [
            TestRepoPaths.sourcesDir,
            TestRepoPaths.repoRoot.appendingPathComponent("Tests", isDirectory: true),
            TestRepoPaths.docsDir,
            TestRepoPaths.packagingDir,
            TestRepoPaths.scriptsDir,
            TestRepoPaths.wordlistsDir,
            TestRepoPaths.e2eRoot,
        ]

        let textExtensions: Set<String> = [
            "swift", "md", "sh", "txt", "json", "yml", "yaml", "template", "entitlements", "plist", "resolved",
        ]
        var scannedFileCount = 0
        for dir in scanDirs {
            var isDir = ObjCBool(false)
            #expect(fm.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue, "Missing directory \(dir.path)")
            let enumerator = try #require(
                fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey])
            )
            var dirFileCount = 0
            for case let fileURL as URL in enumerator {
                if fileURL.pathComponents.contains(".build") || fileURL.pathComponents.contains(".swiftpm") { continue }
                let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
                guard values.isRegularFile == true else { continue }
                let ext = fileURL.pathExtension.lowercased()
                guard textExtensions.contains(ext) || fileURL.lastPathComponent == "Makefile" else { continue }
                let content = try String(contentsOf: fileURL, encoding: .utf8)
                dirFileCount += 1
                scannedFileCount += 1
                let range = NSRange(content.startIndex..<content.endIndex, in: content)
                #expect(keyRegex.firstMatch(in: content, range: range) == nil, "Found AIza key in \(fileURL.path)")
                #expect(skRegex.firstMatch(in: content, range: range) == nil, "Found sk- token in \(fileURL.path)")
                #expect(privKeyRegex.firstMatch(in: content, range: range) == nil, "Found private key in \(fileURL.path)")
            }
            #expect(dirFileCount > 0, "Zero files scanned in \(dir.path)")
        }
        #expect(scannedFileCount > 0)

        let rootFiles = [
            TestRepoPaths.repoRoot.appendingPathComponent("Makefile"),
            TestRepoPaths.repoRoot.appendingPathComponent("Package.swift"),
            TestRepoPaths.e2eRoot.appendingPathComponent("Package.swift"),
            TestRepoPaths.e2eRoot.appendingPathComponent("TEST_INFRA.md"),
            TestRepoPaths.e2eRoot.appendingPathComponent("TEST_READY.md"),
        ]
        for fileURL in rootFiles {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let range = NSRange(content.startIndex..<content.endIndex, in: content)
            #expect(keyRegex.firstMatch(in: content, range: range) == nil, "Found AIza key in \(fileURL.path)")
            #expect(skRegex.firstMatch(in: content, range: range) == nil, "Found sk- token in \(fileURL.path)")
            #expect(privKeyRegex.firstMatch(in: content, range: range) == nil, "Found private key in \(fileURL.path)")
        }
    }

    @Test("F26/T2: Docs and scripts contain zero unredacted API keys in request examples", .tags(.m0, .tier2))
    func f26_t2_m0_docsAndScriptsContainZeroUnredactedAPIKeysInExamples() throws {
        let queryRegex = try NSRegularExpression(pattern: #"[?&]key=([^&\s"'>`]+)"#)
        let headerRegex = try NSRegularExpression(pattern: #"(?i)x-goog-api-key"?\s*[:=]\s*"?([^\s"';,`]+)"#)
        let fm = FileManager.default
        let scanDirs = [
            TestRepoPaths.docsDir,
            TestRepoPaths.scriptsDir,
            TestRepoPaths.e2eRoot.appendingPathComponent("scripts", isDirectory: true),
        ]

        var filesToCheck: [URL] = [
            TestRepoPaths.e2eRoot.appendingPathComponent("TEST_INFRA.md"),
            TestRepoPaths.e2eRoot.appendingPathComponent("TEST_READY.md"),
        ]
        for dir in scanDirs {
            var isDir = ObjCBool(false)
            #expect(fm.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue, "Missing directory \(dir.path)")
            let enumerator = try #require(
                fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey])
            )
            var dirFileCount = 0
            for case let fileURL as URL in enumerator {
                if fileURL.lastPathComponent == ".DS_Store" { continue }
                let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
                guard values.isRegularFile == true else { continue }
                dirFileCount += 1
                filesToCheck.append(fileURL)
            }
            #expect(dirFileCount > 0, "Zero files scanned in \(dir.path)")
        }
        #expect(filesToCheck.count > 2)

        for fileURL in filesToCheck {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let ns = content as NSString
            let range = NSRange(location: 0, length: ns.length)

            for match in queryRegex.matches(in: content, range: range) {
                let captured = ns.substring(with: match.range(at: 1))
                #expect(captured == "[REDACTED]" || captured.hasPrefix("$") || captured.hasPrefix("\\("))
            }
            for match in headerRegex.matches(in: content, range: range) {
                let captured = ns.substring(with: match.range(at: 1))
                #expect(captured == "[REDACTED]" || captured.hasPrefix("$") || captured.hasPrefix("\\("))
            }
        }
    }

    @Test("F26/T2: All repo trees including docs and wordlists contain zero emoji scalars", .tags(.m0, .tier2))
    func f26_t2_m0_allRepoTreesIncludingDocsAndWordlistsContainZeroEmojis() throws {
        let fm = FileManager.default
        let scanDirs = [
            TestRepoPaths.sourcesDir,
            TestRepoPaths.repoRoot.appendingPathComponent("Tests", isDirectory: true),
            TestRepoPaths.e2eRoot,
            TestRepoPaths.packagingDir,
            TestRepoPaths.scriptsDir,
            TestRepoPaths.docsDir,
            TestRepoPaths.wordlistsDir,
        ]
        let textExtensions: Set<String> = [
            "swift", "md", "sh", "txt", "json", "yml", "yaml", "template", "entitlements", "plist", "resolved",
        ]
        var scannedFileCount = 0
        for dir in scanDirs {
            var isDir = ObjCBool(false)
            #expect(fm.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue, "Missing directory \(dir.path)")
            let enumerator = try #require(
                fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey])
            )
            var dirFileCount = 0
            for case let fileURL as URL in enumerator {
                if fileURL.pathComponents.contains(".build") || fileURL.pathComponents.contains(".swiftpm") { continue }
                let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
                guard values.isRegularFile == true else { continue }
                let ext = fileURL.pathExtension.lowercased()
                guard textExtensions.contains(ext) || fileURL.lastPathComponent == "Makefile" else { continue }
                let content = try String(contentsOf: fileURL, encoding: .utf8)
                dirFileCount += 1
                scannedFileCount += 1
                let hasEmoji = content.unicodeScalars.contains { scalar in
                    let v = scalar.value
                    return (0x1F300...0x1FAFF).contains(v)
                        || (0x2600...0x27BF).contains(v)
                        || v == 0xFE0F
                        || v == 0x200D
                }
                #expect(!hasEmoji, "Found unexpected emoji scalar in \(fileURL.path)")
            }
            #expect(dirFileCount > 0, "Zero files scanned in \(dir.path)")
        }
        #expect(scannedFileCount > 0)
    }

    @Test("F26/T2: Repo and packaged app contain zero third-party app copies or external symlinks", .tags(.m0, .tier2))
    func f26_t2_m0_repoAndBundleContainZeroThirdPartyCopiesOrSymlinks() throws {
        let fm = FileManager.default
        let scanRoots = [
            TestRepoPaths.sourcesDir,
            TestRepoPaths.repoRoot.appendingPathComponent("Tests", isDirectory: true),
            TestRepoPaths.wordlistsDir,
            TestRepoPaths.e2eRoot,
            TestRepoPaths.appBundleURL,
        ]

        for root in scanRoots {
            var isDir = ObjCBool(false)
            #expect(fm.fileExists(atPath: root.path, isDirectory: &isDir) && isDir.boolValue, "Missing directory \(root.path)")
            let enumerator = try #require(
                fm.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey])
            )
            var dirEntryCount = 0
            for case let url as URL in enumerator {
                if url.pathComponents.contains(".build") || url.pathComponents.contains(".swiftpm") {
                    continue
                }
                dirEntryCount += 1
                let name = url.lastPathComponent
                #expect(!Self.disallowedThirdPartyFiles.contains(name), "Disallowed file \(url.path)")
                #expect(url.pathExtension.lowercased() != "app", "Disallowed nested bundle \(url.path)")

                let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
                if values.isSymbolicLink == true {
                    let destination = try fm.destinationOfSymbolicLink(atPath: url.path)
                    #expect(!destination.hasPrefix("/Applications/") && !destination.contains("Application Support"))
                }
            }
            #expect(dirEntryCount > 0, "Zero entries scanned in \(root.path)")
        }
    }

    @Test("F26/T2: App sources, packaging, and binary strings contain zero AI-slop copy", .tags(.m0, .tier2))
    func f26_t2_m0_appSourcesAndStringsContainZeroAISlopCopy() throws {
        let forbiddenWords = ["Elevate", "Seamless", "Unlock", "Explore", "ครบวงจร", "一站式"]
        let fm = FileManager.default
        let appSource = TestRepoPaths.sourcesDir.appendingPathComponent("TidalTypeApp", isDirectory: true)
        var isAppSourceDir = ObjCBool(false)
        #expect(fm.fileExists(atPath: appSource.path, isDirectory: &isAppSourceDir) && isAppSourceDir.boolValue, "Missing directory \(appSource.path)")
        let enumerator = try #require(
            fm.enumerator(at: appSource, includingPropertiesForKeys: [.isRegularFileKey])
        )
        var auditedFileCount = 0
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent == ".DS_Store" { continue }
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            auditedFileCount += 1
            for word in forbiddenWords {
                #expect(!content.localizedCaseInsensitiveContains(word), "Found AI-slop '\(word)' in \(fileURL.path)")
            }
        }
        #expect(auditedFileCount > 0)

        let embedded = try ProcessProbe.embeddedStrings(inBinaryAt: TestRepoPaths.appBinaryURL)
        for word in ["ครบวงจร", "一站式"] {
            #expect(!embedded.contains(word))
        }
    }
}
