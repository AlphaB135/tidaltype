import Foundation
import LangEngine
import LayoutKit
import Testing
import VoiceKit

@Suite("Tier 4 — Real-World App Packaging, Security & Clean-Room Audit Scenarios")
struct Tier4AppPackagingAndSecurityScenarios {
    private static let disallowedThirdPartyFiles: Set<String> = [
        "eng.txt",
        "thai.txt",
    ]

    @Test("F15+F22+F23+F24/T4: TidalTypeApp shell linkage smoke for SwiftUI onboarding/settings, Services selection, SMAppService, and user dictionary importer", .tags(.m3, .tier4))
    func f15_f22_f23_f24_t4_appOnboardingSettingsServiceAndImporterShell() throws {
        let infoData = try Data(contentsOf: TestRepoPaths.appInfoPlistURL)
        let raw = try PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)
        let dict = try #require(raw as? [String: Any])
        #expect((dict["LSUIElement"] as? Bool) == true)

        let services = try #require(dict["NSServices"] as? [[String: Any]])
        let firstService = try #require(services.first)
        #expect((firstService["NSMessage"] as? String) == "convertSelection")
        let menuItem = try #require(firstService["NSMenuItem"] as? [String: Any])
        #expect((menuItem["default"] as? String) == "Convert Language of Selection")

        let nmOut = try ProcessProbe.run(executable: "/usr/bin/nm", arguments: [TestRepoPaths.appBinaryURL.path])
        #expect(nmOut.status == 0)
        let undefined = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        let appStrings = try ProcessProbe.embeddedStrings(inBinaryAt: TestRepoPaths.appBinaryURL)

        let hasSwiftUI = nmOut.stdout.contains("NSHostingController")
            || nmOut.stdout.contains("NSHostingView")
            || nmOut.stdout.contains("7SwiftUI4View")
        #expect(hasSwiftUI)
        #expect(undefined.contains { $0.contains("AXIsProcessTrusted") })
        #expect(undefined.contains { $0.contains("AVCaptureDevice") })
        #expect(undefined.contains { $0.contains("SMAppService") })
        #expect(undefined.contains { $0.contains("AXUIElementCopyAttributeValue") || $0.contains("AXUIElementSetAttributeValue") })
        #expect(appStrings.contains("user.en.txt") && appStrings.contains("user.th.txt"))
    }

    @Test("F9+F17+F22+F23/T4: TidalTypeApp sleep/wake observers, per-app workspace tracking, and CGEventTap recovery linkage smoke", .tags(.m3, .tier4))
    func f09_f17_f22_f23_t4_appSleepWakeAndTapTimeoutRecoveryIntegration() throws {
        let appUndefined = try ProcessProbe.undefinedSymbols(inBinaryAt: TestRepoPaths.appBinaryURL)
        let keyObj = try #require(TestRepoPaths.objectFileURL(named: "KeyPipeline"))
        let keySymbols = try ProcessProbe.allSymbols(inObjectAt: keyObj)

        #expect(appUndefined.contains { $0.contains("NSWorkspaceWillSleepNotification") })
        #expect(appUndefined.contains { $0.contains("NSWorkspaceDidWakeNotification") })
        #expect(
            appUndefined.contains { $0.contains("NSWorkspaceDidActivateApplicationNotification") }
                || keySymbols.contains { $0.contains("NSWorkspaceDidActivateApplicationNotification") }
        )
        #expect(keySymbols.contains { $0.contains("CGEventTapCreate") })
        #expect(keySymbols.contains { $0.contains("CGEventTapEnable") })
    }

    @Test("F20+F25+F26/T4: LiveSpikeCLI binary, spike documentation, and Gemini Live wire schema remain aligned and redacted", .tags(.m0, .tier4))
    func f20_f25_f26_m0_liveSpikeCLIContractAndDocWireSchemaAlignment() async throws {
        let cliURL = try #require(TestRepoPaths.liveSpikeCLIURL())
        #expect(FileManager.default.isExecutableFile(atPath: cliURL.path))

        let cliStrings = try ProcessProbe.embeddedStrings(inBinaryAt: cliURL)
        #expect(cliStrings.contains("tidaltype.gemini-api-key"))
        #expect(cliStrings.contains("x-goog-api-key"))
        #expect(cliStrings.contains("audioStreamEnd"))
        let keyPattern = try NSRegularExpression(pattern: #"AIza[0-9A-Za-z_-]{20,}"#)
        let cliRange = NSRange(cliStrings.startIndex..<cliStrings.endIndex, in: cliStrings)
        #expect(keyPattern.firstMatch(in: cliStrings, range: cliRange) == nil)

        let spikeDoc = try String(contentsOf: TestRepoPaths.geminiSpikeDocURL, encoding: .utf8)
        #expect(spikeDoc.contains("x-goog-api-key: [REDACTED]"))
        #expect(spikeDoc.contains("?key=[REDACTED]"))
        #expect(spikeDoc.contains("models/gemini-transcribe-live-1"))
        #expect(spikeDoc.contains("interimInputTranscription"))
        #expect(spikeDoc.contains("inputTranscription"))
        #expect(spikeDoc.contains("generationComplete"))
        #expect(spikeDoc.contains("ACTIVITY_END"))
        #expect(spikeDoc.contains("1007"))

        // Replay documented wire schema and invalid mode 1007 rejection against MockGeminiLiveServer.
        let server = MockGeminiLiveServer()
        _ = try await server.start()
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: server.webSocketURL)
        req.setValue("DUMMY_SPIKE_DOC_KEY", forHTTPHeaderField: "x-goog-api-key")
        let task = session.webSocketTask(with: req)
        task.resume()
        try await task.send(.string(#"{"setup":{"model":"models/gemini-transcribe-live-1","inputAudioTranscription":{"mode":"INVALID_MODE"}}}"#))

        var sawClose = false
        do {
            _ = try await task.receive()
        } catch {
            sawClose = true
        }
        #expect(sawClose || task.closeCode.rawValue == 1007)
        task.cancel(with: .normalClosure, reason: nil)
    }

    @Test("F22+F24+F25+F26/T4: Packaged TidalType.app passes codesign, entitlement, clean-room, zero-emoji, and zero-slop audits", .tags(.m0, .tier4))
    func f22_f24_f25_f26_m0_packagedAppCleanRoomBundleAndZeroSlopAudit() throws {
        let lint = try ProcessProbe.run(executable: "/usr/bin/plutil", arguments: ["-lint", TestRepoPaths.appInfoPlistURL.path])
        #expect(lint.status == 0)

        let codesignVerify = try ProcessProbe.run(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", TestRepoPaths.appBundleURL.path]
        )
        #expect(codesignVerify.status == 0)

        let entitlements = try ProcessProbe.run(
            executable: "/usr/bin/codesign",
            arguments: ["-d", "--entitlements", "-", TestRepoPaths.appBundleURL.path]
        )
        #expect(entitlements.status == 0)
        #expect(entitlements.stdout.contains("com.apple.security.device.audio-input"))
        #expect(!entitlements.stdout.contains("com.apple.security.app-sandbox"))

        let otool = try ProcessProbe.run(executable: "/usr/bin/otool", arguments: ["-L", TestRepoPaths.appBinaryURL.path])
        #expect(otool.status == 0)
        #expect(!otool.stdout.contains("XCTest"))
        #expect(!otool.stdout.contains("/Applications/Xcode.app"))

        let lipo = try ProcessProbe.run(executable: "/usr/bin/lipo", arguments: ["-archs", TestRepoPaths.appBinaryURL.path])
        #expect(lipo.status == 0)
        #expect(lipo.stdout.contains("arm64"))

        let plistText = try String(contentsOf: TestRepoPaths.appInfoPlistURL, encoding: .utf8)
        #expect(!plistText.contains("__VERSION__"))
        #expect(!plistText.contains("__BUILD__"))

        let bundledWordlists = Set(try FileManager.default.contentsOfDirectory(atPath: TestRepoPaths.appWordlistsDir.path))
        #expect(bundledWordlists.contains("words_th.txt"))
        #expect(bundledWordlists.contains("words_en.txt"))
        #expect(bundledWordlists.contains("prefix.en.txt"))
        #expect(bundledWordlists.contains("LICENSES.md"))
        #expect(!bundledWordlists.contains("eng.txt"))
        #expect(!bundledWordlists.contains("thai.txt"))
        #expect(!bundledWordlists.contains { $0.lowercased().hasSuffix(".app") })

        let forbiddenSlop = ["Elevate", "Seamless", "Unlock", "Explore", "ครบวงจร", "一站式"]
        let fm = FileManager.default
        let auditedModules = [
            "TidalTypeApp",
            "TidalTypeAppCore",
            "VoiceKit",
            "KeyPipeline",
            "LangEngine",
            "LayoutKit",
        ]
        var auditedFileCount = 0
        for moduleName in auditedModules {
            let moduleDir = TestRepoPaths.sourcesDir.appendingPathComponent(moduleName, isDirectory: true)
            var isModuleDir = ObjCBool(false)
            #expect(fm.fileExists(atPath: moduleDir.path, isDirectory: &isModuleDir) && isModuleDir.boolValue, "Missing directory \(moduleDir.path)")
            let enumerator = try #require(
                fm.enumerator(at: moduleDir, includingPropertiesForKeys: [.isRegularFileKey])
            )
            for case let url as URL in enumerator {
                if url.lastPathComponent == ".DS_Store" { continue }
                let values = try url.resourceValues(forKeys: [.isRegularFileKey])
                guard values.isRegularFile == true else { continue }
                let content = try String(contentsOf: url, encoding: .utf8)
                auditedFileCount += 1
                if moduleName == "TidalTypeApp" {
                    for word in forbiddenSlop {
                        #expect(!content.localizedCaseInsensitiveContains(word), "Found forbidden copy '\(word)' in \(url.path)")
                    }
                }
                let hasEmoji = content.unicodeScalars.contains { scalar in
                    let v = scalar.value
                    return (0x1F300...0x1FAFF).contains(v)
                        || (0x2600...0x27BF).contains(v)
                        || v == 0xFE0F
                        || v == 0x200D
                }
                #expect(!hasEmoji, "Found disallowed emoji scalar in \(url.path)")
            }
        }
        #expect(auditedFileCount > 0)
    }

    @Test("F1+F7+F8+F24+F25+F26/T4: Cold-start from bundled app wordlists plus imported user dictionaries reaches layout-switching parity", .tags(.m0, .tier4))
    func f01_f07_f08_f24_f25_f26_m0_coldStartBundledWordlistsToCleanRoomAppParity() throws {
        let bundledDir = TestRepoPaths.appWordlistsDir
        let thWords = try WordlistLoader.loadLines(from: bundledDir.appendingPathComponent("words_th.txt"))
        let enWords = try WordlistLoader.loadLines(from: bundledDir.appendingPathComponent("words_en.txt"))
        let prefixes = Set(try WordlistLoader.loadLines(from: bundledDir.appendingPathComponent("prefix.en.txt")).map { $0.lowercased() })

        #expect(thWords.count > 50_000)
        #expect(enWords.count > 80_000)
        #expect(prefixes.contains("pre"))

        try TempWorkspace.withDirectory(prefix: "tidaltype-t4-coldstart") { workspace in
            let userEnURL = try workspace.writeFile(relativePath: "user.en.txt", content: "tidaltype\n")
            let userThURL = try workspace.writeFile(relativePath: "user.th.txt", content: "ไทดัลไทป์\n")
            let enDict = try UserDictionary(fileURL: userEnURL)
            let thDict = try UserDictionary(fileURL: userThURL)

            let thLexicon = CompiledLexicon(words: thWords)
            let enLexicon = CompiledLexicon(words: enWords)
            let thaiFilter = TrieFilter(lexicon: thLexicon, userWords: thDict.allWords())
            let enFilter = TrieFilter(lexicon: enLexicon, userWords: enDict.allWords())
            let mapper = LayoutMapper()
            let decider = CorrectionDecider()

            let aSlot = try #require(mapper.keyCode(for: "a", in: .usQwerty))
            for layout in KeyboardLayoutID.allCases {
                #expect(mapper.scalar(forKeyCode: aSlot.keyCode, isShifted: false, in: layout) != nil)
            }

            let rawToThai = "l;ylfu"
            let thBuf = mapper.translateString(rawToThai, from: .usQwerty, to: .thaiKedmanee)
            for s in thBuf.unicodeScalars { thaiFilter.appendScalar(s, allowError: true, composible: true) }
            for s in rawToThai.unicodeScalars { enFilter.appendScalar(s, allowError: true, composible: false) }
            #expect(decider.decide(
                thaiFilter: thaiFilter,
                englishFilter: enFilter,
                currentLanguage: .english,
                rawBuffer: rawToThai,
                thaiBuffer: thBuf,
                englishBuffer: rawToThai,
                prefixWhitelist: prefixes,
                atWordBoundary: true
            ) == .switchAndReplace(target: .thai, original: "l;ylfu", replacement: "สวัสดี"))

            thaiFilter.reset()
            enFilter.reset()
            let rawToEn = "้ำสสน"
            let enBuf = mapper.translateString(rawToEn, from: .thaiKedmanee, to: .usQwerty)
            for s in rawToEn.unicodeScalars { thaiFilter.appendScalar(s, allowError: true, composible: true) }
            for s in enBuf.unicodeScalars { enFilter.appendScalar(s, allowError: true, composible: false) }
            #expect(decider.decide(
                thaiFilter: thaiFilter,
                englishFilter: enFilter,
                currentLanguage: .thai,
                rawBuffer: rawToEn,
                thaiBuffer: rawToEn,
                englishBuffer: enBuf,
                prefixWhitelist: prefixes,
                atWordBoundary: true
            ) == .switchAndReplace(target: .english, original: "้ำสสน", replacement: "hello"))
        }

        // Verify packaged app never bundles or references third-party app binaries or proprietary wordlists.
        let appStrings = try ProcessProbe.embeddedStrings(inBinaryAt: TestRepoPaths.appBinaryURL)
        #expect(!appStrings.contains("/Applications/"))
        let fm = FileManager.default
        var isBundleDir = ObjCBool(false)
        #expect(fm.fileExists(atPath: TestRepoPaths.appBundleURL.path, isDirectory: &isBundleDir) && isBundleDir.boolValue, "Missing directory \(TestRepoPaths.appBundleURL.path)")
        let bundleEnumerator = try #require(
            fm.enumerator(at: TestRepoPaths.appBundleURL, includingPropertiesForKeys: nil)
        )
        var bundleEntryCount = 0
        for case let url as URL in bundleEnumerator {
            bundleEntryCount += 1
            #expect(!Self.disallowedThirdPartyFiles.contains(url.lastPathComponent))
            #expect(url.pathExtension.lowercased() != "app")
        }
        #expect(bundleEntryCount > 0)
    }
}
