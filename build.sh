#!/bin/zsh
# Build → install to /Applications/RC Launcher.app → launch
set -e
cd "$(dirname "$0")"
APP="build/RC Launcher.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
swiftc -parse-as-library -O -target arm64-apple-macos14 Sources/main.swift -o "$APP/Contents/MacOS/RCLauncher"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>RC Launcher</string>
  <key>CFBundleIdentifier</key><string>com.strum.rclauncher</string>
  <key>CFBundleExecutable</key><string>RCLauncher</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
pkill -x RCLauncher 2>/dev/null && sleep 2 || true
rm -rf "/Applications/RC Launcher.app"
cp -R "$APP" /Applications/
open "/Applications/RC Launcher.app"
echo "installed & launched"
