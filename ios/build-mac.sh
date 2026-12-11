#!/bin/zsh
# Builds Omni for Mac (the iPhone app's code, as a Mac app) with Omni Connect inside it, signed with a
# Developer ID and, with NOTARIZE=1, notarized by Apple so it opens on any Mac without warnings.
#
#   IDENTITY=<Developer ID Application cert name or hash> [NOTARIZE=1] ./build-mac.sh
#   IDENTITY=- ./build-mac.sh      ad-hoc signature: runs on this Mac only (no Apple account needed)
#
# Notarizing needs ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID (an App Store Connect API key).
# Omni Connect is taken from ../mac/build/Omni Connect.app (run ../mac/build.sh first).
set -euo pipefail
cd "$(dirname "$0")"
: "${IDENTITY:?Set IDENTITY to your Developer ID Application certificate}"
OUT=build-mac
DD=/private/tmp/omni-mac-dd
APP="$OUT/Omni.app"
CONNECT="../mac/build/Omni Connect.app"
TEAM=$(grep -E '^OMNI_TEAM' Config/Local.xcconfig 2>/dev/null | sed 's/.*= *//' || true)

rm -rf "$OUT"; mkdir -p "$OUT"
xcodebuild -project ClaudeRemote.xcodeproj -scheme ClaudeRemote -configuration Release \
  -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath "$DD" \
  PRODUCT_NAME=Omni CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" $([ "$IDENTITY" = "-" ] && echo DEVELOPMENT_TEAM= || echo ${TEAM:+DEVELOPMENT_TEAM=$TEAM}) \
  PROVISIONING_PROFILE_SPECIFIER= $([ "$IDENTITY" = "-" ] || echo OTHER_CODE_SIGN_FLAGS=--timestamp) build | grep -E "error:|warning: .*sign|BUILD" || true
ditto "$DD/Build/Products/Release-maccatalyst/Omni.app" "$APP"

# Omni Connect (the host: background server + menu-bar settings) rides inside, for "Use this Mac".
if [ -d "$CONNECT" ]; then
  mkdir -p "$APP/Contents/Library/LoginItems"
  ditto "$CONNECT" "$APP/Contents/Library/LoginItems/Omni Connect.app"
else
  echo "note: $CONNECT not found; building without the host part"
fi
if [ "$IDENTITY" = "-" ]; then
  codesign --force --deep --entitlements Omni-mac.entitlements --sign - "$APP"
else
  codesign --force --options runtime --timestamp --entitlements Omni-mac.entitlements --sign "$IDENTITY" "$APP"
fi
codesign --verify --deep --strict "$APP" && echo "signed"

if [ "${NOTARIZE:-0}" = 1 ]; then
  : "${ASC_KEY_PATH:?}" "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}"
  ditto -c -k --keepParent "$APP" "$OUT/Omni-notarize.zip"
  xcrun notarytool submit "$OUT/Omni-notarize.zip" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" --wait
  xcrun stapler staple "$APP"
  rm "$OUT/Omni-notarize.zip"
  spctl -a -vv "$APP"
fi
ditto -c -k --keepParent "$APP" "$OUT/Omni for Mac.zip"
echo "Ready: $(pwd)/$OUT/Omni for Mac.zip"
