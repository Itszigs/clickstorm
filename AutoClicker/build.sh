#!/bin/bash
# Builds AutoClicker.app and a drag-to-install AutoClicker.dmg.
# Requires Xcode Command Line Tools:  xcode-select --install
set -e
cd "$(dirname "$0")"

APP="AutoClicker.app"
VOL="AutoClicker"
DMG="AutoClicker.dmg"

echo "==> Building app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

TMPBIN="$(mktemp -d)"
for arch in arm64 x86_64; do
  swiftc -parse-as-library -swift-version 5 -O \
    -target "$arch-apple-macos13.0" \
    AutoClicker.swift -o "$TMPBIN/AutoClicker-$arch"
done
lipo -create "$TMPBIN"/AutoClicker-* -output "$APP/Contents/MacOS/AutoClicker"

echo "==> Making icon"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s assets/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) assets/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>AutoClicker</string>
  <key>CFBundleDisplayName</key><string>AutoClicker</string>
  <key>CFBundleIdentifier</key><string>local.autoclicker.app</string>
  <key>CFBundleExecutable</key><string>AutoClicker</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP"

echo "==> Building DMG"
hdiutil detach "/Volumes/$VOL" >/dev/null 2>&1 || true
STAGE="$(mktemp -d)/stage"
mkdir -p "$STAGE/.background"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
tiffutil -cathidpicheck assets/dmg-bg.png assets/dmg-bg@2x.png -out "$STAGE/.background/background.tiff"

RW="$(mktemp -d)/rw.dmg"
hdiutil create -srcfolder "$STAGE" -volname "$VOL" -fs HFS+ -format UDRW -ov "$RW" >/dev/null
hdiutil attach "$RW" -readwrite -noverify -noautoopen >/dev/null

echo "==> Styling DMG window (macOS may ask to let Terminal control Finder)"
osascript <<EOF &
tell application "Finder"
  tell disk "$VOL"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 860, 542}
    set opts to the icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 128
    set background picture of opts to file ".background:background.tiff"
    set position of item "$APP" of container window to {165, 190}
    set position of item "Applications" of container window to {495, 190}
    close
    open
    update without registering applications
    delay 2
    close
  end tell
end tell
EOF
OSA=$!
( sleep 90; kill $OSA 2>/dev/null ) &
WD=$!
wait $OSA || echo "Layout step skipped; the DMG still works."
kill $WD 2>/dev/null || true

sync
hdiutil detach "/Volumes/$VOL" >/dev/null
rm -f "$DMG"
hdiutil convert "$RW" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null

echo ""
echo "Done!"
echo "  App: $APP"
echo "  DMG: $DMG   (open it, then drag AutoClicker onto Applications)"
