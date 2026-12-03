#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${CERT_NAME:-GeminiAutoAllow Local Signing}"
LABEL="io.local.gemini-autoallow"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
USER_NAME="$(id -un)"
if [[ -d "/Users/$USER_NAME" ]]; then
  REAL_HOME="/Users/$USER_NAME"
else
  REAL_HOME="$HOME"
fi

LOGIN_KC="$REAL_HOME/Library/Keychains/login.keychain-db"
if [[ ! -f "$LOGIN_KC" ]]; then
  LOGIN_KC="$(security default-keychain -d user | tr -d ' "\n')"
fi

EXISTING_HASH="$(security find-identity -v -p codesigning "$LOGIN_KC" 2>/dev/null | awk -v name="\"$CERT_NAME\"" '$0 ~ name {print $2; exit}')"

if [[ -n "$EXISTING_HASH" ]]; then
  echo "==> Found existing valid code-signing certificate: $CERT_NAME ($EXISTING_HASH)"
else
  echo "==> Generating 10-year local code-signing certificate: '$CERT_NAME'..."
  TMPD="$(mktemp -d /tmp/gemini-autoallow-cert.XXXXXX)"
  trap 'rm -rf "$TMPD"' EXIT
  P12_PASS="$(/usr/bin/openssl rand -hex 16)"

  cat > "$TMPD/codesign.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = codesign_ext
prompt = no

[ dn ]
CN = $CERT_NAME
O = LocalDev

[ codesign_ext ]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF

  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMPD/key.pem" \
    -out "$TMPD/cert.pem" \
    -days 3650 \
    -config "$TMPD/codesign.cnf" >/dev/null 2>&1

  /usr/bin/openssl pkcs12 -export \
    -out "$TMPD/cert.p12" \
    -inkey "$TMPD/key.pem" \
    -in "$TMPD/cert.pem" \
    -passout "pass:$P12_PASS" >/dev/null 2>&1

  echo "==> Importing certificate & private key into $LOGIN_KC..."
  security import "$TMPD/cert.p12" \
    -k "$LOGIN_KC" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null

  echo "==> Setting code-signing trust (approve the macOS Touch ID / password prompt)..."
  security add-trusted-cert \
    -r trustAsRoot \
    -p codeSign \
    -k "$LOGIN_KC" \
    "$TMPD/cert.pem"

  EXISTING_HASH="$(security find-identity -v -p codesigning "$LOGIN_KC" 2>/dev/null | awk -v name="\"$CERT_NAME\"" '$0 ~ name {print $2; exit}')"
  if [[ -z "$EXISTING_HASH" ]]; then
    echo "ERROR: Certificate imported, but not yet marked valid for codesigning." >&2
    exit 1
  fi
  echo "==> Created & trusted stable certificate: $CERT_NAME ($EXISTING_HASH)"
fi

echo "==> Clearing old ad-hoc TCC hash entry for $LABEL..."
tccutil reset Accessibility "$LABEL" 2>/dev/null || true

echo "==> Re-signing & restarting GeminiAutoAllow.app with stable certificate..."
"$ROOT_DIR/scripts/install-launchagent.sh"

echo "==> Verifying Designated Requirement (no longer bound to binary CDHash):"
codesign -d -r- "$REAL_HOME/Applications/GeminiAutoAllow.app" 2>&1 || true

echo ""
echo "==> All set! Grant Accessibility permission ONE last time from the Menu Bar icon."
echo "    Future code edits and rebuilds will keep this exact certificate and NEVER lose permission again."
