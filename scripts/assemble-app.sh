#!/bin/zsh
# Assemble JoyConBridge.app from the SwiftPM build product.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT/.build/release"
# Keep the intermediate .app under .build so Spotlight/Launchpad only sees
# the copy installed in /Applications — not a duplicate app in dist/.
APP="$ROOT/.build/JoyConBridge.app"

echo "==> swift build (release)"
swift build -c release --disable-sandbox --package-path "$ROOT"

echo "==> building icon"
ICNS="$ROOT/Resources/AppIcon.icns"
if [[ -f "$ROOT/Resources/AppIcon.png" && (! -f "$ICNS" || "$ROOT/Resources/AppIcon.png" -nt "$ICNS") ]]; then
    rm -rf "$ROOT/Resources/AppIcon.iconset"
    mkdir -p "$ROOT/Resources/AppIcon.iconset"
    for s in 16 32 128 256 512; do
        sips -z $s $s "$ROOT/Resources/AppIcon.png" --out "$ROOT/Resources/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
        d=$((s*2))
        sips -z $d $d "$ROOT/Resources/AppIcon.png" --out "$ROOT/Resources/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$ROOT/Resources/AppIcon.iconset" -o "$ICNS"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BUILD_DIR/JoyConBridge" "$APP/Contents/MacOS/JoyConBridge"
[[ -f "$ICNS" ]] && cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>JoyConBridge</string>
    <key>CFBundleDisplayName</key>
    <string>JoyConBridge</string>
    <key>CFBundleIdentifier</key>
    <string>dev.astris.joyconbridge</string>
    <key>CFBundleVersion</key>
    <string>1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleExecutable</key>
    <string>JoyConBridge</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Joy-Con DSU motion bridge for Astris</string>
</dict>
</plist>
PLIST

codesign --force --deep -s - "$APP" 2>/dev/null || true
echo "==> assembled $APP"

# ---- DMG (drag-to-install: app + /Applications symlink) ----
VERSION="1.0"
DMG="$ROOT/dist/JoyConBridge-$VERSION-macOS.dmg"
STAGING="$ROOT/.build/dmg-staging"
echo "==> building DMG"
rm -rf "$STAGING"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
rm -f "$DMG"
hdiutil create -volname "JoyConBridge $VERSION" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null
echo "==> built $DMG"

# ---- PKG (installer that drops the app into /Applications) ----
PKG="$ROOT/dist/JoyConBridge-$VERSION-macOS.pkg"
PKGROOT="$ROOT/.build/pkgroot"
echo "==> building PKG"
rm -rf "$PKGROOT"
mkdir -p "$PKGROOT/Applications"
cp -R "$APP" "$PKGROOT/Applications/"
rm -f "$PKG"
pkgbuild \
    --root "$PKGROOT" \
    --identifier dev.astris.joyconbridge \
    --version "$VERSION" \
    --install-location / \
    "$PKG" >/dev/null
echo "==> built $PKG"

echo "==> done. installable artifacts in $ROOT/dist:"
ls -lh "$ROOT/dist"
