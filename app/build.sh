#!/bin/bash
# build.sh
# Builds SteadyDim.app from SteadyDim.swift (this folder), signs it locally and installs it
# in /Applications. Build output goes to ../build, which is not kept in version control.
# No sudo. Touches only ../build and /Applications/SteadyDim.app.
#
# The running copy is only stopped once the new one has compiled, so a failed build leaves
# the installed app running as it was.
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
PROJECT="$(cd "$HERE/.." && pwd)"
SRC="$HERE/SteadyDim.swift"
STAGE="$PROJECT/build/stage"
APP="$STAGE/SteadyDim.app"
DEST="/Applications/SteadyDim.app"

[ -f "$SRC" ] || { echo "SteadyDim.swift not found next to this script"; exit 1; }

echo "1/6 compiling"
case "$STAGE" in
  */build/stage) rm -rf "$STAGE" ;;
  *) echo "unexpected stage path: $STAGE"; exit 1 ;;
esac
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -swift-version 5 -O "$SRC" -o "$APP/Contents/MacOS/SteadyDim"

echo "2/6 writing Info.plist"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>SteadyDim</string>
    <key>CFBundleDisplayName</key><string>SteadyDim</string>
    <key>CFBundleIdentifier</key><string>local.steadydim</string>
    <key>CFBundleExecutable</key><string>SteadyDim</string>
    <key>CFBundleIconFile</key><string>SteadyDim</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.9</string>
    <key>CFBundleVersion</key><string>14</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

echo "3/6 rendering the icon"
"$APP/Contents/MacOS/SteadyDim" --render-icon "$STAGE/SteadyDim.iconset"
iconutil -c icns "$STAGE/SteadyDim.iconset" -o "$APP/Contents/Resources/SteadyDim.icns"

echo "4/6 signing"
# An Apple Development certificate (free, from Xcode) gives a signature that stays the same
# across rebuilds. Without one, a local self-signed identity or ad-hoc signing is used.
DEV_ID="$(security find-identity -v -p codesigning | awk '/"Apple Development:/ {print $2; exit}')"
if [ -n "$DEV_ID" ] && codesign --force -s "$DEV_ID" "$APP"; then STABLE=1; fi
# A stable local identity keeps macOS permissions (Input Monitoring, Device Control) across
# rebuilds; an ad-hoc signature changes every build and silently voids them. The identity
# lives in its own keychain, created once on this Mac (see README). Falls back to ad-hoc.
KC="$HOME/Library/Keychains/steadydim-signing.keychain-db"
[ -n "$DEV_ID" ] || STABLE=0
if [ -z "$DEV_ID" ] && [ -f "$KC" ]; then
  security unlock-keychain -p steadydim "$KC" 2>/dev/null || true
  ID="$(security find-identity -p codesigning "$KC" | awk '/SteadyDim Local Signing/ {print $2; exit}')"
  if [ -n "$ID" ] && codesign --force --keychain "$KC" -s "$ID" "$APP"; then STABLE=1; fi
fi
[ "$STABLE" = 1 ] || codesign --force -s - "$APP"

echo "5/6 stopping the running copy"
pkill -x SteadyDim 2>/dev/null || true
sleep 1

echo "6/6 installing to /Applications"
# Remove the island extension an earlier build installed, if any.
if [ -d "$DEST/Contents/PlugIns/SteadyDimIsland.appex" ]; then
  pluginkit -r "$DEST/Contents/PlugIns/SteadyDimIsland.appex" 2>/dev/null || true
  rm -rf "$DEST/Contents/PlugIns"
fi
ditto "$APP" "$DEST"
touch "$DEST"

# A rebuilt app looks like a different program to macOS, so an older Accessibility grant
# stays listed as "on" but silently stops working. Clear it so the app asks again cleanly.
if [ "$STABLE" != 1 ]; then
  tccutil reset Accessibility local.steadydim >/dev/null 2>&1 || true
  tccutil reset ListenEvent local.steadydim >/dev/null 2>&1 || true
fi

echo
echo "Installed: $DEST"
echo "Launching. Look for the ring icon in the menu bar."
open "$DEST"
