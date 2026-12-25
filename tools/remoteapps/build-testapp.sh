#!/bin/bash
# Builds build/WinTestApp.app (wintestapp.m).
set -euo pipefail
cd "$(dirname "$0")/../.."
app=build/WinTestApp.app
mkdir -p "$app/Contents/MacOS"
clang -fobjc-arc -O2 -Wall -mmacosx-version-min=14.0 -o "$app/Contents/MacOS/WinTestApp" \
	tools/remoteapps/wintestapp.m -framework AppKit -framework QuartzCore
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>WinTestApp</string>
<key>CFBundleExecutable</key><string>WinTestApp</string>
<key>CFBundleIdentifier</key><string>io.github.t0rr3sp3dr0.macrdp.wintest</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
