#!/usr/bin/env bash
# Builds a signed, notarized DMG for distribution: dist/Snips-<version>.dmg
#
# Needs a "Developer ID Application" certificate in the keychain, and a notarytool
# keychain profile (one-time setup):
#   xcrun notarytool store-credentials snips-notary \
#     --apple-id you@example.com --team-id TEAMID --password <app-specific-password>
# Then: NOTARY_PROFILE=snips-notary ./scripts/package.sh
# Without NOTARY_PROFILE the DMG is signed but not notarized (fine for testing only).
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(tr -d '[:space:]' < VERSION)"
DMG="dist/Snips-$VERSION.dmg"

DISTRIBUTION=1 ./scripts/build-app.sh
# Sign the DMG with the same certificate as the app (by SHA-1, which is never ambiguous).
CERTS="$(mktemp -d)"
codesign -d --extract-certificates="$CERTS/cert" build/Snips.app 2>/dev/null || true
IDENTITY="$(openssl x509 -inform DER -in "$CERTS/cert0" -noout -fingerprint -sha1 2>/dev/null | sed 's/.*=//; s/://g' || true)"
rm -rf "$CERTS"
if [[ -z "$IDENTITY" ]]; then
  echo "error: couldn't read the app's signing certificate." >&2
  exit 1
fi

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  # Notarize and staple the app itself first, so a copy dragged out of the DMG still
  # verifies on its first launch, even offline.
  echo "==> Notarizing the app (this can take a few minutes)"
  ditto -c -k --keepParent build/Snips.app "$STAGING/Snips.zip"
  xcrun notarytool submit "$STAGING/Snips.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple build/Snips.app
  rm "$STAGING/Snips.zip"
fi

echo "==> Creating $DMG"
mkdir -p dist
ditto build/Snips.app "$STAGING/Snips.app"
ln -s /Applications "$STAGING/Applications"
rm -f "$DMG"
hdiutil create -volname "Snips $VERSION" -srcfolder "$STAGING" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
codesign --force --timestamp --sign "$IDENTITY" "$DMG"

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  echo "==> Notarizing the DMG"
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose "$DMG"
else
  echo "warning: NOTARY_PROFILE not set, so the DMG isn't notarized. Gatekeeper will block it on other Macs." >&2
fi

shasum -a 256 "$DMG"
echo "==> Done: $DMG"
