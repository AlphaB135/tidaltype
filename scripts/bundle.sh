#!/usr/bin/env bash
set -euo pipefail

DEV_SIGN=0
for arg in "$@"; do
    case "$arg" in
        --dev)
            DEV_SIGN=1
            ;;
        *)
            echo "error: unknown argument '$arg'" >&2
            echo "usage: $0 [--dev]" >&2
            exit 1
            ;;
    esac
done

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="${VERSION:-0.1.0}"
BUILD_NUM="${BUILD_NUM:-1}"
CONFIGURATION="${CONFIGURATION:-release}"
BUILD_DIR="$ROOT_DIR/build"
APP_DIR="$BUILD_DIR/TidalType.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

if [[ -L "$BUILD_DIR" ]]; then
    echo "error: refusing symlinked build directory at $BUILD_DIR" >&2
    exit 1
fi
mkdir -p "$BUILD_DIR"
REAL_ROOT="$(cd "$ROOT_DIR" && pwd -P)"
REAL_BUILD="$(cd "$BUILD_DIR" && pwd -P)"
if [[ "$REAL_BUILD" != "$REAL_ROOT/build" ]]; then
    echo "error: build directory resolves outside repository ($REAL_BUILD)" >&2
    exit 1
fi
if [[ -L "$APP_DIR" ]]; then
    echo "error: refusing symlinked app bundle at $APP_DIR" >&2
    exit 1
fi

SIGN_ID="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -q '"TidalType Dev"'; then
        SIGN_ID="TidalType Dev"
    elif [[ "$DEV_SIGN" == "1" ]]; then
        SIGN_ID="-"
    else
        echo "error: no codesigning identity found (set CODESIGN_IDENTITY, run ./scripts/create-dev-cert.sh, or pass --dev for ad-hoc local signing)" >&2
        exit 1
    fi
fi

swift build -c "$CONFIGURATION" --product TidalTypeApp
BIN_PATH="$(swift build -c "$CONFIGURATION" --show-bin-path)"
BIN_FILE="$BIN_PATH/TidalTypeApp"

if [[ ! -x "$BIN_FILE" ]]; then
    echo "error: built binary not found at $BIN_FILE" >&2
    exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR/Wordlists"

cp "$BIN_FILE" "$MACOS_DIR/TidalTypeApp"
chmod +x "$MACOS_DIR/TidalTypeApp"

sed -e "s/__VERSION__/$VERSION/g" -e "s/__BUILD__/$BUILD_NUM/g" \
    "$ROOT_DIR/Packaging/Info.plist.template" > "$CONTENTS_DIR/Info.plist"
plutil -lint "$CONTENTS_DIR/Info.plist" >/dev/null

if [[ -d "$ROOT_DIR/Resources/Wordlists" ]]; then
    cp -R "$ROOT_DIR/Resources/Wordlists/"* "$RESOURCES_DIR/Wordlists/"
fi

if [[ -f "$ROOT_DIR/Packaging/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/Packaging/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi

if [[ -d "$ROOT_DIR/Resources/Icons/MenuBar" ]]; then
    mkdir -p "$RESOURCES_DIR/Icons/MenuBar"
    cp "$ROOT_DIR/Resources/Icons/MenuBar/"*.png "$RESOURCES_DIR/Icons/MenuBar/"
fi

# Sign nested Mach-O/frameworks inside-out without --deep; enable hardened runtime for non-ad-hoc builds.
SIGN_ARGS=(--force --sign "$SIGN_ID")
if [[ "$SIGN_ID" != "-" && "$DEV_SIGN" != "1" && "${HARDENED_RUNTIME:-1}" != "0" ]]; then
    SIGN_ARGS+=(-o runtime)
fi

while IFS= read -r -d '' nested_item; do
    codesign "${SIGN_ARGS[@]}" "$nested_item"
done < <(find "$CONTENTS_DIR" \( -name "*.dylib" -o -name "*.so" -o -name "*.framework" \) -print0 2>/dev/null)

codesign "${SIGN_ARGS[@]}" --entitlements "$ROOT_DIR/Packaging/TidalType.entitlements" "$MACOS_DIR/TidalTypeApp"
codesign "${SIGN_ARGS[@]}" --entitlements "$ROOT_DIR/Packaging/TidalType.entitlements" "$APP_DIR"
codesign --verify --deep --strict --verbose=2 "$APP_DIR"
echo "Packaged: $APP_DIR (identity=$SIGN_ID)"
