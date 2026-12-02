#!/usr/bin/env bash
set -euo pipefail

LABEL="io.local.gemini-autoallow"
APP_NAME="GeminiAutoAllow.app"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
USER_NAME="$(id -un)"
if [[ -d "/Users/$USER_NAME" ]]; then
  REAL_HOME="/Users/$USER_NAME"
else
  REAL_HOME="$HOME"
fi

APP_DIR="$REAL_HOME/Applications/$APP_NAME"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
BIN_PATH="$MACOS_DIR/gemini-autoallow"
LOG_DIR="$REAL_HOME/.config/gemini-autoallow/logs"
PLIST_DIR="$REAL_HOME/Library/LaunchAgents"
PLIST_PATH="$PLIST_DIR/$LABEL.plist"

echo "==> Building release binary..."
cd "$ROOT_DIR"
if [[ ! -x ".build/release/gemini-autoallow" ]]; then
  swift build -c release --disable-sandbox --product gemini-autoallow
else
  swift build -c release --disable-sandbox --product gemini-autoallow
fi

echo "==> Packaging $APP_DIR..."
mkdir -p "$MACOS_DIR" "$LOG_DIR"
cp -f ".build/release/gemini-autoallow" "$BIN_PATH"
chmod +x "$BIN_PATH"

cat > "$CONTENTS_DIR/Info.plist" <<EOF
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
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP_DIR"
echo "==> Packaged & signed: $APP_DIR"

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
  if launchctl bootstrap "$GUI_DOMAIN" "$PLIST_PATH" 2>/dev/null; then
    echo "==> Registered & started LaunchAgent: $PLIST_PATH"
  else
    echo "==> LaunchAgent plist written to $PLIST_PATH; starting app via open..."
    open "$APP_DIR" || true
  fi
else
  echo "==> Skipping ~/Library/LaunchAgents write (sandboxed shell); starting app directly..."
  open "$APP_DIR" || true
fi

echo "==> Done!"
echo "    App  : $APP_DIR"
echo "    Logs : $LOG_DIR/daemon.log"
