#!/usr/bin/env bash
# Builds build/Snips.app (universal: Apple silicon + Intel) and signs it.
#
# Signing identity, in order of preference:
#   SIGN_IDENTITY env var, else "Developer ID Application", else "Apple Development",
#   else ad-hoc ("-"). Ad-hoc builds work locally, but macOS forgets the Accessibility
#   permission every time the app is rebuilt.
#
# DISTRIBUTION=1 adds a secure timestamp (needed for notarization) and requires Developer ID.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-$(tr -d '[:space:]' < VERSION)}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
APP="build/Snips.app"

# A universal (Apple silicon + Intel) build needs full Xcode. With only the Command Line
# Tools, build for this Mac's architecture.
if xcodebuild -version >/dev/null 2>&1; then
  ARCH_FLAGS=(--arch arm64 --arch x86_64)
elif [[ "${DISTRIBUTION:-0}" == "1" ]]; then
  echo "error: a release build must run on both Apple silicon and Intel Macs, which needs full Xcode." >&2
  exit 1
else
  echo "note: full Xcode not found; building for $(uname -m) only" >&2
  ARCH_FLAGS=()
fi

echo "==> Building Snips $VERSION ($BUILD_NUMBER)"
# (${ARCH_FLAGS[@]+...} keeps an empty list from tripping `set -u` in macOS's bash 3.2.)
swift build -c release --product Snips ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN_DIR="$(swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Snips" "$APP/Contents/MacOS/Snips"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD_NUMBER/" Resources/Info.plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" > /dev/null

# Prints "<SHA-1> <name>" for the first valid identity whose name starts with $1.
# Signing by SHA-1 avoids "ambiguous" errors when two certificates share a name.
find_identity() {
  security find-identity -v -p codesigning 2>/dev/null \
    | sed -nE "s/^ *[0-9]+\) ([0-9A-F]{40}) \"($1[^\"]*)\"$/\1 \2/p" | head -1 || true
}

if [[ -n "${SIGN_IDENTITY:-}" ]]; then
  SIGN_HASH="$SIGN_IDENTITY"
  SIGN_NAME="$SIGN_IDENTITY"
  # Given a SHA-1, look up the certificate's name (needed for the Developer ID check below).
  if [[ "$SIGN_IDENTITY" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    UPPER="$(echo "$SIGN_IDENTITY" | tr '[:lower:]' '[:upper:]')"
    SIGN_NAME="$(security find-identity -v -p codesigning 2>/dev/null | sed -nE "s/^ *[0-9]+\) $UPPER \"(.*)\"$/\1/p" | head -1)"
    [[ -z "$SIGN_NAME" ]] && { echo "error: no valid signing identity with SHA-1 $SIGN_IDENTITY" >&2; exit 1; }
  fi
else
  FOUND="$(find_identity "Developer ID Application")"
  [[ -z "$FOUND" ]] && FOUND="$(find_identity "Apple Development")"
  if [[ -n "$FOUND" ]]; then
    SIGN_HASH="${FOUND%% *}"
    SIGN_NAME="${FOUND#* }"
  else
    SIGN_HASH="-"
    SIGN_NAME="ad-hoc"
  fi
fi

SIGN_ARGS=(--force --options runtime --sign "$SIGN_HASH")
if [[ "${DISTRIBUTION:-0}" == "1" ]]; then
  if [[ "$SIGN_NAME" != Developer\ ID\ Application* ]]; then
    echo "error: DISTRIBUTION=1 needs a 'Developer ID Application' identity (got '$SIGN_NAME')." >&2
    exit 1
  fi
  SIGN_ARGS+=(--timestamp)
else
  SIGN_ARGS+=(--timestamp=none)
fi

echo "==> Signing with: $SIGN_NAME"
codesign "${SIGN_ARGS[@]}" "$APP"
codesign --verify --strict --verbose=1 "$APP"

echo "==> Built $APP"
