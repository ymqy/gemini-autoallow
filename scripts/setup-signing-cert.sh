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
SYSTEM_KC="/Library/Keychains/System.keychain"

# Remove any leftover untrusted certificate from previous failed login-keychain attempt
if [[ -f "$LOGIN_KC" ]]; then
  while security find-certificate -c "$CERT_NAME" "$LOGIN_KC" >/dev/null 2>&1; do
    security delete-identity -c "$CERT_NAME" "$LOGIN_KC" >/dev/null 2>&1 || \
    security delete-certificate -c "$CERT_NAME" "$LOGIN_KC" >/dev/null 2>&1 || break
  done
fi

EXISTING_HASH="$(security find-identity -v -p codesigning 2>/dev/null | awk -v name="\"$CERT_NAME\"" '$0 ~ name {print $2; exit}' || true)"

if [[ -n "$EXISTING_HASH" ]]; then
  echo "==> Found existing valid code-signing certificate: $CERT_NAME ($EXISTING_HASH)"
else
  echo "==> Generating 10-year local code-signing root certificate: '$CERT_NAME'..."
  TMPD="$(mktemp -d /tmp/gemini-autoallow-cert.XXXXXX)"
  trap 'rm -rf "$TMPD"' EXIT
  P12_PASS="$(/usr/bin/openssl rand -hex 16)"

  # macOS SecTrustSettings requires CA:TRUE + System.keychain (-d -r trustRoot) for local root trust
  cat > "$TMPD/codesign.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = codesign_ext
prompt = no

[ dn ]
CN = $CERT_NAME
O = LocalDev

[ codesign_ext ]
basicConstraints = critical,CA:TRUE
keyUsage = critical,digitalSignature,keyCertSign,cRLSign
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

  echo "==> Importing & trusting '$CERT_NAME' in $SYSTEM_KC (requires sudo password / Touch ID once)..."
  sudo security delete-identity -c "$CERT_NAME" "$SYSTEM_KC" >/dev/null 2>&1 || true
  sudo security import "$TMPD/cert.p12" \
    -k "$SYSTEM_KC" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null

  if ! sudo security add-trusted-cert -d -r trustRoot -p codeSign -k "$SYSTEM_KC" "$TMPD/cert.pem" 2>/dev/null; then
    sudo security add-trusted-cert -d -r trustRoot -k "$SYSTEM_KC" "$TMPD/cert.pem"
  fi

  EXISTING_HASH="$(security find-identity -v -p codesigning 2>/dev/null | awk -v name="\"$CERT_NAME\"" '$0 ~ name {print $2; exit}' || true)"
  if [[ -z "$EXISTING_HASH" ]]; then
    echo "ERROR: Certificate imported, but codesigning identity was not detected." >&2
    security find-identity -p codesigning
    exit 1
  fi
  echo "==> Created & trusted stable certificate: $CERT_NAME ($EXISTING_HASH)"
  echo "==> Clearing old ad-hoc TCC hash entry for $LABEL..."
  tccutil reset Accessibility "$LABEL" 2>/dev/null || true
fi

echo "==> Re-signing & restarting GeminiAutoAllow.app with stable certificate..."
"$ROOT_DIR/scripts/install-launchagent.sh"

echo "==> Verifying Designated Requirement (anchored to certificate, NOT binary CDHash):"
codesign -d -r- "$REAL_HOME/Applications/GeminiAutoAllow.app" 2>&1 || true

echo ""
echo "==> Done! Ensure Accessibility permission is enabled for GeminiAutoAllow in System Settings."
echo "    All future code updates and rebuilds will retain this certificate and never drop permission."
