#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/build/VidHubClash.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>VidHubClash</string>
  <key>CFBundleIdentifier</key>
  <string>local.vidhub.clash.redirect</string>
  <key>CFBundleIconFile</key>
  <string>VidHubClash</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>VidHub Clash</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.1</string>
  <key>CFBundleVersion</key>
  <string>2</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

swiftc "$ROOT/Sources/VidHubClash.swift" \
  -o "$APP/Contents/MacOS/VidHubClash" \
  -framework Cocoa

cp "$ROOT/Scripts/vidhub-clash-pf.sh" "$APP/Contents/Resources/vidhub-clash-pf.sh"
cp "$ROOT/Assets/VidHubClash.icns" "$APP/Contents/Resources/VidHubClash.icns"
chmod +x "$APP/Contents/MacOS/VidHubClash" "$APP/Contents/Resources/vidhub-clash-pf.sh"

codesign --force --deep --sign - "$APP" >/dev/null

echo "Built $APP"

