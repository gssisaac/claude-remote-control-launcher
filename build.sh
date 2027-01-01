#!/bin/zsh
# Build → install to /Applications/Claude Remote Control Launcher.app → launch
set -e
cd "$(dirname "$0")"
NAME="Claude Remote Control Launcher"
APP="build/$NAME.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"
[ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/"
# Universal binary (Apple silicon + Intel)
for arch in arm64 x86_64; do
  swiftc -parse-as-library -O -target $arch-apple-macos14 Sources/main.swift -o "build/RCLauncher-$arch"
done
lipo -create build/RCLauncher-arm64 build/RCLauncher-x86_64 -output "$APP/Contents/MacOS/RCLauncher"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleIdentifier</key><string>com.strum.rclauncher</string>
  <key>CFBundleExecutable</key><string>RCLauncher</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.3.1</string>
  <key>CFBundleVersion</key><string>5</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
[ "$1" = "--no-install" ] && { echo "built $APP"; exit 0; }
pkill -x RCLauncher 2>/dev/null && sleep 2 || true
rm -rf "/Applications/RC Launcher.app" "/Applications/$NAME.app"   # (old name too)
cp -R "$APP" /Applications/
open "/Applications/$NAME.app"
echo "installed & launched"
