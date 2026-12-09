#!/bin/zsh
# Builds test/MockGame.app, a local stand-in for the Puffer Party screen.
set -euo pipefail
cd "$(dirname "$0")"
APP=MockGame.app
rm -rf $APP; mkdir -p $APP/Contents/MacOS
swiftc -O -parse-as-library -target arm64-apple-macos14.0 -o $APP/Contents/MacOS/MockGame MockGame.swift
cat > $APP/Contents/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>MockGame</string>
  <key>CFBundleIdentifier</key><string>local.krillionhunter.mockgame</string>
  <key>CFBundleExecutable</key><string>MockGame</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign --force --sign - $APP >/dev/null 2>&1 || true
echo "Built $(pwd)/$APP"
