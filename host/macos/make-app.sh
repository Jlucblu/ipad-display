#!/bin/bash
# Builds "iPad Display Host.app" — the macOS host as a menu-bar app, so Screen Recording,
# System Audio Recording and Accessibility belong to the app instead of a terminal.
#
#   host/macos/make-app.sh             build into host/target/
#   host/macos/make-app.sh --install   also copy to /Applications (or ~/Applications) and open it
#
# Signing: SIGN_ID="<identity>" signs with a certificate from your keychain. Without it the app is
# signed ad hoc, and macOS ties the permissions to that exact build: after a rebuild it asks again.
set -euo pipefail
cd "$(dirname "$0")/.."

NAME="iPad Display Host"
BUNDLE_ID="io.github.jlucblu.ipad-display.host"
VERSION=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
APP="target/$NAME.app"

cargo build --release

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp target/release/ipd-host "$APP/Contents/MacOS/ipd-host"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$NAME</string>
    <key>CFBundleDisplayName</key><string>$NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key><string>ipd-host</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSAudioCaptureUsageDescription</key><string>The computer's sound plays on the iPad.</string>
    <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict>
</plist>
PLIST

# icon: the iPad app's drawing, rendered at 1024 px and scaled for every size macOS uses
ICONTMP=$(mktemp -d)
trap 'rm -rf "$ICONTMP"' EXIT
mkdir -p "$ICONTMP/ios"
xcrun swift ../client/ios/icon/make_icon.swift "$ICONTMP/ios" "$ICONTMP/icon.png" >/dev/null
mkdir -p "$ICONTMP/AppIcon.iconset"
for s in 16 32 128 256 512; do
    sips -z $s $s "$ICONTMP/icon.png" --out "$ICONTMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    d=$((s * 2))
    sips -z $d $d "$ICONTMP/icon.png" --out "$ICONTMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONTMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

if [ -n "${SIGN_ID:-}" ]; then
    codesign --force --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$APP"
else
    echo "note: signed ad hoc (set SIGN_ID to keep permissions across rebuilds)"
    codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
fi
codesign --verify --verbose=1 "$APP"
echo "built: host/$APP"

if [ "${1:-}" = "--install" ]; then
    DEST=/Applications
    [ -w "$DEST" ] || DEST="$HOME/Applications"
    mkdir -p "$DEST"
    pkill -x ipd-host 2>/dev/null && sleep 1 || true
    rm -rf "$DEST/$NAME.app"
    cp -R "$APP" "$DEST/"
    echo "installed: $DEST/$NAME.app"
    open "$DEST/$NAME.app"
fi
