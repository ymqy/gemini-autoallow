#!/usr/bin/env bash
set -euo pipefail

LABEL="io.local.gemini-autoallow"
APP_DIR="$HOME/Applications/GeminiAutoAllow.app"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
GUI_DOMAIN="gui/$(id -u)"

launchctl bootout "$GUI_DOMAIN/$LABEL" 2>/dev/null || true
rm -f "$PLIST_PATH"
rm -rf "$APP_DIR"

echo "==> Unloaded LaunchAgent & removed $APP_DIR"
