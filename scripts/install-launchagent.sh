#!/usr/bin/env bash
set -euo pipefail

LABEL="io.local.gemini-autoallow"
APP_NAME="GeminiAutoAllow.app"
CERT_NAME="${CERT_NAME:-GeminiAutoAllow Local Signing}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
USER_NAME="$(id -un)"
if [[ -d "/Users/$USER_NAME" ]]; then
  REAL_HOME="/Users/$USER_NAME"
else
  REAL_HOME="$HOME"
fi

BUILD_DIR="${BUILD_DIR:-$ROOT_DIR/.build}"
APPS_PARENT="$REAL_HOME/Applications"
APP_DIR="$APPS_PARENT/$APP_NAME"
BIN_PATH="$APP_DIR/Contents/MacOS/gemini-autoallow"
LOG_DIR="$REAL_HOME/.config/gemini-autoallow/logs"
PLIST_DIR="$REAL_HOME/Library/LaunchAgents"
PLIST_PATH="$PLIST_DIR/$LABEL.plist"
LOGIN_KC="$REAL_HOME/Library/Keychains/login.keychain-db"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# Auto-detect stable signing identity (prefers dedicated local cert, then Apple Development, else ad-hoc '-')
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning "$LOGIN_KC" 2>/dev/null | awk -v name="\"$CERT_NAME\"" '$0 ~ name {print $2; exit}' || true)"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/ {print $2; exit}' || true)"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="-"
fi

echo "==> Building release binary..."
cd "$ROOT_DIR"
swift build -c release --scratch-path "$BUILD_DIR" --disable-sandbox --product gemini-autoallow
BIN_SRC="$(swift build -c release --scratch-path "$BUILD_DIR" --disable-sandbox --show-bin-path)/gemini-autoallow"

STAGE_ROOT="$(mktemp -d /tmp/gemini-autoallow-stage.XXXXXX)"
trap 'rm -rf "$STAGE_ROOT"' EXIT
STAGE_APP="$STAGE_ROOT/$APP_NAME"
mkdir -p "$STAGE_APP/Contents/MacOS" "$APPS_PARENT" "$LOG_DIR"
chmod 755 "$APPS_PARENT" 2>/dev/null || true
xattr -d com.apple.quarantine "$APPS_PARENT" 2>/dev/null || true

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
  <string>1.1.0</string>
  <key>CFBundleVersion</key>
  <string>5</string>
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
  echo "==> Signing ad-hoc (tip: run ./scripts/setup-signing-cert.sh once for permanent TCC-stable signing)..."
else
  echo "==> Signing with stable certificate identity: $SIGN_IDENTITY..."
fi
codesign --force --deep --sign "$SIGN_IDENTITY" "$STAGE_APP"
codesign --verify --deep --strict "$STAGE_APP"

echo "==> Installing $APP_DIR atomically..."
rm -rf "$APP_DIR"
mv "$STAGE_APP" "$APP_DIR"
xattr -cr "$APP_DIR" 2>/dev/null || true
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f -R -trusted "$APP_DIR" 2>/dev/null || true
fi

EXTRA_ARGS=""
for arg in "$@"; do
  EXTRA_ARGS="$EXTRA_ARGS
    <string>$arg</string>"
done

if mkdir -p "$PLIST_DIR" 2>/dev/null && cat > "$PLIST_PATH" 2>/dev/null <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BIN_PATH</string>$EXTRA_ARGS
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$LOG_DIR/daemon.log</string>
  <key>StandardErrorPath</key>
  <string>$LOG_DIR/daemon.err.log</string>
</dict>
</plist>
EOF
then
  GUI_DOMAIN="gui/$(id -u)"
  launchctl bootout "$GUI_DOMAIN/$LABEL" 2>/dev/null || true
  killall gemini-autoallow 2>/dev/null || true
  : > "$LOG_DIR/daemon.log"
  : > "$LOG_DIR/daemon.err.log"
  launchctl bootstrap "$GUI_DOMAIN" "$PLIST_PATH"
  launchctl kickstart -kp "$GUI_DOMAIN/$LABEL" 2>/dev/null || true
  sleep 1
  echo "==> LaunchAgent live startup log:"
  cat "$LOG_DIR/daemon.log"
else
  echo "==> Packaged & verified $APP_DIR."
fi

echo "==> Done!"
echo "    App  : $APP_DIR"
echo "    Logs : $LOG_DIR/daemon.log"
