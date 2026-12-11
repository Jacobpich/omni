#!/bin/bash
# Builds "Omni Connect.app" into mac/build/ and signs it.
#
#   ./build.sh                       sign with the first "Apple Development" identity in the keychain
#   IDENTITY="Developer ID Application: …" ./build.sh   sign with that identity (name or SHA-1 hash)
#   IDENTITY=- ./build.sh            ad-hoc signature (runs only on this Mac)
#   NODE=/path/to/node ./build.sh    bundle a specific Node runtime (default: the `node` on PATH)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$(cd "$HERE/.." && pwd)"            # the Omni server project (server.mjs, providers/, public/…)
OUT="$HERE/build"
APP="$OUT/Omni Connect.app"
VERSION="1.0"
BUILD="1"

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }

# ---------- compile ----------
say "Compiling"
swift build -c release --package-path "$HERE" --arch arm64
BIN_DIR="$(swift build -c release --package-path "$HERE" --arch arm64 --show-bin-path)"

# ---------- bundle layout ----------
say "Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/server" "$APP/Contents/Resources/node/bin"
cp "$BIN_DIR/OmniConnect" "$APP/Contents/MacOS/OmniConnect"

ICON_KEY=""
ICON_SRC="$SRC/ios/omni-icon-1024.png"
if [ -f "$ICON_SRC" ]; then
  TMP="$(mktemp -d)"
  SET="$TMP/AppIcon.iconset"
  mkdir -p "$SET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$ICON_SRC" --out "$SET/icon_${s}x${s}.png" >/dev/null
    d=$((s * 2))
    sips -z $d $d "$ICON_SRC" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
  done
  if iconutil -c icns "$SET" -o "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null; then
    ICON_KEY="<key>CFBundleIconFile</key><string>AppIcon</string>"
  fi
  rm -rf "$TMP"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>app.omni.connect</string>
	<key>CFBundleName</key><string>Omni Connect</string>
	<key>CFBundleDisplayName</key><string>Omni Connect</string>
	<key>CFBundleExecutable</key><string>OmniConnect</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$BUILD</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>LSUIElement</key><true/>
	<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSHumanReadableCopyright</key><string></string>
	$ICON_KEY
</dict>
</plist>
PLIST
printf 'APPL????' > "$APP/Contents/PkgInfo"

# ---------- server ----------
say "Copying the server"
SERVER="$APP/Contents/Resources/server"
cp "$SRC/server.mjs" "$SRC/package.json" "$SERVER/"
[ -f "$SRC/package-lock.json" ] && cp "$SRC/package-lock.json" "$SERVER/"
rsync -a "$SRC/providers" "$SRC/public" "$SERVER/"
# Everything except the SDK's bundled Claude Code binary: Omni Connect drives the person's own Claude Code.
rsync -a --exclude '/.bin/' --exclude '/@anthropic-ai/claude-agent-sdk-darwin-arm64/' \
  --exclude '.DS_Store' "$SRC/node_modules/" "$SERVER/node_modules/"
find "$SERVER" -name '.DS_Store' -delete
if [ -n "$(find "$SERVER" -type l -print -quit)" ]; then
  echo "error: symlinks in the server copy would break the signature:" >&2
  find "$SERVER" -type l >&2
  exit 1
fi

# ---------- node ----------
NODE_SRC="${NODE:-$(command -v node || true)}"
[ -n "$NODE_SRC" ] || { echo "error: node not found; set NODE=/path/to/node" >&2; exit 1; }
NODE_SRC="$(readlink -f "$NODE_SRC")"
case "$(lipo -archs "$NODE_SRC" 2>/dev/null)" in *arm64*) ;; *) echo "error: $NODE_SRC is not an arm64 build" >&2; exit 1 ;; esac
say "Bundling Node $("$NODE_SRC" -v)"
cp "$NODE_SRC" "$APP/Contents/Resources/node/bin/node"
chmod 755 "$APP/Contents/Resources/node/bin/node"

# ---------- sign ----------
if [ -z "${IDENTITY:-}" ]; then
  # A Developer ID signature runs on other Macs; Apple Development only on this team's own.
  IDENTITY="$(security find-identity -v -p codesigning | awk '/"Developer ID Application/ { print $2; exit }')"
  [ -n "$IDENTITY" ] || IDENTITY="$(security find-identity -v -p codesigning | awk '/"Apple Development/ { print $2; exit }')"
  [ -n "$IDENTITY" ] || { echo "warning: no signing identity found; signing ad hoc" >&2; IDENTITY="-"; }
fi
TS="--timestamp=none"
if security find-identity -v -p codesigning | grep -F "$IDENTITY" | grep -q '"Developer ID Application'; then TS="--timestamp"; fi
case "$IDENTITY" in "Developer ID Application"*) TS="--timestamp" ;; esac

say "Signing"
ENT="$HERE/entitlements.plist"
# Strip any old signature (Node ships signed by its own publisher) and quarantine flags first.
xattr -cr "$APP"
codesign --remove-signature "$APP/Contents/Resources/node/bin/node" 2>/dev/null || true
# Native add-ons and helper binaries inside node_modules need their own signatures for notarization.
find "$APP/Contents/Resources/server" -type f \( -name '*.node' -o -name '*.dylib' -o -perm -111 \) -print0 |
  while IFS= read -r -d '' f; do
    if file -b "$f" | grep -q 'Mach-O'; then codesign --force $TS --options runtime --sign "$IDENTITY" "$f"; fi
  done
codesign --force $TS --options runtime --entitlements "$ENT" --sign "$IDENTITY" "$APP/Contents/Resources/node/bin/node"
codesign --force $TS --options runtime --sign "$IDENTITY" "$APP"

say "Verifying"
codesign --verify --deep --strict --verbose=1 "$APP"
du -sh "$APP" | awk '{ print "Size: " $1 }'
echo "Built: $APP"

# ---------- notarize (optional) ----------
# NOTARIZE=1 with an App Store Connect API key in ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID
# sends the app to Apple, staples the ticket and makes "Omni Connect.zip" to hand out.
if [ "${NOTARIZE:-0}" = "1" ]; then
  [ "$TS" = "--timestamp" ] || { echo "error: notarizing needs a Developer ID Application signature" >&2; exit 1; }
  say "Notarizing (a few minutes)"
  ZIP="$HERE/build/Omni Connect.zip"
  rm -f "$ZIP"; ditto -c -k --keepParent "$APP" "$ZIP"
  xcrun notarytool submit "$ZIP" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" --wait
  xcrun stapler staple "$APP"
  rm -f "$ZIP"; ditto -c -k --keepParent "$APP" "$ZIP"
  spctl -a -vv "$APP" || true
  echo "Ready to send: $ZIP"
fi
