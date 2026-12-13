# TidalType E2E Test Infrastructure (`TEST_INFRA.md`)

## 1. Scope & Coverage Baseline (`N = 26`)

This test package (`<repo-root>/e2e`) provides an isolated, opaque-box Swift Testing suite covering all `N = 26` features (`F1`–`F26`) of TidalType across four progressive test tiers:

| Tier | Purpose | Threshold Formula | Minimum Required | Implemented |
|---|---|---|---:|---:|
| **Tier 1** | Happy-path & core functional contracts | `>= 5 * N` (`>= 5` per feature) | 130 | **135** (E2E-M1) |
| **Tier 2** | Boundary, edge-case & graceful negative paths | `>= 5 * N` (`>= 5` per feature) | 130 | **132** (E2E-M2) |
| **Tier 3** | Pairwise cross-feature interactions & linkage checks | `>= N` | 26 | **30** (E2E-M2) |
| **Tier 4** | End-to-end multi-feature application workflows | `>= max(5, N / 2)` | 13 | **15** (E2E-M3) |
| **Total** | Full E2E Regression Suite (`F1`–`F26`) | `T1 + T2 + T3 + T4` | **299** | **312** |

### Behavioral vs. Linkage & Harness Classification (`L-09` Transparency Breakdown)

Tests are explicitly categorized so `nm` symbol probes and contract-harness checks are never overstated as full production runtime integration:

| Classification | T1 | T2 | T3 | T4 | Total | Scope & Status |
|---|---:|---:|---:|---:|---:|---|
| **(a) Live / behavioral tests active now** | 74 | 64 | 19 | 12 | **169** | Real production `LayoutKit`, `LangEngine`, `KeyPipelineController`, `CGEventTapHook`, `ReplacementRecoveryCoordinator`, `SelectionConverter`, `CorrectionUndoManager`, `PerAppRuleStore`, `VoiceTypingCoordinator`, `GeminiLiveClient` (over `NWListener` `MockGeminiLiveServer`), `TranscriptDiffer`, `SecretScrubber`, `SyntheticPCMFixture`, and `LiveSpikeCLI` behavioral execution |
| **(b) Linkage / binary symbol / static hygiene** | 55 | 40 | 11 | 3 | **109** | Fail-closed Mach-O `nm` (including demangled `ProcessProbe.demangledSymbols`), `strings`, `otool -L`, `plutil`, `codesign --verify --deep --strict`, `lipo`, entitlements, plist, and full-`Sources/` + `e2e/` emoji/secret/clean-room scans (`M-19`, `M-20`); `TidalTypeApp` UI shell behavioral tests live in `Tests/TidalTypeAppTests/` |
| **(c) Isolated dry-run / negative transport contract doubles** | 6 | 28 | 0 | 0 | **34** | Dry-run `VoiceTypingCoordinator()`, `MockGeminiLiveTransport` EOF contracts, and boundary unit doubles in Tier 1/2 (`H-11`, `H-12`, `H-13`, `M-18`, `M-19` resolved for all Tier 3/4 and live-client paths) |
| **Total** | **135** | **132** | **30** | **15** | **312** | `169 + 109 + 34 = 312` |

## 2. Opaque-Box Package & Toolchain Architecture

- **Package Root:** `<repo-root>/e2e/Package.swift`
  - `// swift-tools-version: 6.2`, `platforms: [.macOS(.v15)]`.
  - Depends on parent package via `.package(name: "TidalType", path: "..")`.
  - Links public library products `LayoutKit`, `LangEngine`, `KeyPipeline`, and `VoiceKit`.
  - Passes Swift Testing CLT macro plugin flags (`-plugin-path /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing`) ONLY on `.testTarget(name: "E2ETests", ...)`.
- **Framework Mandate:** `Swift Testing` (`import Testing`, `@Test`, `#expect`, `#require`) ONLY. `XCTest.framework` is absent from Apple CLT `6.4.2` and MUST NEVER be imported.
- **Opaque-Box & Non-Interference Rules:**
  - Zero `@testable import` declarations — tests import `LayoutKit`, `LangEngine`, `KeyPipeline`, and `VoiceKit` strictly as an external consumer.
  - Zero edits to root `Package.swift`, `Sources/*`, `Tests/*Tests`, or `Resources/*`.
  - Zero `#expect(true)`, empty tests, tautological assertions, or `@Test(arguments:)` count inflation.
  - Zero emojis in code, test descriptions, comments, or fixtures.
- **Clean-Room & Secret Hygiene Rules:**
  - NEVER read, modify, or copy external third-party layout-switcher applications or their user dictionary files.
  - NEVER read, store, or print Bank's real Keychain Gemini API key (`service: "tidaltype.gemini-api-key"`, `account: "mac"`). Keychain tests use `InMemoryKeychainStore` or isolated probe service names.

## 3. Directory Layout & Support Utilities (`e2e/Tests/E2ETests/`)

```text
e2e/
├── Package.swift
├── TEST_INFRA.md
├── TEST_READY.md                                       # E2E-M4 Gate Deliverable
├── scripts/
│   └── run-e2e.sh                                      # E2E-M3 Executable Test Runner
└── Tests/
    └── E2ETests/
        ├── Support/
        │   ├── TestTags.swift                          # Swift Testing @Tag (.m0..m4, .tier1..tier4)
        │   ├── TestRepoPaths.swift                     # #filePath & active .xctest sibling path resolution
        │   ├── TempWorkspace.swift                     # Per-test isolated temp directories with defer cleanup
        │   ├── ProcessProbe.swift                      # Safe subprocess runner (plutil, codesign, otool, nm)
        │   └── TestDoubles.swift                       # Sendable doubles, SyntheticPCMFixture, MockGeminiLiveServer
        ├── Tier1/
        │   ├── Tier1LanguageEngineTests.swift          # F1-F8   (42 tests)
        │   ├── Tier1KeyPipelineTests.swift             # F9-F17  (46 tests)
        │   ├── Tier1VoiceKitTests.swift                # F18-F21 (22 tests)
        │   └── Tier1AppAndHygieneTests.swift           # F22-F26 (25 tests)
        ├── Tier2/
        │   ├── Tier2LanguageEngineTests.swift          # F1-F8   (40 tests)
        │   ├── Tier2KeyPipelineTests.swift             # F9-F17  (45 tests)
        │   ├── Tier2VoiceKitTests.swift                # F18-F21 (22 tests)
        │   └── Tier2AppAndHygieneTests.swift           # F22-F26 (25 tests)
        ├── Tier3/
        │   ├── Tier3EngineLayoutPairsTests.swift       # F1-F8+F24 pairs (10 tests)
        │   ├── Tier3KeyPipelinePairsTests.swift        # F9-F17 pairs    (10 tests)
        │   └── Tier3VoiceAndAppPairsTests.swift        # F18-F26 pairs   (10 tests)
        └── Tier4/
            ├── Tier4TypingAndDictionaryScenarios.swift # Typing, dict, loopback workflows (5 tests)
            ├── Tier4VoiceAndPipelineScenarios.swift    # KeyPipeline + VoiceKit workflows (5 tests)
            └── Tier4AppPackagingAndSecurityScenarios.swift # App, CLI, bundle & security  (5 tests)
```

### Support Doubles & Helpers (`Support/`)

| File | Symbol(s) | Purpose |
|---|---|---|
| `TestTags.swift` | `Tag.{m0,m1,m2,m3,m4,tier1,tier2,tier3,tier4}` | Milestone and tier traceability tags |
| `TestRepoPaths.swift` | `TestRepoPaths` | Resolves `<repo-root>`, `build/TidalType.app`, `e2e/.build/debug`, active `.xctest` bundle sibling `.o` paths (`--scratch-path` safe), `.build/debug/LiveSpikeCLI`, `Resources/Wordlists/`, `Packaging/`, `scripts/`, `docs/gemini-live-spike.md` |
| `TempWorkspace.swift` | `TempWorkspace` | Isolated temporary filesystem sandbox per test with automatic `defer` removal |
| `ProcessProbe.swift` | `ProcessProbe`, `ProcessOutput` | Subprocess execution with concurrent pipe draining, timeout, and Mach-O `.o` / binary `nm`, `swift-demangle` (`demangledSymbols`), & `strings` probes |
| `TestDoubles.swift` | `SpyTextInjector`, `MockInputSourceController`, `InMemoryKeychainStore`, `MockGeminiLiveTransport`, `FixedCharacterDistanceProvider` | Strict Swift 6.2 `Sendable` doubles implementing `LayoutKit`/`KeyPipeline`/`VoiceKit` protocols |
| `TestDoubles.swift` | `SyntheticPCMFixture` | Generates 16 kHz PCM16 LE mono `3,200`-byte 100 ms frames, 500 ms `16,000`-byte silence tails, and RIFF `FLLR`-chunk-aware WAVE fixtures |
| `TestDoubles.swift` | `MockGeminiLiveServer` | `NWListener` RFC 6455 loopback WebSocket server validating `x-goog-api-key`, `BidiGenerateContent` `setup`, `realtimeInput.audio`, `audioStreamEnd`, `1007` invalid model/mode/`customVocabulary > 1000`, `receivedCustomVocabularyCount`, malformed JSON resilience, and scripted `interimInputTranscription` / `inputTranscription` / `generationComplete` / `ACTIVITY_END` responses |

## 4. `swiftbuild` Paths & Verification Commands

- **Swift 6.4.2 CLT Output Paths:** Under Apple CLT `swiftbuild`, build products reside at:
  - Packaged app bundle: `<repo-root>/build/TidalType.app` (from `./scripts/bundle.sh` / `make verify-app`)
  - Root debug products symlink: `<repo-root>/.build/debug` -> `out/Products/Debug` (contains `LiveSpikeCLI`, `TidalTypeApp`, `*.o`, `lib*.a`)
  - E2E debug products symlink: `<repo-root>/e2e/.build/debug` -> `out/Products/Debug` (contains freshly compiled per-target object files `LayoutKit.o`, `LangEngine.o`, `KeyPipeline.o`, `VoiceKit.o`, plus `*.swiftmodule` and `E2ETests.xctest`; SwiftPM CLT `swiftbuild` does not emit `lib*.a` in `e2e/.build/debug`; `TestRepoPaths.objectFileURL(named:)` checks the active `.xctest` bundle sibling dir first so `--scratch-path` runs also resolve `.o` files)
- **Runner Script (`e2e/scripts/run-e2e.sh`):**
  - Uses `--xunit-output` into an isolated `mktemp -d` directory (`EXIT` trap cleanup), validates exact per-`<testcase>` XML counts (`Passed + Failed + Skipped == Total`, requiring an anchored stdout `Test run with N tests in M suites passed/failed after ...` line when `Total > 0`), rejects any `<skipped/>` (`Skipped > 0` exits non-zero on every gated run), enforces `Total == 1 && Passed == 1 && Failed == 0 && Skipped == 0` on `--release` and automatic Release latency gates, and prints `Skipped: <N>` in every test-run summary line (`Mode: ... | Suites: ... | Total: ... | Passed: ... | Failed: ... | Skipped: ... | Exit: ...`). Zero non-ASCII dingbat/emoji characters (`U+2714`/`U+2718` forbidden and guarded across all of `e2e/` including `e2e/scripts/`).
  - Build E2E test binary without running:
    `./e2e/scripts/run-e2e.sh --build-only`
  - List all registered Swift Testing tests (`312` across Tiers 1–4) with per-tier counts:
    `./e2e/scripts/run-e2e.sh --list`
  - Run all M0-scoped tests across Tiers 1–4 (`116` tests, strict `_m0_` / `.m0` parity):
    `./e2e/scripts/run-e2e.sh --m0`
  - Run all `LayoutKit` + `LangEngine` tests across Tiers 1–4 (`97` Debug tests + automatic `-c release` `< 0.2 ms/keystroke` latency gate `1/1`):
    `./e2e/scripts/run-e2e.sh --engine`
  - Run only the Release (`-c release`) sub-0.2 ms/keystroke latency gate (`1/1`):
    `./e2e/scripts/run-e2e.sh --release`
  - Run a single tier (`1`, `2`, `3`, or `4`; `--tier 4` also automatically executes the `-c release` latency gate `1/1`):
    `./e2e/scripts/run-e2e.sh --tier 4`
  - Run full E2E suite (`312` Debug tests + automatic `-c release` latency gate `1/1`):
    `./e2e/scripts/run-e2e.sh --all`
  - Isolate build artifacts via `--scratch-path <dir>` (properly quoted for paths with spaces, supported with all modes), or show usage with `-h` / `--help` (`exit 0`; invalid args/tier exit `2`).
- **Release Latency Gate (`#if !DEBUG`):**
  - `Tier4TypingAndDictionaryScenarios.swift` (`f01_to_f06_t4_capsLockAndThresholdTuningAcrossMixedChatSession`) always executes the full 5-iteration warmup and 3-burst `5,985`-keystroke corpus loop with real `CorrectionDecider` decision assertions (`"l;ylfu"` -> `"สวัสดี"`, `"hello"` -> `.none`) in both Debug and Release; the strict `< 0.2 ms/keystroke` assertion is enforced under `#if !DEBUG` so Debug `-Onone` host contention never causes false flakes while `-c release` enforces the `< 0.2 ms` SLA automatically in `--release`, `--engine`, `--tier 4`, and `--all`.
- **Direct `swift` Equivalents:**
  - `swift build --package-path <repo-root>/e2e --build-tests`
  - `swift test --package-path <repo-root>/e2e list`
  - `swift test --package-path <repo-root>/e2e --filter "_m0_"` (`116` tests)
  - `swift test --package-path <repo-root>/e2e --filter "Tier1LanguageEngineTests|Tier2LanguageEngineTests|Tier3EngineLayoutPairsTests|Tier4TypingAndDictionaryScenarios"` (`97` tests)
  - `swift test -c release --package-path <repo-root>/e2e --filter "f01_to_f06_t4_capsLockAndThresholdTuningAcrossMixedChatSession"` (`1` Release latency gate test)
  - `swift test --package-path <repo-root>/e2e` (`312` tests)

## 5. Progressive Testability Rules, Pass/Fail Semantics & Open Tracked Notes

1. **Channel Hierarchy (Simplest Viable Channel):**
   - **Channel 1 — Pure Swift API:** `LayoutMapper`, `TrieFilter`, `CorrectionDecider`, `EngineConfig`, `WordlistLoader`, `UserDictionary`, `TranscriptDiffer`, `SecretScrubber`.
   - **Channel 2 — Bundle, Resource & Mach-O Probes:** `build/TidalType.app` (`Info.plist`, `plutil -lint`, `codesign --verify --deep --strict`, `otool -L`, `nm`), `Resources/Wordlists/*`, `Packaging/*`, `docs/gemini-live-spike.md`, `.build/debug/LiveSpikeCLI`.
   - **Channel 3 — Protocol-Injected Doubles & Loopback WS:** `TextInjecting`, `InputSourceControlling`, `KeychainStoring`, `GeminiLiveTransport`, and `MockGeminiLiveServer` (`NWListener`).
   - **Channel 4 — TCC / Live Hardware Smoke (Opt-In):** Interactive `CGEventTapCreate`, live `TISSelectInputSource`, `AVAudioEngine` mic input, or live Gemini API requests are excluded from automated headless runs.
2. **Authentic Pass/Fail Discipline:**
   - Tests tagged `_m0_` verify M0 deliverables and MUST pass (`exit 0`) immediately.
   - Tests targeting M1–M4 runtime behaviors bind strictly to existing public symbols and bundle/binary contracts so `swift build --package-path e2e --build-tests` compiles cleanly (`exit 0`) while assertions fail truthfully until M2–M4 implement those behaviors.
3. **Tracked M1 / Final Milestone Note (Outside `e2e/`):**
   - The `Sources/LangEngine/TrieFilter.swift` compressed single-word suffix `maxDepth`/`maxInsertDelete` bypass identified during `E2E-M2` Challenger Challenge 2 was resolved in commit `7155835cfe` (`if sDepth > maxDepthLimit { break }`) and independently verified across 5 `EngineConfig` variants in Final Milestone Phase 2 (`0` mismatches).

## 6. Feature Traceability Matrix (`F1`–`F26`, `N = 26`)

*(Note: Tier 3 values represent pairwise test participation counts across 30 distinct Tier 3 `@Test` functions; Tier 4 values represent scenario participation counts across 15 distinct Tier 4 `@Test` functions.)*

| Feature | Name | Primary Milestone | Tier 1 (E2E-M1) | Tier 2 (E2E-M2) | Tier 3 Pairs (E2E-M2) | Tier 4 (E2E-M3) | Total |
|---|---|---|---:|---:|---:|---:|---:|
| F1 | Incremental Weighted Trie Filter | M1 | 6 | 5 | 5 | 5 | 21 |
| F2 | Compound / Thai No-Space Suffix Composition | M1 | 5 | 5 | 2 | 2 | 14 |
| F3 | Keyboard-Adjacency Substitution Cost Model | M1 | 5 | 5 | 2 | 2 | 14 |
| F4 | Leading Open-Punctuation / Quote Handling | M1 | 5 | 5 | 2 | 2 | 14 |
| F5 | Prefix Whitelist (`prefix.en.txt`) | M1 | 5 | 5 | 2 | 2 | 14 |
| F6 | Auto-Learn, Staged Learning & Unlearn | M1 | 5 | 5 | 4 | 3 | 17 |
| F7 | Physical Keycode & Layout Translation | M1/M2 | 6 | 5 | 2 | 4 | 17 |
| F8 | Multi-Layout Data Model | M1 | 5 | 5 | 2 | 2 | 14 |
| F9 | CGEventTap Capture & Worker Thread | M2 | 5 | 5 | 4 | 3 | 17 |
| F10 | Tagged Synthetic Key Injection | M2 | 6 | 5 | 2 | 3 | 16 |
| F11 | Replacement Recovery State Machine | M2 | 5 | 5 | 2 | 2 | 14 |
| F12 | Input Source Switching (`TIS`) | M2 | 5 | 5 | 2 | 2 | 14 |
| F13 | Word Buffer & Key Classification | M2 | 5 | 5 | 2 | 2 | 14 |
| F14 | Mode Toggle & Manual Convert Hotkeys | M2 | 5 | 5 | 2 | 1 | 13 |
| F15 | Selection Conversion (Hotkey + macOS Service) | M2/M3 | 5 | 5 | 1 | 2 | 13 |
| F16 | Correction Undo & Notification Actions | M2/M3 | 5 | 5 | 2 | 2 | 14 |
| F17 | Per-App Rules & Active App Tracking | M2 | 5 | 5 | 3 | 3 | 16 |
| F18 | Push-to-Talk Hotkey (Hold-to-Talk) | M4 | 5 | 5 | 2 | 2 | 14 |
| F19 | Live Audio Capture (`AVAudioEngine`) | M4 | 5 | 5 | 2 | 1 | 13 |
| F20 | Gemini Live WebSocket Client (`VoiceKit`) | M0/M4 | 6 | 6 | 4 | 4 | 20 |
| F21 | Real-Time `TranscriptDiffer` & Caret-Safe Injection | M4 | 6 | 6 | 3 | 3 | 18 |
| F22 | Menu Bar UI, Onboarding & Settings | M3 | 5 | 5 | 2 | 3 | 15 |
| F23 | Launch at Login & Sleep/Wake Recovery | M3 | 5 | 5 | 2 | 2 | 14 |
| F24 | User Dictionary Importer | M3 | 5 | 5 | 2 | 4 | 16 |
| F25 | Keychain API Key Storage & SwiftPM `.app` Packaging | M0/M3 | 5 | 5 | 1 | 5 | 16 |
| F26 | Clean-Room, Security, Zero-Emoji & Project Hygiene | M0/Final | 5 | 5 | 1 | 3 | 14 |
| **Suite Totals** | **26 Features (`N = 26`)** | **M0–Final** | **135** | **132** | **30 tests (60 pairs)** | **15 tests** | **312 distinct `@Test`** |

## 7. Tier 3 Cross-Feature Pairwise Matrix (30 Tests)

| # | Pair | Test Function | Tags | Interaction Scope | Verified Status (M0–M4) |
|---:|---|---|---|---|---|
| 1 | `F1+F3` | `f01_f03_trieFilterUsesKeyboardAdjacencyToRankCloseMatch` | `.m1, .tier3` | Adjacency cost ranking in `TrieFilter` & `CorrectionDecider` | PASS |
| 2 | `F1+F2` | `f01_f02_incrementalTrieCompoundComposesAndBacktracksViaRemoveLast` | `.m1, .tier3` | Compound `tryCompose` + `removeLast` + `CorrectionDecider` | PASS |
| 3 | `F1+F4` | `f01_f04_leadingQuoteZeroDeletePropagatesThroughCorrectionDecider` | `.m1, .tier3` | Index-0 quote zero-delete through `CorrectionDecider` | PASS |
| 4 | `F1+F5` | `f01_f05_prefixWhitelistSuppressesMidWordButYieldsAtWordBoundary` | `.m1, .tier3` | Prefix whitelist mid-word vs boundary override | PASS |
| 5 | `F1+F6` | `f01_f06_stagedUserDictCommitAndTrieLearnReplayActiveBuffer` | `.m1, .tier3` | `UserDictionary` staged commit + `TrieFilter.learnWord` replay | PASS |
| 6 | `F2+F7` | `f02_f07_layoutMapperTranslatesUnspacedQwertyIntoThaiCompound` | `.m1, .tier3` | `LayoutMapper` translation into Thai compound `TrieFilter` | PASS |
| 7 | `F3+F8` | `f03_f08_distanceModelDerivesAdjacencyFromSpecificLayoutCoords` | `.m1, .tier3` | `KeyboardDistanceModel` adjacency across Dvorak/Pattachote | PASS |
| 8 | `F4+F5` | `f04_f05_leadingOpenParenPreservesPrefixWhitelistSuppression` | `.m1, .tier3` | Leading open-paren strip + prefix whitelist check | PASS |
| 9 | `F6+F24` | `f06_f24_userDictImportFeedsTrieAndPersistsUnlearnReadOnlySource` | `.m1, .tier3` | `WordlistLoader` import -> `UserDictionary` -> `TrieFilter` + unlearn | PASS |
| 10 | `F7+F8` | `f07_f08_crossLayoutKeycodeAndCapsInvertAcrossAllFourLayouts` | `.m1, .tier3` | Cross-layout `keyCode` mapping + CapsLock `invertAlphaShift` | PASS |
| 11 | `F9+F10` | `f09_f10_eventTapFiltersSelfTaggedSyntheticEvents` | `.m2, .tier3` | Linkage smoke (`KeyPipeline.o`: `CGEventTapCreate` + `CGEventSourceSetUserData` + tag filter) | PASS |
| 12 | `F9+F11` | `f09_f11_eventTapBuffersConcurrentKeysDuringReplacementRecovery` | `.m2, .tier3` | Linkage smoke (`KeyPipeline.o`: tap + `ReplacementRecovery` + `CGEventPost`) | PASS |
| 13 | `F9+F12` | `f09_f12_eventTapCoordinatesMainThreadTISSwitchFiltering` | `.m2, .tier3` | `KeyPipelineController` + linkage smoke (`CGEventTapCreate`, `TISSelectInputSource`) | PASS |
| 14 | `F10+F21` | `f10_f21_voiceDiffInjectionUsesTaggedUnicodeEvents` | `.m2, .m4, .tier3` | `TranscriptDiffer` double + linkage smoke (`KeyPipeline.o` + `VoiceKit.o`) | PASS |
| 15 | `F11+F13` | `f11_f13_wordBufferScalarCountDrivesReplacementBackspaces` | `.m2, .tier3` | Scalar-count contract + linkage smoke (`UCKeyTranslate`, `CGEventPost`) | PASS |
| 16 | `F12+F16` | `f12_f16_undoRevertsBothTextAndInputSourceState` | `.m2, .tier3` | `MockInputSourceController` revert contract + linkage smoke (`TIS`, `unlearnWord`) | PASS |
| 17 | `F13+F14` | `f13_f14_manualConvertHotkeyActsOnBufferedKeystrokes` | `.m2, .tier3` | Linkage smoke (`KeyPipeline.o`: manual convert + `UCKeyTranslate` + hotkey) | PASS |
| 18 | `F14+F17` | `f14_f17_perAppRuleOverridesModeTogglePerBundleID` | `.m2, .tier3` | Linkage smoke (`KeyPipeline.o`: `CorrectionMode` + `NSWorkspace`/`bundleIdentifier`) | PASS |
| 19 | `F15+F17` | `f15_f17_selectionConversionWorksWithPerAppRulesActive` | `.m2, .m3, .tier3` | Linkage smoke (`TidalType.app` AX selection + `KeyPipeline.o` per-app symbols) | PASS |
| 20 | `F16+F6` | `f16_f06_undoTriggersUnlearnAndBlocksRepeatAutoSwitch` | `.m2, .tier3` | `TrieFilter.unlearnWord` contract + linkage smoke (`KeyPipeline.o` undo) | PASS |
| 21 | `F18+F19` | `f18_f19_pushToTalkStartsAudioCaptureAndFlushesAudioStreamEnd` | `.m4, .tier3` | PTT callback harness + `VoiceKit.o` linkage (`AVAudioEngine`, `audioStreamEnd`) | PASS |
| 22 | `F18+F20` | `f18_f20_pushToTalkLifecycleDrivesGeminiLiveClientStream` | `.m4, .tier3` | Linkage smoke (`VoiceKit.o`: `GeminiLiveClient`, `audioStreamEnd`) | PASS |
| 23 | `F19+F20` | `f19_f20_m0_riffWavePCMFramesStreamOverGeminiLiveLoopback` | `.m0, .tier3` | RIFF WAVE `FLLR` PCM extraction -> `MockGeminiLiveServer` loopback harness | PASS |
| 24 | `F20+F6` | `f20_f06_userDictionaryFeeds1000TermCustomVocabularyToGeminiLive` | `.m4, .tier3` | `UserDictionary.allWords(limit: 1000)` contract + `VoiceKit.o` linkage | PASS |
| 25 | `F20+F21` | `f20_f21_m0_loopbackGeminiRevisionsDriveTranscriptDifferToSpy` | `.m0, .tier3` | `MockGeminiLiveServer` loopback harness -> `TranscriptDiffer` -> `SpyTextInjector` | PASS |
| 26 | `F21+F17` | `f21_f17_perAppPasteboardFallbackOverridesLiveDiffOnRelease` | `.m4, .tier3` | Linkage smoke (`VoiceKit.o` + `KeyPipeline.o`: `pasteboardOnRelease` / `NSPasteboard`) | PASS |
| 27 | `F22+F23` | `f22_f23_settingsOnboardingWiresLaunchAtLoginAndWakeRecovery` | `.m3, .tier3` | Linkage smoke (`TidalType.app`: SwiftUI + `SMAppService` + wake recovery) | PASS |
| 28 | `F23+F9` | `f23_f09_sleepWakeAndTapTimeoutReenableCGEventTap` | `.m2, .m3, .tier3` | Linkage smoke (`TidalType.app` sleep/wake + `KeyPipeline.o` `CGEventTapEnable`) | PASS |
| 29 | `F24+F22` | `f24_f22_settingsWordlistUIWiresUserDictImporter` | `.m3, .tier3` | Linkage smoke (`TidalType.app`: wordlist UI + `user.{en,th}.txt` strings) | PASS |
| 30 | `F25+F26` | `f25_f26_m0_codesignedBundleAndKeychainStayCleanRoomAndRedacted` | `.m0, .tier3` | Codesigned `.app` + clean-room wordlists + Keychain/scrubber hygiene | PASS |

## 8. Tier 4 Real-World Application Scenarios (15 Tests)

| # | Workflow | Features Covered | Test Function | Tags | Verified Status (M0–M4) |
|---:|---|---|---|---|---|
| 1 | Bilingual developer paragraph typing with real wordlists & noise guards | `F1, F3, F5, F7` | `f01_f03_f05_f07_t4_bilingualParagraphTypingWithRealWordlists` | `.m1, .tier4` | PASS |
| 2 | Quoted Thai compound typing, `removeLast` recovery & 4-layout round-trip | `F1, F2, F4, F7, F8` | `f01_f02_f04_f07_f08_t4_quotedThaiCompoundTypingWithBackspaceAndMultiLayout` | `.m1, .tier4` | PASS |
| 3 | User dictionary import, staged commit, `#hashtag` persistence & undo unlearn | `F1, F6, F7, F24` | `f01_f06_f07_f24_t4_userDictionaryLearnStageHashtagUnlearnAndImportWorkflow` | `.m1, .tier4` | PASS |
| 4 | CapsLock inversion, quoted prefix whitelist, threshold tuning & `-c release` `<0.2ms` corpus latency | `F1, F2, F3, F4, F5, F6` | `f01_to_f06_t4_capsLockAndThresholdTuningAcrossMixedChatSession` | `.m1, .tier4` | PASS (`-c release` `<0.2ms` + Debug functional) |
| 5 | Voice `customVocabulary` (`1000` terms) loopback -> `TranscriptDiffer` -> `SpyTextInjector` | `F6, F20, F21, F25` | `f06_f20_f21_f25_m0_voiceCustomVocabLoopbackAndTranscriptDiffSession` | `.m0, .tier4` | PASS |
| 6 | `KeyPipeline` lifecycle double harness & `KeyPipeline.o` tap-to-TIS linkage smoke | `F9, F10, F11, F12, F13` | `f09_f10_f11_f12_f13_t4_typingCorrectionLifecycleTapToTISSync` | `.m2, .tier4` | PASS |
| 7 | Manual convert, undo & per-app double harness + AX selection linkage smoke | `F10, F14, F15, F16, F17` | `f10_f14_f15_f16_f17_t4_manualConvertSelectionUndoAndPerAppRuleFlow` | `.m2, .tier4` | PASS |
| 8 | PTT voice loopback harness (`TranscriptDiffer`, Keychain double) + `VoiceKit.o` linkage | `F18, F19, F20, F21, F25` | `f18_f19_f20_f21_f25_t4_pushToTalkVoiceSessionAudioCaptureToLiveInjection` | `.m4, .tier4` | PASS |
| 9 | Voice interim loopback harness, pasteboard double fallback & tap/per-app linkage | `F9, F10, F17, F18, F21` | `f09_f10_f17_f18_f21_t4_voiceInterimRevisionPasteboardFallbackAndTapNonInterference` | `.m4, .tier4` | PASS |
| 10 | Malformed WebSocket loopback harness, EOF transport double & recovery/reconnect linkage | `F11, F12, F13, F16, F20` | `f11_f12_f13_f16_f20_t4_concurrentKeystrokeRecoveryAndMalformedWSResilience` | `.m2, .m4, .tier4` | PASS |
| 11 | `TidalTypeApp` shell linkage smoke (SwiftUI onboarding/settings, `NSServices`, `SMAppService` & importer) | `F15, F22, F23, F24` | `f15_f22_f23_f24_t4_appOnboardingSettingsServiceAndImporterShell` | `.m3, .tier4` | PASS |
| 12 | `TidalTypeApp` sleep/wake observers, per-app workspace tracking & tap timeout recovery linkage smoke | `F9, F17, F22, F23` | `f09_f17_f22_f23_t4_appSleepWakeAndTapTimeoutRecoveryIntegration` | `.m3, .tier4` | PASS |
| 13 | `LiveSpikeCLI` binary contract, `docs/gemini-live-spike.md` & `1007` schema alignment | `F20, F25, F26` | `f20_f25_f26_m0_liveSpikeCLIContractAndDocWireSchemaAlignment` | `.m0, .tier4` | PASS |
| 14 | Packaged `TidalType.app` codesign, entitlements, clean-room, zero-emoji & zero-slop audit | `F22, F24, F25, F26` | `f22_f24_f25_f26_m0_packagedAppCleanRoomBundleAndZeroSlopAudit` | `.m0, .tier4` | PASS |
| 15 | Cold-start from bundled app wordlists + user dicts to layout-switching parity | `F1, F7, F8, F24, F25, F26` | `f01_f07_f08_f24_f25_f26_m0_coldStartBundledWordlistsToCleanRoomAppParity` | `.m0, .tier4` | PASS |
