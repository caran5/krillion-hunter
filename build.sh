#!/bin/zsh
# Builds KrillionHunter.app in this folder. Usage: ./build.sh
set -euo pipefail
cd "$(dirname "$0")"

APP="KrillionHunter.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -parse-as-library -target arm64-apple-macos14.0 \
  -o "$APP/Contents/MacOS/KrillionHunter" Sources/KrillionHunter.swift

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Krillion Hunter</string>
  <key>CFBundleDisplayName</key><string>Krillion Hunter</string>
  <key>CFBundleIdentifier</key><string>local.krillionhunter</string>
  <key>CFBundleExecutable</key><string>KrillionHunter</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

# Signed with a local self-signed certificate ("Krillion Hunter Local Signing" in the login keychain)
# so macOS keeps Screen Recording/Accessibility permission across rebuilds. Falls back to ad-hoc.
if security find-identity -p codesigning | grep -q "Krillion Hunter Local Signing"; then
  codesign --force --sign "Krillion Hunter Local Signing" "$APP"
else
  codesign --force --sign - "$APP"
fi
echo "Built $(pwd)/$APP"
