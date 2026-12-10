#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SCRIPT="$ROOT_DIR/scripts/install-launchagent.sh"
LABEL="io.local.gemini-autoallow"
APP_NAME="GeminiAutoAllow.app"
SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
OUT_DIR="${ROOT_DIR}/dist"
ARCH="$(uname -m)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --arch)
      ARCH="$2"
      shift 2
      ;;
    -h|--help)
      cat <<'EOF'
Usage: scripts/build-release.sh [--out-dir PATH] [--arch ARCH]
EOF
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -z "${VERSION:-}" && -f "$INSTALL_SCRIPT" ]]; then
  VERSION="$(grep -A1 '<key>CFBundleShortVersionString</key>' "$INSTALL_SCRIPT" | sed -n 's/.*<string>\(.*\)<\/string>.*/\1/p' | head -n1 || true)"
fi
VERSION="${VERSION:-1.0.0}"

if [[ -z "${BUILD_NUMBER:-}" && -f "$INSTALL_SCRIPT" ]]; then
  BUILD_NUMBER="$(grep -A1 '<key>CFBundleVersion</key>' "$INSTALL_SCRIPT" | sed -n 's/.*<string>\(.*\)<\/string>.*/\1/p' | head -n1 || true)"
fi
BUILD_NUMBER="${BUILD_NUMBER:-1}"

WORK_TMP="$(mktemp -d)"
trap 'rm -rf "$WORK_TMP"' EXIT

echo "==> Building release binary (version=$VERSION build=$BUILD_NUMBER arch=$ARCH)..."
cd "$ROOT_DIR"
swift build -c release --disable-sandbox --product gemini-autoallow
BIN_SRC="$(swift build -c release --disable-sandbox --show-bin-path)/gemini-autoallow"
if [[ ! -x "$BIN_SRC" ]]; then
  echo "ERROR: built binary not found or not executable: $BIN_SRC" >&2
  exit 1
fi

STAGE_APP="$WORK_TMP/$APP_NAME"
mkdir -p "$STAGE_APP/Contents/MacOS"
cp -f "$BIN_SRC" "$STAGE_APP/Contents/MacOS/gemini-autoallow"
chmod 755 "$STAGE_APP/Contents/MacOS/gemini-autoallow"
printf 'APPL????' > "$STAGE_APP/Contents/PkgInfo"

cat > "$STAGE_APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>gemini-autoallow</string>
  <key>CFBundleIdentifier</key>
  <string>$LABEL</string>
  <key>CFBundleName</key>
  <string>Gemini AutoAllow</string>
  <key>CFBundleDisplayName</key>
  <string>Gemini AutoAllow</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$VERSION</string>
  <key>CFBundleVersion</key>
  <string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSMultipleInstancesProhibited</key>
  <true/>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

plutil -lint "$STAGE_APP/Contents/Info.plist" >/dev/null
xattr -cr "$STAGE_APP" 2>/dev/null || true

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "==> Signing $APP_NAME ad-hoc..."
  codesign --force --deep --sign - --identifier "$LABEL" "$STAGE_APP"
else
  echo "==> Signing $APP_NAME with identity: $SIGN_IDENTITY..."
  codesign --force --deep --options runtime --sign "$SIGN_IDENTITY" "$STAGE_APP"
fi
codesign --verify --deep --strict "$STAGE_APP"

mkdir -p "$OUT_DIR"
APP_OUT="${OUT_DIR}/${APP_NAME}"
rm -rf "$APP_OUT"
/usr/bin/ditto "$STAGE_APP" "$APP_OUT"
codesign --verify --deep --strict "$APP_OUT"

ZIP_OUT="${OUT_DIR}/GeminiAutoAllow-${ARCH}.app.zip"
rm -f "$ZIP_OUT"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP_OUT" "$ZIP_OUT"

DMG_OUT="${OUT_DIR}/GeminiAutoAllow-${ARCH}.dmg"
DMG_STAGE="$WORK_TMP/dmg-stage"
mkdir -p "$DMG_STAGE"
/usr/bin/ditto "$APP_OUT" "$DMG_STAGE/$APP_NAME"
ln -s /Applications "$DMG_STAGE/Applications"

rm -f "$DMG_OUT"
HDIUTIL_OK=0
for attempt in 1 2 3; do
  if /usr/bin/hdiutil create \
    -volname "Gemini AutoAllow" \
    -srcfolder "$DMG_STAGE" \
    -ov \
    -format UDZO \
    "$DMG_OUT" >/dev/null; then
    HDIUTIL_OK=1
    break
  fi
  echo "hdiutil create failed on attempt $attempt; retrying..." >&2
  rm -f "$DMG_OUT"
  sleep 2
done
if [[ "$HDIUTIL_OK" -ne 1 ]]; then
  echo "ERROR: hdiutil create failed after 3 attempts" >&2
  exit 1
fi

(
  cd "$OUT_DIR"
  /usr/bin/shasum -a 256 "GeminiAutoAllow-${ARCH}.dmg" "GeminiAutoAllow-${ARCH}.app.zip" > SHA256SUMS.txt
)

echo "==> Packaged release artifacts in $OUT_DIR:"
ls -lh "$APP_OUT" "$DMG_OUT" "$ZIP_OUT" "$OUT_DIR/SHA256SUMS.txt"
