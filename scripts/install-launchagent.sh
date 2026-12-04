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
GUI_DOMAIN="gui/$(id -u)"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

HOT_SWAP=0
PASSTHROUGH_ARGS=()
for arg in "$@"; do
  if [[ "$arg" == "--hot-swap" ]]; then
    HOT_SWAP=1
  else
    PASSTHROUGH_ARGS+=("$arg")
  fi
done

# Auto-detect stable signing identity across System & Login keychains
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -v name="\"$CERT_NAME\"" '$0 ~ name {print $2; exit}' || true)"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/ {print $2; exit}' || true)"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
  if [[ -d "$APP_DIR" ]] && codesign -d -r- "$APP_DIR" 2>&1 | grep -q "certificate"; then
    echo "ERROR: Keychain is blocked by sandbox (cannot read '$CERT_NAME'); refusing to overwrite certificate signature with ad-hoc." >&2
    exit 3
  fi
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
printf '%s\n' "$ROOT_DIR" > "$REAL_HOME/.config/gemini-autoallow/repo-path.txt" 2>/dev/null || true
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
  <string>1.2.8</string>
  <key>CFBundleVersion</key>
  <string>14</string>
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

if [[ "$HOT_SWAP" -eq 1 ]]; then
  echo "==> Hot-swapping signed $APP_DIR in-place for launchd KeepAlive respawn..."
  rm -rf "$APP_DIR"
  mv "$STAGE_APP" "$APP_DIR"
  xattr -cr "$APP_DIR" 2>/dev/null || true
  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f -R -trusted "$APP_DIR" 2>/dev/null || true
  fi
  exit 0
fi

# Unload any active LaunchAgent BEFORE replacing $APP_DIR so launchd/BTM never sees an in-flight binary swap
echo "==> Stopping previous $LABEL instance (if running)..."
launchctl bootout "$GUI_DOMAIN/$LABEL" 2>/dev/null || true
if [[ -f "$PLIST_PATH" ]] 2>/dev/null; then
  launchctl bootout "$GUI_DOMAIN" "$PLIST_PATH" 2>/dev/null || true
fi
killall gemini-autoallow 2>/dev/null || true
for _ in {1..25}; do
  if ! launchctl print "$GUI_DOMAIN/$LABEL" >/dev/null 2>&1 && ! pgrep -x gemini-autoallow >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done

echo "==> Installing $APP_DIR atomically..."
rm -rf "$APP_DIR"
mv "$STAGE_APP" "$APP_DIR"
xattr -cr "$APP_DIR" 2>/dev/null || true
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f -R -trusted "$APP_DIR" 2>/dev/null || true
fi

EXTRA_ARGS=""
if [[ ${#PASSTHROUGH_ARGS[@]} -gt 0 ]]; then
  for arg in "${PASSTHROUGH_ARGS[@]}"; do
    EXTRA_ARGS="$EXTRA_ARGS
    <string>$arg</string>"
  done
fi

STAGE_PLIST="$STAGE_ROOT/$LABEL.plist"
cat > "$STAGE_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>AssociatedBundleIdentifiers</key>
  <array>
    <string>$LABEL</string>
  </array>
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
plutil -lint "$STAGE_PLIST" >/dev/null

if mkdir -p "$PLIST_DIR" 2>/dev/null && cp -f "$STAGE_PLIST" "$PLIST_PATH" 2>/dev/null; then
  chmod 644 "$PLIST_PATH" 2>/dev/null || true
  xattr -c "$PLIST_PATH" 2>/dev/null || true
  : > "$LOG_DIR/daemon.log"
  : > "$LOG_DIR/daemon.err.log"

  launchctl enable "$GUI_DOMAIN/$LABEL" 2>/dev/null || true

  BOOTSTRAPPED=0
  for delay in 0.4 0.8 1.5; do
    if launchctl bootstrap "$GUI_DOMAIN" "$PLIST_PATH" 2>/dev/null; then
      BOOTSTRAPPED=1
      break
    fi
    if launchctl print "$GUI_DOMAIN/$LABEL" >/dev/null 2>&1; then
      BOOTSTRAPPED=1
      break
    fi
    sleep "$delay"
    launchctl bootout "$GUI_DOMAIN/$LABEL" 2>/dev/null || true
    launchctl enable "$GUI_DOMAIN/$LABEL" 2>/dev/null || true
  done

  if [[ "$BOOTSTRAPPED" -eq 0 ]]; then
    if launchctl load -w "$PLIST_PATH" 2>/dev/null && launchctl print "$GUI_DOMAIN/$LABEL" >/dev/null 2>&1; then
      BOOTSTRAPPED=1
    fi
  fi

  if [[ "$BOOTSTRAPPED" -eq 1 ]]; then
    launchctl kickstart -kp "$GUI_DOMAIN/$LABEL" 2>/dev/null || true
    echo "==> Registered & started LaunchAgent: $PLIST_PATH"
  else
    echo "==> LaunchAgent bootstrap blocked by macOS Background Items (check '系统设置 -> 通用 -> 登录项与扩展 -> 允许在后台运行')."
    echo "==> Starting $APP_DIR directly via LaunchServices..."
    open -g -a "$APP_DIR"
  fi

  for _ in {1..15}; do
    [[ -s "$LOG_DIR/daemon.log" ]] && break
    sleep 0.2
  done
  echo "==> Live startup log:"
  cat "$LOG_DIR/daemon.log" || true
else
  echo "==> Packaged & verified $APP_DIR."
fi

echo "==> Done!"
echo "    App  : $APP_DIR"
echo "    Logs : $LOG_DIR/daemon.log"
