# TidalType E2E Suite Readiness (`TEST_READY.md`)

- **Target Repository:** `<repo-root>`
- **E2E Package:** `<repo-root>/e2e/Package.swift`
- **Test Framework:** `Swift Testing` (`import Testing`, `@Test`, `#expect`, `#require`) ONLY
- **Toolchain:** Apple Command Line Tools `Swift 6.4.2` (`arm64-apple-macosx27.0.0`, macOS 27.0.1, no Xcode)
- **Status:** `E2E-M4` Ready (M4 Behavioral Upgrade Applied) — **312** distinct `@Test` functions across Tiers 1–4 covering all `26/26` features (`F1`–`F26`), driving production `LayoutKit`, `LangEngine`, `KeyPipeline`, and `VoiceKit` (`GeminiLiveClient` + `VoiceTypingCoordinator`) with executable runner `e2e/scripts/run-e2e.sh` (`--xunit-output` XML accounting, `Skipped: 0` fail-closed enforcement, and automatic `-c release` `< 0.2 ms/keystroke` latency gate).

---

## Test Runner

Run the E2E suite using `<repo-root>/e2e/scripts/run-e2e.sh`:

```bash
# Compile E2E test target without executing
./e2e/scripts/run-e2e.sh --build-only

# Enumerate all registered tests and per-tier counts
./e2e/scripts/run-e2e.sh --list

# Run M0 baseline tests (116 tests; must exit 0)
./e2e/scripts/run-e2e.sh --m0

# Run LayoutKit + LangEngine tests (97 Debug tests + Release latency gate 1/1; must exit 0)
./e2e/scripts/run-e2e.sh --engine

# Run only the Release (-c release) sub-0.2ms corpus latency gate (1/1; must exit 0)
./e2e/scripts/run-e2e.sh --release

# Run a single tier (1, 2, 3, or 4; tier 4 also executes Release latency gate 1/1)
./e2e/scripts/run-e2e.sh --tier 4

# Run the complete 312-test Debug suite + Release latency gate 1/1
./e2e/scripts/run-e2e.sh --all
```

### Runner Options & Exit Codes

- `--scratch-path <dir>` can be passed with any mode (properly quoted for paths containing spaces) to isolate build products.
- `-h` / `--help` prints usage and exits `0`.
- Exit code `0`: all selected Debug tests (and Release latency gate when applicable) passed with exact `--xunit-output` accounting (`Passed + Failed + Skipped == Total`, `Skipped == 0`, matching anchored stdout `Test run with N tests in M suites passed/failed after ...`, and Release `Total == 1 && Passed == 1 && Failed == 0 && Skipped == 0`), printing `Mode: ... | Suites: ... | Total: ... | Passed: ... | Failed: ... | Skipped: ... | Exit: ...`.
- Non-zero exit code: build/test failure, any `<skipped/>` test on a gated run, Release latency gate failure or count mismatch, missing anchored stdout summary line when `Total > 0`, or `--xunit-output` count mismatch.
- Exit code `2`: invalid CLI flag, missing option argument, conflicting mode flags, or invalid `--tier` value.
- All logs and `--xunit-output` XML are captured inside an isolated `mktemp -d` directory cleaned via an `EXIT` trap; per-`<testcase>` elements are parsed via `python3` (`<failure>`/`<error>`/`<skipped>`) so Swift Testing reflection output or concurrent runs never drop test counts.
- In `Tier4TypingAndDictionaryScenarios.swift` (`f01_to_f06_t4_capsLockAndThresholdTuningAcrossMixedChatSession`), the full 5-iteration warmup and 3-burst `5,985`-keystroke corpus loop plus real `CorrectionDecider` decision checks execute in all builds, while `#expect(medianAvgMsPerKeystroke < 0.2)` is enforced under `#if !DEBUG` (automatically invoked by `--release`, `--engine`, `--tier 4`, and `--all`).

### Direct `swift test` Equivalents

```bash
swift build --package-path <repo-root>/e2e --build-tests
swift test --package-path <repo-root>/e2e list
swift test --package-path <repo-root>/e2e --filter "_m0_"
swift test --package-path <repo-root>/e2e --filter "Tier1LanguageEngineTests|Tier2LanguageEngineTests|Tier3EngineLayoutPairsTests|Tier4TypingAndDictionaryScenarios"
swift test -c release --package-path <repo-root>/e2e --filter "f01_to_f06_t4_capsLockAndThresholdTuningAcrossMixedChatSession"
swift test --package-path <repo-root>/e2e
```

---

## Coverage Summary

### Tier Thresholds (`N = 26` Features)

| Tier | Purpose | Threshold Formula | Minimum Required | Implemented Count |
|---|---|---|---:|---:|
| Tier 1 | Happy-path & core contracts | `>= 5 * N` (`>= 5` per feature) | 130 | **135** |
| Tier 2 | Boundary, edge-case & negative paths | `>= 5 * N` (`>= 5` per feature) | 130 | **132** |
| Tier 3 | Pairwise cross-feature combinations & linkage checks | `>= N` | 26 | **30** |
| Tier 4 | Real-world end-to-end workflows | `>= max(5, N / 2)` | 13 | **15** |
| **Total** | **Full E2E Regression Suite (`F1`–`F26`)** | `T1 + T2 + T3 + T4` | **299** | **312** |

### Behavioral vs. Linkage & Harness Classification (`L-09` Transparency Breakdown)

Tests are explicitly categorized so `nm` symbol probes and contract-harness checks are never overstated as full production runtime integration:

| Classification | T1 | T2 | T3 | T4 | Total | Scope & Status |
|---|---:|---:|---:|---:|---:|---|
| **(a) Live / behavioral tests active now** | 74 | 64 | 19 | 12 | **169** | Real production `LayoutKit`, `LangEngine`, `KeyPipelineController`, `CGEventTapHook`, `ReplacementRecoveryCoordinator`, `SelectionConverter`, `CorrectionUndoManager`, `PerAppRuleStore`, `VoiceTypingCoordinator`, `GeminiLiveClient` (over `NWListener` `MockGeminiLiveServer`), `TranscriptDiffer`, `SecretScrubber`, `SyntheticPCMFixture`, and `LiveSpikeCLI` behavioral execution |
| **(b) Linkage / binary symbol / static hygiene** | 55 | 40 | 11 | 3 | **109** | Fail-closed Mach-O `nm` (including demangled `ProcessProbe.demangledSymbols`), `strings`, `otool -L`, `plutil`, `codesign --verify --deep --strict`, `lipo`, entitlements, plist, and full-`Sources/` + `e2e/` emoji/secret/clean-room scans (`M-19`, `M-20`); `TidalTypeApp` UI shell behavioral tests live in `Tests/TidalTypeAppTests/` |
| **(c) Isolated dry-run / negative transport contract doubles** | 6 | 28 | 0 | 0 | **34** | Dry-run `VoiceTypingCoordinator()`, `MockGeminiLiveTransport` EOF contracts, and boundary unit doubles in Tier 1/2 (`H-11`, `H-12`, `H-13`, `M-18`, `M-19` resolved for all Tier 3/4 and live-client paths) |
| **Total** | **135** | **132** | **30** | **15** | **312** | `169 + 109 + 34 = 312` |

### Per-File Breakdown (`14` Test Files)

| File | Scope | `@Test` Count |
|---|---|---:|
| `Tier1/Tier1LanguageEngineTests.swift` | `F1`–`F8` | 42 |
| `Tier1/Tier1KeyPipelineTests.swift` | `F9`–`F17` | 46 |
| `Tier1/Tier1VoiceKitTests.swift` | `F18`–`F21` | 22 |
| `Tier1/Tier1AppAndHygieneTests.swift` | `F22`–`F26` | 25 |
| `Tier2/Tier2LanguageEngineTests.swift` | `F1`–`F8` | 40 |
| `Tier2/Tier2KeyPipelineTests.swift` | `F9`–`F17` | 45 |
| `Tier2/Tier2VoiceKitTests.swift` | `F18`–`F21` | 22 |
| `Tier2/Tier2AppAndHygieneTests.swift` | `F22`–`F26` | 25 |
| `Tier3/Tier3EngineLayoutPairsTests.swift` | `F1`–`F8` + `F24` pairs | 10 |
| `Tier3/Tier3KeyPipelinePairsTests.swift` | `F9`–`F17` pairs & linkage | 10 |
| `Tier3/Tier3VoiceAndAppPairsTests.swift` | `F18`–`F26` pairs & linkage | 10 |
| `Tier4/Tier4TypingAndDictionaryScenarios.swift` | Typing, dict & voice loopback workflows | 5 |
| `Tier4/Tier4VoiceAndPipelineScenarios.swift` | `KeyPipeline` + `VoiceKit` harnesses & linkage | 5 |
| `Tier4/Tier4AppPackagingAndSecurityScenarios.swift` | App shell, CLI, packaging & security | 5 |
| **Total** | **14 Suites** | **312** |

### Per-Tag Architectural Coverage (`312` `@Test`)

*(Tests exercising cross-milestone interactions may carry two milestone tags; `_m0_` function naming has strict 1:1 parity (`116/116`) with `.m0`.)*

| Tag | Architectural Count | Notes |
|---|---:|---|
| `.tier1` | 135 | Core contracts (`Tier1/*`) |
| `.tier2` | 132 | Boundaries & negative paths (`Tier2/*`) |
| `.tier3` | 30 | Pairwise combinations & linkage (`Tier3/*`) |
| `.tier4` | 15 | Real-world workflows & harnesses (`Tier4/*`) |
| `.m0` | 116 | Matches `--filter "_m0_"` 1:1 (`116/116` passing now) |
| `.m1` | 96 | `LayoutKit` + `LangEngine` (`96/96` passing now) |
| `.m2` | 80 | `KeyPipeline` (M2 landed and behaviorally wired across Tier 3/4) |
| `.m3` | 28 | `TidalTypeApp` shell & Services (M3 landed; UI shell behavioral tests in `Tests/TidalTypeAppTests/`) |
| `.m4` | 22 | `VoiceKit` live capture, WS client & PTT (M4 landed and behaviorally wired) |

---

## Verified Baseline (Current Live Repo Snapshot)

Observed on Apple M4 (`macOS 27.0.1`, CLT `Swift 6.4.2`) against the completed `M0`–`M4` codebase and freshly packaged `build/TidalType.app` (`make verify-app` exit `0`):

| Command | Suites | Total | Passed | Failed | Skipped | Release Gate | Exit | Assessment |
|---|---:|---:|---:|---:|---:|---|---:|---|
| `./e2e/scripts/run-e2e.sh --build-only` | - | - | - | - | - | - | `0` | Clean compile of `E2ETests` |
| `./e2e/scripts/run-e2e.sh --list` | 14 | 312 | - | - | - | - | `0` | `Tier1=135`, `Tier2=132`, `Tier3=30`, `Tier4=15` |
| `./e2e/scripts/run-e2e.sh --m0` | 11 | 116 | 116 | 0 | 0 | - | `0` | 100% pass on all M0 packaging, CLI, security & contract tests |
| `./e2e/scripts/run-e2e.sh --engine` | 4 | 97 | 97 | 0 | 0 | `1/1` (`0`) | `0` | 100% pass across Tiers 1–4 `LayoutKit` + `LangEngine` + `< 0.2 ms` Release gate |
| `./e2e/scripts/run-e2e.sh --release` | 1 | 1 | 1 | 0 | 0 | `1/1` (`0`) | `0` | Sub-0.2 ms/keystroke (`5,985` keystrokes) Release gate pass |
| `./e2e/scripts/run-e2e.sh --tier 1` | 4 | 135 | 135 | 0 | 0 | - | `0` | 100% pass across all Tier 1 core contract tests |
| `./e2e/scripts/run-e2e.sh --tier 2` | 4 | 132 | 132 | 0 | 0 | - | `0` | 100% pass across all Tier 2 boundary, edge & negative tests |
| `./e2e/scripts/run-e2e.sh --tier 3` | 3 | 30 | 30 | 0 | 0 | - | `0` | 100% pass across all Tier 3 cross-feature pairs |
| `./e2e/scripts/run-e2e.sh --tier 4` | 3 | 15 | 15 | 0 | 0 | `1/1` (`0`) | `0` | 100% pass across all Tier 4 workflows + `< 0.2 ms` Release gate |
| `./e2e/scripts/run-e2e.sh --all` | 14 | 312 | 312 | 0 | 0 | `1/1` (`0`) | `0` | Exact `312 + 0 = 312` (`Skipped: 0`) XML accounting + Release `1/1` |

---

## Feature Checklist

| Feature | Name | Milestone | T1 | T2 | T3p | T4 | Total | Readiness Status |
|---|---|---|---:|---:|---:|---:|---:|---|
| F1 | Incremental Weighted Trie Filter | M1 | 6 | 5 | 5 | 5 | 21 | Ready (`PASS` active) |
| F2 | Compound / Thai No-Space Suffix Composition | M1 | 5 | 5 | 2 | 2 | 14 | Ready (`PASS` active) |
| F3 | Keyboard-Adjacency Substitution Cost Model | M1 | 5 | 5 | 2 | 2 | 14 | Ready (`PASS` active) |
| F4 | Leading Open-Punctuation / Quote Handling | M1 | 5 | 5 | 2 | 2 | 14 | Ready (`PASS` active) |
| F5 | Prefix Whitelist (`prefix.en.txt`) | M1 | 5 | 5 | 2 | 2 | 14 | Ready (`PASS` active) |
| F6 | Auto-Learn, Staged Learning & Unlearn | M1 | 5 | 5 | 4 | 3 | 17 | Ready (`PASS` active) |
| F7 | Physical Keycode & Layout Translation | M1/M2 | 6 | 5 | 2 | 4 | 17 | Ready (`PASS` active) |
| F8 | Multi-Layout Data Model | M1 | 5 | 5 | 2 | 2 | 14 | Ready (`PASS` active) |
| F9 | CGEventTap Capture & Worker Thread | M2 | 5 | 5 | 4 | 3 | 17 | Ready (`PASS` active) |
| F10 | Tagged Synthetic Key Injection | M2 | 6 | 5 | 2 | 3 | 16 | Ready (`PASS` active) |
| F11 | Replacement Recovery State Machine | M2 | 5 | 5 | 2 | 2 | 14 | Ready (`PASS` active) |
| F12 | Input Source Switching (`TIS`) | M2 | 5 | 5 | 2 | 2 | 14 | Ready (`PASS` active) |
| F13 | Word Buffer & Key Classification | M2 | 5 | 5 | 2 | 2 | 14 | Ready (`PASS` active) |
| F14 | Mode Toggle & Manual Convert Hotkeys | M2 | 5 | 5 | 2 | 1 | 13 | Ready (`PASS` active) |
| F15 | Selection Conversion (Hotkey + macOS Service) | M2/M3 | 5 | 5 | 1 | 2 | 13 | Ready (`PASS` active; `NSServices` & shell tests in `TidalTypeAppTests`) |
| F16 | Correction Undo & Notification Actions | M2/M3 | 5 | 5 | 2 | 2 | 14 | Ready (`PASS` active; shell notification tests in `TidalTypeAppTests`) |
| F17 | Per-App Rules & Active App Tracking | M2 | 5 | 5 | 3 | 3 | 16 | Ready (`PASS` active) |
| F18 | Push-to-Talk Hotkey (Hold-to-Talk) | M4 | 5 | 5 | 2 | 2 | 14 | Ready (`PASS` active) |
| F19 | Live Audio Capture (`AVAudioEngine`) | M4 | 5 | 5 | 2 | 1 | 13 | Ready (`PASS` active) |
| F20 | Gemini Live WebSocket Client (`VoiceKit`) | M0/M4 | 6 | 6 | 4 | 4 | 20 | Ready (`PASS` active) |
| F21 | Real-Time `TranscriptDiffer` & Caret-Safe Injection | M4 | 6 | 6 | 3 | 3 | 18 | Ready (`PASS` active) |
| F22 | Menu Bar UI, Onboarding & Settings | M3 | 5 | 5 | 2 | 3 | 15 | Ready (`PASS` active; UI shell behavioral tests in `TidalTypeAppTests`) |
| F23 | Launch at Login & Sleep/Wake Recovery | M3 | 5 | 5 | 2 | 2 | 14 | Ready (`PASS` active; `SMAppService`/wake behavioral tests in `TidalTypeAppTests`) |
| F24 | User Dictionary Importer | M3 | 5 | 5 | 2 | 4 | 16 | Ready (`PASS` active; importer UI shell tests in `TidalTypeAppTests`) |
| F25 | Keychain API Key Storage & SwiftPM `.app` Packaging | M0/M3 | 5 | 5 | 1 | 5 | 16 | Ready (`PASS` active) |
| F26 | Clean-Room, Security, Zero-Emoji & Project Hygiene | M0/Final | 5 | 5 | 1 | 3 | 14 | Ready (`PASS` active; fail-closed scans cover `Sources/` and `e2e/`) |

---

## Hygiene & Compliance

- **Opaque-Box Compliance:** Zero `@testable import` declarations across all 14 E2E test files and 5 Support files.
- **Swift Testing Only:** Zero `import XCTest`, zero `@Test(arguments:)`, zero `#expect(true)`, and zero empty test stubs.
- **Clean-Room Boundaries:** Third-party applications untouched; zero `eng.txt`, `thai.txt`, or nested `.app` files in the repo or packaged bundle; `e2e/` never reads external user dictionary directories.
- **Credential & Secret Hygiene:** Zero `security` CLI calls, zero Keychain reads of `tidaltype.gemini-api-key`, zero credential-shaped literals (`AIza...`, `sk-...`, or PEM private keys); tests use `InMemoryKeychainStore` or isolated ephemeral probe service names and clearly fake dummy tokens.
- **Style Hygiene:** Zero Unicode emojis (`0x1F300...0x1FAFF`, `0x2600...0x27BF`, `0xFE0F`, `0x200D`) and zero AI-slop copy across all of `e2e/` (including `e2e/scripts/` and `e2e/*.md`) and verified app sources, enforced fail-closed by `Tier1/2AppAndHygieneTests` and `Tier4AppPackagingAndSecurityScenarios`.
- **Scope Integrity:** All `E2E-M4` edits confined strictly inside `<repo-root>/e2e/`.
