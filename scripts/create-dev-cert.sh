#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${CERT_NAME:-TidalType Dev}"
KEYCHAIN="${KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

if security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "\"$CERT_NAME\""; then
    echo "Identity '$CERT_NAME' already exists in $KEYCHAIN."
    exit 0
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tidaltype-cert.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/codesign.cnf" <<EOF
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_codesign
prompt = no

[req_distinguished_name]
CN = $CERT_NAME

[v3_codesign]
keyUsage = digitalSignature
extendedKeyUsage = codeSigning
basicConstraints = CA:false
EOF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP_DIR/dev.key" \
    -out "$TMP_DIR/dev.crt" \
    -days 3650 \
    -config "$TMP_DIR/codesign.cnf"

P12_PASS="tidaltype-dev-import"
/usr/bin/openssl pkcs12 -export \
    -out "$TMP_DIR/dev.p12" \
    -inkey "$TMP_DIR/dev.key" \
    -in "$TMP_DIR/dev.crt" \
    -passout "pass:$P12_PASS"

security import "$TMP_DIR/dev.p12" -k "$KEYCHAIN" -P "$P12_PASS" -T /usr/bin/codesign
echo "Imported '$CERT_NAME' into $KEYCHAIN."
echo "Next: trust '$CERT_NAME' for Code Signing in Keychain Access (or run interactively):"
echo "  security add-trusted-cert -r trustRoot -p codeSign -k \"$KEYCHAIN\" <cert>"
if [[ -t 0 ]]; then
    read -r -p "Attempt interactive trust prompt now? [y/N] " ans
    if [[ "$ans" =~ ^[Yy]$ ]]; then
        security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP_DIR/dev.crt"
    fi
fi
