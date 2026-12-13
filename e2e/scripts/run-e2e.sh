#!/usr/bin/env bash
set -uo pipefail

E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="all"
MODE_SET=0
TIER=""
SCRATCH_PATH=""
RELEASE_FILTER="f01_to_f06_t4_capsLockAndThresholdTuningAcrossMixedChatSession"

usage() {
    cat <<'EOF'
Usage: run-e2e.sh [OPTIONS]

Options:
  --all                 Run all E2E tests plus Release (-c release) latency gate (default)
  --build-only          Compile E2E tests without executing them
  --list                List registered E2E tests and per-tier counts
  --m0                  Run M0 baseline tests (--filter "_m0_")
  --engine              Run LayoutKit + LangEngine tests plus Release (-c release) latency gate
  --release             Run Release (-c release) sub-0.2ms latency gate test only
  --tier <1|2|3|4>      Run all tests in a specific tier (tier 4 also runs Release latency gate)
  --scratch-path <dir>  Pass isolated --scratch-path to swift build/test
  -h, --help            Show this help message and exit 0
EOF
}

set_mode() {
    local next_mode="$1"
    if [[ "$MODE_SET" -eq 1 ]]; then
        echo "Error: multiple execution modes specified (--$MODE and --$next_mode)." >&2
        exit 2
    fi
    MODE="$next_mode"
    MODE_SET=1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --all)
            set_mode "all"
            shift
            ;;
        --build-only)
            set_mode "build-only"
            shift
            ;;
        --list)
            set_mode "list"
            shift
            ;;
        --m0)
            set_mode "m0"
            shift
            ;;
        --engine)
            set_mode "engine"
            shift
            ;;
        --release)
            set_mode "release"
            shift
            ;;
        --tier)
            if [[ $# -lt 2 ]]; then
                echo "Error: --tier requires an argument (1, 2, 3, or 4)." >&2
                exit 2
            fi
            set_mode "tier"
            TIER="$2"
            case "$TIER" in
                1|2|3|4) ;;
                *)
                    echo "Error: invalid tier '$TIER'. Expected 1, 2, 3, or 4." >&2
                    exit 2
                    ;;
            esac
            shift 2
            ;;
        --scratch-path)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "Error: --scratch-path requires a directory argument." >&2
                exit 2
            fi
            SCRATCH_PATH="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: unknown argument '$1'." >&2
            usage >&2
            exit 2
            ;;
    esac
done

TMP_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

SCRATCH_ARGS=()
if [[ -n "$SCRATCH_PATH" ]]; then
    SCRATCH_ARGS=(--scratch-path "$SCRATCH_PATH")
fi

if [[ "$MODE" == "build-only" ]]; then
    BUILD_LOG="$TMP_DIR/build.log"
    swift build --package-path "$E2E_DIR" ${SCRATCH_ARGS[@]+"${SCRATCH_ARGS[@]}"} --build-tests 2>&1 | tee "$BUILD_LOG"
    BUILD_EXIT=${PIPESTATUS[0]}
    echo ""
    echo "=== E2E Summary ==="
    echo "Mode: build-only | Exit: $BUILD_EXIT"
    exit "$BUILD_EXIT"
fi

if [[ "$MODE" == "list" ]]; then
    LIST_LOG="$TMP_DIR/list.log"
    swift test --package-path "$E2E_DIR" ${SCRATCH_ARGS[@]+"${SCRATCH_ARGS[@]}"} list >"$LIST_LOG" 2>&1
    LIST_EXIT=$?
    if [[ "$LIST_EXIT" -ne 0 ]]; then
        cat "$LIST_LOG"
        echo ""
        echo "=== E2E Summary ==="
        echo "Mode: list | Exit: $LIST_EXIT"
        exit "$LIST_EXIT"
    fi

    TESTS_LIST="$(grep -E '^E2ETests\.' "$LIST_LOG" || true)"
    if [[ -n "$TESTS_LIST" ]]; then
        printf '%s\n' "$TESTS_LIST"
    fi

    TOTAL_COUNT="$(printf '%s\n' "$TESTS_LIST" | grep -cE '^E2ETests\.' || true)"
    T1_COUNT="$(printf '%s\n' "$TESTS_LIST" | grep -cE '^E2ETests\.Tier1' || true)"
    T2_COUNT="$(printf '%s\n' "$TESTS_LIST" | grep -cE '^E2ETests\.Tier2' || true)"
    T3_COUNT="$(printf '%s\n' "$TESTS_LIST" | grep -cE '^E2ETests\.Tier3' || true)"
    T4_COUNT="$(printf '%s\n' "$TESTS_LIST" | grep -cE '^E2ETests\.Tier4' || true)"

    echo ""
    echo "=== E2E Summary ==="
    echo "Mode: list | Total: $TOTAL_COUNT | Tier1: $T1_COUNT | Tier2: $T2_COUNT | Tier3: $T3_COUNT | Tier4: $T4_COUNT | Exit: 0"
    exit 0
fi

# Runs swift test, collects xUnit XML and log output, validates exact per-<testcase> accounting,
# and exports RUN_SUITES, RUN_TOTAL, RUN_PASSED, RUN_FAILED, RUN_SKIPPED, RUN_EXIT.
run_swift_test_phase() {
    local config="$1"
    local log_file="$2"
    local xunit_file="$3"
    shift 3

    local config_args=()
    if [[ "$config" == "release" ]]; then
        config_args=(-c release)
    fi

    swift test \
        ${config_args[@]+"${config_args[@]}"} \
        --package-path "$E2E_DIR" \
        ${SCRATCH_ARGS[@]+"${SCRATCH_ARGS[@]}"} \
        --xunit-output "$xunit_file" \
        "$@" 2>&1 | tee "$log_file"
    local test_exit=${PIPESTATUS[0]}

    local parsed
    parsed="$(python3 - "$xunit_file" "$log_file" "$test_exit" <<'PY'
import pathlib
import re
import sys
import xml.etree.ElementTree as ET

xunit_path = pathlib.Path(sys.argv[1])
log_path = pathlib.Path(sys.argv[2])
test_exit = int(sys.argv[3])

log_text = log_path.read_text(encoding="utf-8", errors="replace") if log_path.exists() else ""
clean_log = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", log_text).replace("\r", "\n")
run_matches = re.findall(
    r"^(?:[^A-Za-z0-9\r\n]+\s*)?Test run with (\d+) tests? in (\d+) suites? (?:passed|failed) after [0-9.]+ seconds?(?: with \d+ issues?)?\.\s*$",
    clean_log,
    flags=re.MULTILINE,
)
log_total = int(run_matches[-1][0]) if run_matches else None
log_suites = int(run_matches[-1][1]) if run_matches else 0

if not xunit_path.exists() or xunit_path.stat().st_size == 0:
    final_exit = test_exit if test_exit != 0 else 1
    if test_exit == 0:
        sys.stderr.write("Error: missing or empty xUnit XML output from swift test.\n")
    print(f"{log_suites} 0 0 0 0 {final_exit}")
    sys.exit(0)

try:
    tree = ET.parse(xunit_path)
    root = tree.getroot()
except Exception as exc:
    sys.stderr.write(f"Error: failed to parse xUnit XML ({xunit_path}): {exc}\n")
    final_exit = test_exit if test_exit != 0 else 1
    print(f"{log_suites} 0 0 0 0 {final_exit}")
    sys.exit(0)

testcases = root.findall(".//testcase")
total = len(testcases)
failed = sum(
    1 for tc in testcases
    if tc.find("failure") is not None or tc.find("error") is not None
)
skipped = sum(
    1 for tc in testcases
    if tc.find("skipped") is not None
)
passed = total - failed - skipped

accounting_ok = True
if passed + failed + skipped != total:
    sys.stderr.write(
        f"Error: xUnit accounting mismatch: passed={passed} failed={failed} skipped={skipped} total={total}\n"
    )
    accounting_ok = False
if total > 0 and log_total is None:
    sys.stderr.write(
        "Error: missing Swift Testing stdout summary line ('Test run with N tests in M suites passed/failed after ...').\n"
    )
    accounting_ok = False
if log_total is not None and log_total != total:
    sys.stderr.write(
        f"Error: xUnit testcase count ({total}) differs from stdout test run count ({log_total}).\n"
    )
    accounting_ok = False
if total == 0 and test_exit == 0:
    sys.stderr.write("Error: zero tests executed.\n")
    accounting_ok = False

final_exit = test_exit
if not accounting_ok and final_exit == 0:
    final_exit = 1
if failed > 0 and final_exit == 0:
    final_exit = 1
if skipped > 0:
    sys.stderr.write(
        f"Error: {skipped} skipped test(s) detected; skipped tests are rejected on gated runs.\n"
    )
    if final_exit == 0:
        final_exit = 1

print(f"{log_suites} {total} {passed} {failed} {skipped} {final_exit}")
PY
)"

    read -r RUN_SUITES RUN_TOTAL RUN_PASSED RUN_FAILED RUN_SKIPPED RUN_EXIT <<<"$parsed"
}

if [[ "$MODE" == "release" ]]; then
    REL_LOG="$TMP_DIR/release.log"
    REL_XUNIT="$TMP_DIR/release-xunit.xml"
    run_swift_test_phase "release" "$REL_LOG" "$REL_XUNIT" --filter "$RELEASE_FILTER"
    if [[ "$RUN_TOTAL" -ne 1 || "$RUN_PASSED" -ne 1 || "$RUN_FAILED" -ne 0 || "$RUN_SKIPPED" -ne 0 ]]; then
        echo "Error: Release latency gate must execute and pass exactly 1 test (Total=$RUN_TOTAL, Passed=$RUN_PASSED, Failed=$RUN_FAILED, Skipped=$RUN_SKIPPED)." >&2
        if [[ "$RUN_EXIT" -eq 0 ]]; then
            RUN_EXIT=1
        fi
    fi
    echo ""
    echo "=== E2E Summary ==="
    echo "Mode: release | Suites: $RUN_SUITES | Total: $RUN_TOTAL | Passed: $RUN_PASSED | Failed: $RUN_FAILED | Skipped: $RUN_SKIPPED | Exit: $RUN_EXIT"
    exit "$RUN_EXIT"
fi

FILTER_ARGS=()
MODE_LABEL="$MODE"
RUN_RELEASE_GATE=0
case "$MODE" in
    m0)
        FILTER_ARGS=(--filter "_m0_")
        ;;
    engine)
        FILTER_ARGS=(--filter "Tier1LanguageEngineTests|Tier2LanguageEngineTests|Tier3EngineLayoutPairsTests|Tier4TypingAndDictionaryScenarios")
        RUN_RELEASE_GATE=1
        ;;
    tier)
        MODE_LABEL="tier-$TIER"
        FILTER_ARGS=(--filter "E2ETests\.Tier${TIER}")
        if [[ "$TIER" == "4" ]]; then
            RUN_RELEASE_GATE=1
        fi
        ;;
    all)
        FILTER_ARGS=()
        RUN_RELEASE_GATE=1
        ;;
esac

DEBUG_LOG="$TMP_DIR/debug.log"
DEBUG_XUNIT="$TMP_DIR/debug-xunit.xml"
run_swift_test_phase "debug" "$DEBUG_LOG" "$DEBUG_XUNIT" ${FILTER_ARGS[@]+"${FILTER_ARGS[@]}"}
DEBUG_SUITES="$RUN_SUITES"
DEBUG_TOTAL="$RUN_TOTAL"
DEBUG_PASSED="$RUN_PASSED"
DEBUG_FAILED="$RUN_FAILED"
DEBUG_SKIPPED="$RUN_SKIPPED"
DEBUG_EXIT="$RUN_EXIT"

if [[ "$RUN_RELEASE_GATE" -eq 1 ]]; then
    echo ""
    echo "--- Running Release (-c release) Sub-0.2ms Latency Gate ---"
    REL_LOG="$TMP_DIR/release-gate.log"
    REL_XUNIT="$TMP_DIR/release-gate-xunit.xml"
    run_swift_test_phase "release" "$REL_LOG" "$REL_XUNIT" --filter "$RELEASE_FILTER"
    REL_SUITES="$RUN_SUITES"
    REL_TOTAL="$RUN_TOTAL"
    REL_PASSED="$RUN_PASSED"
    REL_FAILED="$RUN_FAILED"
    REL_SKIPPED="$RUN_SKIPPED"
    REL_EXIT="$RUN_EXIT"
    if [[ "$REL_TOTAL" -ne 1 || "$REL_PASSED" -ne 1 || "$REL_FAILED" -ne 0 || "$REL_SKIPPED" -ne 0 ]]; then
        echo "Error: Release latency gate must execute and pass exactly 1 test (Total=$REL_TOTAL, Passed=$REL_PASSED, Failed=$REL_FAILED, Skipped=$REL_SKIPPED)." >&2
        if [[ "$REL_EXIT" -eq 0 ]]; then
            REL_EXIT=1
        fi
    fi

    FINAL_EXIT=0
    if [[ "$DEBUG_EXIT" -ne 0 ]]; then
        FINAL_EXIT="$DEBUG_EXIT"
    elif [[ "$REL_EXIT" -ne 0 ]]; then
        FINAL_EXIT="$REL_EXIT"
    fi

    echo ""
    echo "=== E2E Summary ==="
    echo "Mode: $MODE_LABEL | Suites: $DEBUG_SUITES | Total: $DEBUG_TOTAL | Passed: $DEBUG_PASSED | Failed: $DEBUG_FAILED | Skipped: $DEBUG_SKIPPED | Exit: $DEBUG_EXIT"
    echo "=== E2E Release Latency Gate ==="
    echo "Mode: release | Suites: $REL_SUITES | Total: $REL_TOTAL | Passed: $REL_PASSED | Failed: $REL_FAILED | Skipped: $REL_SKIPPED | Exit: $REL_EXIT"
    echo "Overall Exit: $FINAL_EXIT"
    exit "$FINAL_EXIT"
fi

echo ""
echo "=== E2E Summary ==="
echo "Mode: $MODE_LABEL | Suites: $DEBUG_SUITES | Total: $DEBUG_TOTAL | Passed: $DEBUG_PASSED | Failed: $DEBUG_FAILED | Skipped: $DEBUG_SKIPPED | Exit: $DEBUG_EXIT"
exit "$DEBUG_EXIT"
