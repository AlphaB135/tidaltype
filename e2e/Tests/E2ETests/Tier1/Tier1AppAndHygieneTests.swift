import Foundation
import LangEngine
import Testing
import VoiceKit

@Suite("Tier 1 — F22..F26 TidalTypeApp, Packaging & Clean-Room Hygiene")
struct Tier1AppAndHygieneTests {
    private static let disallowedThirdPartyFiles: Set<String> = [
        "eng.txt",
        "thai.txt",
    ]

    // MARK: - F22: Menu Bar UI, Onboarding & Settings (5 tests)

    @Test("F22/T1: App bundle Info.plist configures LSUIElement menu-bar accessory mode", .tags(.m0, .tier1))
    func f22_m0_appBundleConfiguresMenuBarAccessoryLSUIElement() throws {
        let data = try Data(contentsOf: TestRepoPaths.appInfoPlistURL)
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dict = try #require(raw as? [String: Any])
        #expect((dict["LSUIElement"] as? Bool) == true)
        #expect((dict["NSPrincipalClass"] as? String) == "NSApplication")
        #expect((dict["CFBundleIdentifier"] as? String) == "com.tidaltype.app")
        #expect((dict["CFBundleName"] as? String) == "TidalType")
    }

    @Test("F22/T1: TidalTypeApp binary links AppKit and SwiftUI frameworks", .tags(.m0, .tier1))
    func f22_m0_appBinaryLinksAppKitAndSwiftUIFrameworks() throws {
        let out = try ProcessProbe.run(executable: "/usr/bin/otool", arguments: ["-L", TestRepoPaths.appBinaryURL.path])
        #expect(out.status == 0)
        #expect(out.stdout.contains("AppKit.framework"))
        #expect(out.stdout.contains("SwiftUI.framework"))
    }

    @Test("F22/T1: TidalTypeApp binary hosts SwiftUI views for Settings and Onboarding", .tags(.m3, .tier1))
    func f22_appBinaryContainsSwiftUISettingsAndOnboardingViews() throws {
        let out = try ProcessProbe.run(executable: "/usr/bin/nm", arguments: [TestRepoPaths.appBinaryURL.path])
        #expect(out.status == 0)
        // Inspect without -g so internal/private SwiftUI views inside @main TidalTypeApp are detected.
        #expect(
            out.stdout.contains("NSHostingController") ||
            out.stdout.contains("NSHostingView") ||
            out.stdout.contains("7SwiftUI4View") ||
            out.stdout.contains("7SwiftUI8Settings")
        )
    }

    @Test("F22/T1: TidalTypeApp binary links AXIsProcessTrusted for Accessibility onboarding", .tags(.m3, .tier1))
    func f22_appBinaryLinksAXIsProcessTrustedForAccessibilityOnboarding() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("AXIsProcessTrusted") })
    }

    @Test("F22/T1: TidalTypeApp module implements user wordlist management UI symbols", .tags(.m3, .tier1))
    func f22_appBinarySupportsUserWordlistManagementUI() throws {
        let out = try ProcessProbe.run(executable: "/usr/bin/nm", arguments: [TestRepoPaths.appBinaryURL.path])
        #expect(out.status == 0)
        // Filter strictly to TidalTypeApp-defined symbols so statically linked LangEngine.TrieFilter.learnWord
        // cannot produce a false-green pass at M0.
        let appLines = out.stdout
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { $0.contains("12TidalTypeApp") }
        #expect(appLines.contains { line in
            let lower = line.lowercased()
            return lower.contains("word") || lower.contains("dict") || lower.contains("learn")
        })
    }

    // MARK: - F23: Launch at Login & Sleep/Wake Recovery (5 tests)

    @Test("F23/T1: TidalTypeApp links ServiceManagement framework for launch at login", .tags(.m0, .tier1))
    func f23_m0_appBinaryLinksServiceManagementFramework() throws {
        let out = try ProcessProbe.run(executable: "/usr/bin/otool", arguments: ["-L", TestRepoPaths.appBinaryURL.path])
        #expect(out.status == 0)
        #expect(out.stdout.contains("ServiceManagement.framework"))
    }

    @Test("F23/T1: TidalTypeApp binary integrates SMAppService mainApp registration", .tags(.m3, .tier1))
    func f23_appBinaryUsesSMAppServiceMainAppRegistration() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("SMAppService") })
    }

    @Test("F23/T1: TidalTypeApp binary observes NSWorkspaceDidWakeNotification", .tags(.m3, .tier1))
    func f23_appBinaryObservesNSWorkspaceDidWakeNotification() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("NSWorkspaceDidWakeNotification") })
    }

    @Test("F23/T1: TidalTypeApp binary observes NSWorkspaceWillSleepNotification", .tags(.m3, .tier1))
    func f23_appBinaryObservesNSWorkspaceWillSleepNotification() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("NSWorkspaceWillSleepNotification") })
    }

    @Test("F23/T1: TidalTypeApp binary links CGEventTapEnable for tapDisabledByTimeout recovery", .tags(.m2, .m3, .tier1))
    func f23_appBinaryHandlesEventTapDisabledByTimeoutRecovery() throws {
        let symbols = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(symbols.contains { $0.contains("CGEventTapEnable") })
    }

    // MARK: - F24: User Dictionary Importer (5 tests)

    @Test("F24/T1: WordlistLoader loads synthetic user.en.txt and user.th.txt in TempWorkspace", .tags(.m0, .tier1))
    func f24_m0_wordlistLoaderReadsSyntheticUserDictionaryInTempWorkspace() throws {
        try TempWorkspace.withDirectory(prefix: "tidaltype-userdict") { workspace in
            let enURL = try workspace.writeFile(relativePath: "user.en.txt", content: "tidaltype\nkubernetes\n")
            let thURL = try workspace.writeFile(relativePath: "user.th.txt", content: "ไทดัลไทป์\n")

            let enLines = try WordlistLoader.loadLines(from: enURL)
            let thLines = try WordlistLoader.loadLines(from: thURL)
            #expect(enLines == ["tidaltype", "kubernetes"])
            #expect(thLines == ["ไทดัลไทป์"])
        }
    }

    @Test("F24/T1: WordlistLoader ignores blank lines and hash comments in user dicts", .tags(.m0, .tier1))
    func f24_m0_wordlistLoaderIgnoresBlankLinesAndHashComments() throws {
        try TempWorkspace.withDirectory(prefix: "tidaltype-userdict-comments") { workspace in
            let thURL = try workspace.writeFile(
                relativePath: "user.th.txt",
                content: "\n   \n# user comment\nคำใหม่\n\n"
            )
            let lines = try WordlistLoader.loadLines(from: thURL)
            #expect(lines == ["คำใหม่"])
        }
    }

    @Test("F24/T1: Default wordlists directory contains clean-room files and zero third-party dicts", .tags(.m0, .tier1))
    func f24_m0_wordlistLoaderDefaultDirectoryContainsZeroThirdPartyMainDicts() throws {
        let dir = try #require(WordlistLoader.defaultWordlistsDirectory())
        let entries = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        #expect(entries.contains("words_th.txt"))
        #expect(entries.contains("words_en.txt"))
        #expect(entries.contains("prefix.en.txt"))
        #expect(entries.contains("LICENSES.md"))
        #expect(!entries.contains("eng.txt"))
        #expect(!entries.contains("thai.txt"))
    }

    @Test("F24/T1: TidalTypeApp or LangEngine embeds user.{en,th}.txt word-list importer support", .tags(.m3, .tier1))
    func f24_appBinaryOrLangEngineExportsUserDictImporter() throws {
        let appStrings = try ProcessProbe.embeddedStrings(inBinaryAt: TestRepoPaths.appBinaryURL)
        let langObj = try #require(TestRepoPaths.objectFileURL(named: "LangEngine"))
        let langStrings = try ProcessProbe.embeddedStrings(inBinaryAt: langObj)
        let combined = appStrings + "\n" + langStrings
        #expect(combined.contains("user.en.txt") && combined.contains("user.th.txt"))
    }

    @Test("F24/T1: Importer presence preserves read-only user dictionary source files", .tags(.m3, .tier1))
    func f24_tempWorkspaceCleanRoomImportLeavesSourceFilesUnmodified() throws {
        let appStrings = try ProcessProbe.embeddedStrings(inBinaryAt: TestRepoPaths.appBinaryURL)
        let langObj = try #require(TestRepoPaths.objectFileURL(named: "LangEngine"))
        let langStrings = try ProcessProbe.embeddedStrings(inBinaryAt: langObj)
        let combined = appStrings + "\n" + langStrings
        #expect(combined.contains("UserDictionaryImporter") && (combined.contains("user.en.txt") || combined.contains("user.th.txt")))

        try TempWorkspace.withDirectory(prefix: "tidaltype-userdict-ro") { workspace in
            let fileURL = try workspace.writeFile(relativePath: "user.en.txt", content: "tidaltype\n")
            let before = try Data(contentsOf: fileURL)
            _ = try WordlistLoader.loadLines(from: fileURL)
            let after = try Data(contentsOf: fileURL)
            #expect(before == after)
        }
    }

    // MARK: - F25: Keychain API Key Storage & SwiftPM .app Packaging (5 tests)

    @Test("F25/T1: KeychainStore defaults and InMemoryKeychainStore CRUD match contract", .tags(.m0, .tier1))
    func f25_m0_keychainStoreDefaultsAndInMemoryCrudContract() throws {
        #expect(KeychainStore.defaultService == "tidaltype.gemini-api-key")
        #expect(KeychainStore.defaultAccount == "mac")

        let store = KeychainStore()
        #expect(store.service == "tidaltype.gemini-api-key")
        #expect(store.account == "mac")

        let mock = InMemoryKeychainStore()
        #expect(try mock.readAPIKey() == nil)
        try mock.saveAPIKey("dummy-non-secret-value")
        #expect(try mock.readAPIKey() == "dummy-non-secret-value")
        try mock.deleteAPIKey()
        #expect(try mock.readAPIKey() == nil)
        #expect(KeychainError.invalidUTF8 == KeychainError.invalidUTF8)
    }

    @Test("F25/T1: Packaged Info.plist passes plutil -lint with expanded version tokens", .tags(.m0, .tier1))
    func f25_m0_packagedAppPlistPassesPlutilLintAndVersionKeys() throws {
        let lint = try ProcessProbe.run(executable: "/usr/bin/plutil", arguments: ["-lint", TestRepoPaths.appInfoPlistURL.path])
        #expect(lint.status == 0)

        let data = try Data(contentsOf: TestRepoPaths.appInfoPlistURL)
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dict = try #require(raw as? [String: Any])
        #expect((dict["CFBundleExecutable"] as? String) == "TidalTypeApp")
        #expect((dict["LSMinimumSystemVersion"] as? String) == "15.0")
        let shortVer = try #require(dict["CFBundleShortVersionString"] as? String)
        let buildVer = try #require(dict["CFBundleVersion"] as? String)
        #expect(!shortVer.contains("__VERSION__"))
        #expect(!buildVer.contains("__BUILD__"))
    }

    @Test("F25/T1: Packaged TidalType.app passes strict deep codesign and entitlement check", .tags(.m0, .tier1))
    func f25_m0_packagedAppPassesStrictDeepCodesignVerification() throws {
        let verify = try ProcessProbe.run(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", "--verbose=2", TestRepoPaths.appBundleURL.path]
        )
        #expect(verify.status == 0)

        let entitlements = try ProcessProbe.run(
            executable: "/usr/bin/codesign",
            arguments: ["-d", "--entitlements", "-", TestRepoPaths.appBundleURL.path]
        )
        #expect(entitlements.status == 0)
        #expect(entitlements.stdout.contains("com.apple.security.device.audio-input"))
    }

    @Test("F25/T1: Packaged TidalType.app bundles clean-room wordlists and LICENSES.md", .tags(.m0, .tier1))
    func f25_m0_packagedAppBundlesAllRequiredWordlistsAndLicenses() throws {
        let dir = TestRepoPaths.appWordlistsDir
        let thWords = try WordlistLoader.loadLines(from: dir.appendingPathComponent("words_th.txt"))
        let enWords = try WordlistLoader.loadLines(from: dir.appendingPathComponent("words_en.txt"))
        let prefixes = try WordlistLoader.loadLines(from: dir.appendingPathComponent("prefix.en.txt"))
        let licenseText = try String(contentsOf: dir.appendingPathComponent("LICENSES.md"), encoding: .utf8)

        #expect(thWords.count > 50_000)
        #expect(enWords.count > 80_000)
        #expect(prefixes.count >= 20)
        #expect(!licenseText.isEmpty)
    }

    @Test("F25/T1: Packaged TidalTypeApp links only system frameworks with zero Xcode deps", .tags(.m0, .tier1))
    func f25_m0_packagedBinaryLinksOnlySystemAndSwiftFrameworksNoXcodeDeps() throws {
        let out = try ProcessProbe.run(executable: "/usr/bin/otool", arguments: ["-L", TestRepoPaths.appBinaryURL.path])
        #expect(out.status == 0)
        #expect(!out.stdout.contains("XCTest"))
        #expect(!out.stdout.contains("/Applications/Xcode.app"))
        #expect(out.stdout.contains("/System/Library/Frameworks/"))
    }

    // MARK: - F26: Clean-Room, Security, Zero-Emoji & Hygiene (5 tests)

    @Test("F26/T1: Repository contains zero third-party app binaries or proprietary wordlists", .tags(.m0, .tier1))
    func f26_m0_repoContainsZeroThirdPartyBinariesOrProprietaryWordlists() throws {
        let fm = FileManager.default
        let scanRoots = [
            TestRepoPaths.sourcesDir,
            TestRepoPaths.wordlistsDir,
            TestRepoPaths.packagingDir,
            TestRepoPaths.scriptsDir,
        ]
        for root in scanRoots {
            var isDir = ObjCBool(false)
            #expect(fm.fileExists(atPath: root.path, isDirectory: &isDir) && isDir.boolValue, "Missing directory \(root.path)")
            let enumerator = try #require(
                fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
            )
            var dirEntryCount = 0
            for case let fileURL as URL in enumerator {
                if fileURL.pathComponents.contains(".build") || fileURL.pathComponents.contains(".swiftpm") { continue }
                dirEntryCount += 1
                let name = fileURL.lastPathComponent
                #expect(!Self.disallowedThirdPartyFiles.contains(name))
                #expect(fileURL.pathExtension.lowercased() != "app")
                let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
                if values.isRegularFile == true,
                   ["swift", "sh", "plist", "template", "md"].contains(fileURL.pathExtension.lowercased()) {
                    let text = try String(contentsOf: fileURL, encoding: .utf8)
                    #expect(!text.contains("/Applications/") && !text.contains("eng.txt") && !text.contains("thai.txt"))
                }
            }
            #expect(dirEntryCount > 0, "Zero files scanned in \(root.path)")
        }
    }

    @Test("F26/T1: Wordlist LICENSES.md retains PyThaiNLP Apache-2.0 and ESDB attribution", .tags(.m0, .tier1))
    func f26_m0_wordlistLicensesAttributionMatchesPyThaiNLPAndESDB() throws {
        let licenseURL = TestRepoPaths.wordlistsDir.appendingPathComponent("LICENSES.md")
        let content = try String(contentsOf: licenseURL, encoding: .utf8)
        #expect(content.contains("PyThaiNLP"))
        #expect(content.contains("Apache License, Version 2.0"))
        #expect(content.contains("English Speller Database"))
        #expect(content.contains("Kevin Atkinson"))
    }

    @Test("F26/T1: Repository sources, tests, docs, and scripts contain zero hardcoded API keys", .tags(.m0, .tier1))
    func f26_m0_repoContainsZeroHardcodedGeminiKeysOrCredentials() throws {
        let regex = try NSRegularExpression(pattern: #"AIza[0-9A-Za-z_-]{20,}"#)
        let fm = FileManager.default
        let scanDirs = [
            TestRepoPaths.sourcesDir,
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
                #expect(regex.firstMatch(in: content, range: range) == nil)
            }
            #expect(dirFileCount > 0, "Zero files scanned in \(dir.path)")
        }
        #expect(scannedFileCount > 0)
    }

    @Test("F26/T1: Sources, scripts, packaging, and tests contain zero emojis", .tags(.m0, .tier1))
    func f26_m0_sourceScriptsPackagingAndTestsContainZeroEmojis() throws {
        let fm = FileManager.default
        let scanDirs = [
            TestRepoPaths.sourcesDir,
            TestRepoPaths.repoRoot.appendingPathComponent("Tests", isDirectory: true),
            TestRepoPaths.packagingDir,
            TestRepoPaths.scriptsDir,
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

    @Test("F26/T1: Docs redact credentials and Packaging templates preserve substitution tokens", .tags(.m0, .tier1))
    func f26_m0_docsAndPackagingKeepRedactedSecretsAndValidTemplates() throws {
        let spikeDoc = try String(contentsOf: TestRepoPaths.geminiSpikeDocURL, encoding: .utf8)
        #expect(spikeDoc.contains("x-goog-api-key: [REDACTED]"))
        #expect(spikeDoc.contains("?key=[REDACTED]"))

        let template = try String(contentsOf: TestRepoPaths.infoPlistTemplateURL, encoding: .utf8)
        #expect(template.contains("__VERSION__"))
        #expect(template.contains("__BUILD__"))
        #expect(template.contains("com.tidaltype.app"))
    }
}
