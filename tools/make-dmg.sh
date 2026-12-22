#!/bin/bash
# Builds macrdp.app from build/macrdp with every library it needs inside it
# (FreeRDP, WinPR, OpenSSL and the rest from Homebrew), then a DMG with the
# app and a link to /Applications.
#
#   tools/make-dmg.sh VERSION OUTDIR
#
# Needs: a built build/macrdp, Homebrew's dylibbundler, and the Homebrew
# packages the build used. The app is signed ad hoc (no Apple Developer ID).
set -euo pipefail

version=${1:?version}
out=${2:?output directory}
root=$(cd "$(dirname "$0")/.." && pwd)
app="$out/macrdp.app"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks/ossl-modules" "$app/Contents/Resources"
cp "$root/build/macrdp" "$app/Contents/MacOS/macrdp"
# The encoder test behind the menu (system frameworks only).
cp "$root/build/vtbench" "$app/Contents/MacOS/vtbench"

minos=$(vtool -show-build "$app/Contents/MacOS/macrdp" | awk '/minos/ {print $2; exit}')
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>io.github.t0rr3sp3dr0.macrdp</string>
	<key>CFBundleName</key><string>macrdp</string>
	<key>CFBundleDisplayName</key><string>macrdp</string>
	<key>CFBundleExecutable</key><string>macrdp</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$version</string>
	<key>CFBundleVersion</key><string>$version</string>
	<key>LSMinimumSystemVersion</key><string>${minos:-15.0}</string>
	<key>LSUIElement</key><true/>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSHumanReadableCopyright</key><string>macrdp, an RDP server for macOS</string>
</dict>
</plist>
EOF

# OpenSSL's legacy provider (MD4 and RC4, for NLA), loaded at run time.
legacy="$(brew --prefix openssl@3)/lib/ossl-modules/legacy.dylib"
cp "$legacy" "$app/Contents/Frameworks/ossl-modules/legacy.dylib"
chmod u+w "$app/Contents/Frameworks/ossl-modules/legacy.dylib"

# Copy every Homebrew library the binary and the provider load into
# Contents/Frameworks, and point them there.
dylibbundler -of -b -cd \
	-x "$app/Contents/MacOS/macrdp" \
	-x "$app/Contents/Frameworks/ossl-modules/legacy.dylib" \
	-d "$app/Contents/Frameworks" \
	-p @executable_path/../Frameworks/

# Nothing may still point into Homebrew or the FreeRDP built for CI.
left=$( (otool -L "$app/Contents/MacOS/macrdp"; find "$app/Contents/Frameworks" -name '*.dylib' -exec otool -L {} \;) \
	| grep -E '/(opt/homebrew|usr/local)/|/freerdp-udp/' || true)
if [ -n "$left" ]; then
	echo "error: libraries still point into Homebrew:" >&2
	echo "$left" >&2
	exit 1
fi

# Ad hoc signature: the libraries first, then the app.
find "$app/Contents/Frameworks" -name '*.dylib' -exec codesign --force --sign - {} \;
codesign --force --sign - "$app/Contents/MacOS/vtbench"
codesign --force --sign - --identifier io.github.t0rr3sp3dr0.macrdp "$app"
codesign --verify --strict --verbose=2 "$app"

dmgdir=$(mktemp -d)
cp -R "$app" "$dmgdir/"
ln -s /Applications "$dmgdir/Applications"
rm -f "$out/macrdp-$version.dmg"
hdiutil create -volname "macrdp $version" -srcfolder "$dmgdir" -fs HFS+ -format UDZO \
	"$out/macrdp-$version.dmg"
rm -rf "$dmgdir"
echo "made $out/macrdp-$version.dmg"
