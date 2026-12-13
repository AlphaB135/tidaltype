#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="$ROOT_DIR/Resources/Wordlists"
mkdir -p "$OUT_DIR"

PYTHAINLP_COMMIT="269d0f9e940b71e1f4cfb8913cdef622d3bd378c"
ESDB_COMMIT="92f7c7b7943e0f51d29a267cb5f402d5ed78f28b"

PYTHAINLP_WORDS_RAW_SHA256="12bf4d04e8d59a8b235eb9e7ac59b18e5f4d56320f25e75e9c9f8f565543b481"
PYTHAINLP_LICENSE_SHA256="b40930bbcf80744c86c46a12bc9da056641d722716c378f5659b9e555ef833e1"
ESDB_MAKEFILE_SHA256="b438a08245dd2b37bb41b70826a12ce0a713cc25a362e0498fd27964a22a674f"
ESDB_COMBINE_SHA256="8fb665e0cf5a1a0b85c594e1197aed46b7ca22db5ad888f593c19235f4d7e024"
ESDB_MKLIST_SHA256="c330d164f97b22b57472437581685b68299e025e895102b9b832cfb0b2f71b60"
ESDB_COPYRIGHT_SHA256="9101b00a7d504f925073d1360c4745c58bd76329f163542ab01fb8de710ad96a"
OUT_WORDS_TH_SHA256="262f298ffe0957ccf3481866a8fef006111cc4fb6506f1d1ea7d715161e30472"
OUT_WORDS_EN_SHA256="ab52a6ff93d0298494decef3e5a6f09a90b252e836a680e17a7aae862b01a4d7"

verify_sha256() {
    local file_path="$1"
    local expected="$2"
    if [[ ! -f "$file_path" ]]; then
        echo "error: missing expected file $file_path" >&2
        exit 1
    fi
    local actual
    actual="$(shasum -a 256 "$file_path" | awk '{print $1}')"
    if [[ "$actual" != "$expected" ]]; then
        echo "error: SHA-256 mismatch for $file_path (expected $expected, got $actual)" >&2
        exit 1
    fi
}

VERIFY_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --verify-only)
            VERIFY_ONLY=1
            ;;
        *)
            echo "error: unknown argument '$arg'" >&2
            echo "usage: $0 [--verify-only]" >&2
            exit 1
            ;;
    esac
done

if [[ "$VERIFY_ONLY" == "1" ]]; then
    verify_sha256 "$OUT_DIR/words_th.txt" "$OUT_WORDS_TH_SHA256"
    verify_sha256 "$OUT_DIR/words_en.txt" "$OUT_WORDS_EN_SHA256"
    verify_sha256 "$OUT_DIR/LICENSE-PyThaiNLP-Apache-2.0.txt" "$PYTHAINLP_LICENSE_SHA256"
    if [[ ! -s "$OUT_DIR/prefix.en.txt" ]]; then
        echo "error: missing or empty $OUT_DIR/prefix.en.txt" >&2
        exit 1
    fi
    if [[ ! -s "$OUT_DIR/LICENSES.md" ]]; then
        echo "error: missing or empty $OUT_DIR/LICENSES.md" >&2
        exit 1
    fi
    echo "Verified wordlists and license digests in $OUT_DIR (PyThaiNLP@$PYTHAINLP_COMMIT, ESDB@$ESDB_COMMIT)"
    exit 0
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tidaltype-wordlists.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "Fetching PyThaiNLP words_th.txt and LICENSE at $PYTHAINLP_COMMIT..."
curl -fsSL -o "$WORK_DIR/words_th.raw.txt" \
    "https://raw.githubusercontent.com/PyThaiNLP/pythainlp/${PYTHAINLP_COMMIT}/pythainlp/corpus/words_th.txt"
curl -fsSL -o "$WORK_DIR/pythainlp_LICENSE.txt" \
    "https://raw.githubusercontent.com/PyThaiNLP/pythainlp/${PYTHAINLP_COMMIT}/LICENSE"

verify_sha256 "$WORK_DIR/words_th.raw.txt" "$PYTHAINLP_WORDS_RAW_SHA256"
verify_sha256 "$WORK_DIR/pythainlp_LICENSE.txt" "$PYTHAINLP_LICENSE_SHA256"

echo "Fetching en-wl/wordlist at pinned commit $ESDB_COMMIT..."
mkdir -p "$WORK_DIR/esdb"
(
    cd "$WORK_DIR/esdb"
    git init -q
    git fetch -q --depth 1 https://github.com/en-wl/wordlist.git "$ESDB_COMMIT"
    git checkout -q --detach FETCH_HEAD
    HEAD_SHA="$(git rev-parse HEAD)"
    if [[ "$HEAD_SHA" != "$ESDB_COMMIT" ]]; then
        echo "error: expected ESDB commit $ESDB_COMMIT, got $HEAD_SHA" >&2
        exit 1
    fi
)

verify_sha256 "$WORK_DIR/esdb/Makefile" "$ESDB_MAKEFILE_SHA256"
verify_sha256 "$WORK_DIR/esdb/combine.py" "$ESDB_COMBINE_SHA256"
verify_sha256 "$WORK_DIR/esdb/mk-list" "$ESDB_MKLIST_SHA256"
verify_sha256 "$WORK_DIR/esdb/Copyright" "$ESDB_COPYRIGHT_SHA256"

(
    cd "$WORK_DIR/esdb"
    make
    ./mk-list --accents=strip --encoding=utf-8 en_US 60 > "$WORK_DIR/words_en.raw.txt"
)

cp "$WORK_DIR/pythainlp_LICENSE.txt" "$OUT_DIR/LICENSE-PyThaiNLP-Apache-2.0.txt"

python3 - "$WORK_DIR/words_th.raw.txt" "$WORK_DIR/words_en.raw.txt" "$WORK_DIR/esdb/Copyright" "$OUT_DIR" <<'PY'
import re
import sys
from pathlib import Path

th_raw = Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
en_raw = Path(sys.argv[2]).read_text(encoding="utf-8").splitlines()
esdb_copyright_raw = Path(sys.argv[3]).read_text(encoding="utf-8")
out_dir = Path(sys.argv[4])

th_words = sorted({
    line.strip()
    for line in th_raw
    if line.strip() and not any(ch.isspace() for ch in line.strip())
})

en_words_set = set()
en_rx = re.compile(r"^[a-z]+(?:'[a-z]+)?$")
for line in en_raw:
    w = line.strip().replace("\u2019", "'").lower()
    if not en_rx.fullmatch(w):
        continue
    if len(w) == 1 and w not in ("a", "i"):
        continue
    en_words_set.add(w)
en_words = sorted(en_words_set)

if not th_words:
    raise SystemExit("error: generated words_th.txt is empty")
if not en_words:
    raise SystemExit("error: generated words_en.txt is empty")

(out_dir / "words_th.txt").write_text("\n".join(th_words) + "\n", encoding="utf-8")
(out_dir / "words_en.txt").write_text("\n".join(en_words) + "\n", encoding="utf-8")

prefix_file = out_dir / "prefix.en.txt"
if not prefix_file.exists():
    prefix_seed = [
        "# Clean-room English prefix whitelist (morphology seed; calibrated in M1)",
        "anti",
        "auto",
        "com",
        "con",
        "dis",
        "ex",
        "im",
        "in",
        "inter",
        "micro",
        "mis",
        "multi",
        "over",
        "pre",
        "pro",
        "re",
        "sub",
        "super",
        "trans",
        "un",
        "under",
    ]
    prefix_file.write_text("\n".join(prefix_seed) + "\n", encoding="utf-8")

esdb_notice = esdb_copyright_raw.split("===", 1)[0].strip()

licenses_md = f"""# Clean-Room Wordlist Licenses and Attribution

This directory contains clean-room open-source wordlists only. Zero proprietary or third-party application wordlists are used.

## Thai Wordlist (`words_th.txt`)
- **Source:** PyThaiNLP (`pythainlp/corpus/words_th.txt`)
- **URL:** https://github.com/PyThaiNLP/pythainlp
- **License:** Apache License, Version 2.0 (bundled in `LICENSE-PyThaiNLP-Apache-2.0.txt`; https://www.apache.org/licenses/LICENSE-2.0)

## English Wordlist (`words_en.txt`)
- **Source:** English Speller Database (ESDB / SCOWLv2), `en-wl/wordlist` branch `v2` (`mk-list --accents=strip --encoding=utf-8 en_US 60`)
- **URL:** https://github.com/en-wl/wordlist
- **Verbatim ESDB Copyright Notice (prior to `===`):**

```text
{esdb_notice}
```

## Prefix Whitelist (`prefix.en.txt`)
- **Source:** Clean-room TidalType English morphology prefix seed list (calibrated against the TidalType golden corpus in M1).
"""
(out_dir / "LICENSES.md").write_text(licenses_md, encoding="utf-8")

print(f"Generated words_th.txt: {len(th_words)} entries")
print(f"Generated words_en.txt: {len(en_words)} entries")
PY

verify_sha256 "$OUT_DIR/words_th.txt" "$OUT_WORDS_TH_SHA256"
verify_sha256 "$OUT_DIR/words_en.txt" "$OUT_WORDS_EN_SHA256"
verify_sha256 "$OUT_DIR/LICENSE-PyThaiNLP-Apache-2.0.txt" "$PYTHAINLP_LICENSE_SHA256"

echo "Wordlists written and verified in $OUT_DIR"
