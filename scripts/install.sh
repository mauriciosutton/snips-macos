#!/usr/bin/env bash
# Builds Snips, installs it to /Applications (or ~/Applications), and opens it.
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" Resources/Info.plist)"

./scripts/build-app.sh

DEST_DIR="/Applications"
if [[ ! -w "$DEST_DIR" ]]; then
  DEST_DIR="$HOME/Applications"
  mkdir -p "$DEST_DIR"
fi
DEST="$DEST_DIR/Snips.app"

# Quit a running copy so the new one can start.
if pgrep -xq Snips; then
  echo "==> Quitting the running Snips"
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  for _ in {1..20}; do pgrep -xq Snips || break; sleep 0.25; done
  pkill -x Snips 2>/dev/null || true
fi

echo "==> Installing to $DEST"
rm -rf "$DEST"
ditto build/Snips.app "$DEST"

# An ad-hoc signature changes on every build, and macOS then silently ignores the old
# Accessibility grant. Clear it so Snips can ask again cleanly.
if codesign -dvv "$DEST" 2>&1 | grep -q "Signature=adhoc"; then
  echo "==> Ad-hoc build: resetting the Accessibility permission so macOS asks again"
  tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
fi

open "$DEST"
echo "==> Snips is running. Look for its icon in the menu bar."
