#!/usr/bin/env bash
set -euo pipefail

LABEL="io.local.gemini-autoallow"
USER_NAME="$(id -un)"
if [[ -d "/Users/$USER_NAME" ]]; then
  REAL_HOME="/Users/$USER_NAME"
else
  REAL_HOME="$HOME"
fi

APP_DIR="$REAL_HOME/Applications/GeminiAutoAllow.app"
PLIST_PATH="$REAL_HOME/Library/LaunchAgents/$LABEL.plist"
GUI_DOMAIN="gui/$(id -u)"

launchctl bootout "$GUI_DOMAIN/$LABEL" 2>/dev/null || true
pkill -f "$APP_DIR/Contents/MacOS/gemini-autoallow" 2>/dev/null || true
rm -f "$PLIST_PATH"
rm -rf "$APP_DIR"

echo "==> Unloaded LaunchAgent & removed $APP_DIR"
