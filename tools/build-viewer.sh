#!/bin/bash
# Builds the macrdp viewer from viewer/ with the Swift compiler alone (no
# Xcode project): the Mac app in a DMG, the iPhone and iPad app as an unsigned
# IPA (sign it with your own Apple Developer account to install it), and
# macrdp-bench, the headless viewer CI measures the stream with.
#
#   tools/build-viewer.sh VERSION OUTDIR [bench]
#
# With "bench", only macrdp-bench is built (into OUTDIR).
set -euo pipefail

version=${1:?version}
out=${2:?output directory}
what=${3:-all}
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$out"
out=$(cd "$out" && pwd)
cd "$root"

core=(viewer/Core/*.swift)
objects=$(mktemp -d)
transport() { # sdk, target: compiles transport/ and sets "c" to what swiftc needs of it
	c=(-import-objc-header viewer/Core/transport.h)
	local f
	for f in dgram dglink fec; do
		xcrun -sdk "$1" clang -target "$2" -O2 -Wall -Wextra -c "transport/$f.c" -o "$objects/$f-$2.o"
		c+=("$objects/$f-$2.o")
	done
}
app=(viewer/App/*.swift viewer/Apps/*.swift)
swiftflags=(-swift-version 5 -O -whole-module-optimization)

# The headless viewer, for this Mac.
transport macosx "$(uname -m)-apple-macos14.0"
xcrun -sdk macosx swiftc "${swiftflags[@]}" -target "$(uname -m)-apple-macos14.0" \
	"${c[@]}" "${core[@]}" viewer/Bench/main.swift -o "$out/macrdp-bench"
codesign --force --sign - "$out/macrdp-bench"
# The same for an app's windows (docs/remote-apps.md).
xcrun -sdk macosx swiftc "${swiftflags[@]}" -target "$(uname -m)-apple-macos14.0" \
	"${c[@]}" "${core[@]}" viewer/AppsBench/main.swift -o "$out/macrdp-apps-bench"
codesign --force --sign - "$out/macrdp-apps-bench"
# And for a trackpad's gestures (tools/gestures).
xcrun -sdk macosx swiftc "${swiftflags[@]}" -target "$(uname -m)-apple-macos14.0" \
	"${c[@]}" "${core[@]}" viewer/Apps/TrackpadGestures.swift viewer/GestureBench/main.swift -o "$out/macrdp-gesture-bench"
codesign --force --sign - "$out/macrdp-gesture-bench"
# And for watching and pointing things out (tools/modes).
xcrun -sdk macosx swiftc "${swiftflags[@]}" -target "$(uname -m)-apple-macos14.0" \
	"${c[@]}" "${core[@]}" viewer/ModesBench/main.swift -o "$out/macrdp-modes-bench"
codesign --force --sign - "$out/macrdp-modes-bench"
[ "$what" = bench ] && exit 0

plist_common() { # name, executable, identifier
	cat <<PLIST
	<key>CFBundleName</key><string>$1</string>
	<key>CFBundleDisplayName</key><string>$1</string>
	<key>CFBundleExecutable</key><string>$2</string>
	<key>CFBundleIdentifier</key><string>$3</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$version</string>
	<key>CFBundleVersion</key><string>$version</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>NSLocalNetworkUsageDescription</key><string>macrdp Viewer finds the Macs running macrdp on your network and connects to them.</string>
	<key>NSBonjourServices</key><array><string>_macrdp._tcp</string></array>
PLIST
}

# ---- The Mac app ----
tmp=$(mktemp -d)
for arch in arm64 x86_64; do
	transport macosx "$arch-apple-macos14.0"
	xcrun -sdk macosx swiftc "${swiftflags[@]}" -parse-as-library -target "$arch-apple-macos14.0" \
		"${c[@]}" "${core[@]}" "${app[@]}" -o "$tmp/viewer-$arch"
done
mac="$out/macrdp Viewer.app"
rm -rf "$mac"
mkdir -p "$mac/Contents/MacOS" "$mac/Contents/Resources" "$mac/Contents/Helpers"
lipo -create "$tmp/viewer-arm64" "$tmp/viewer-x86_64" -output "$mac/Contents/MacOS/macrdp-viewer"
cat > "$mac/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
$(plist_common "macrdp Viewer" macrdp-viewer io.github.t0rr3sp3dr0.macrdp.viewer)
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST
# What the viewer makes remote apps from (viewer/Apps/RemoteAppBundle.swift).
cp "$mac/Contents/MacOS/macrdp-viewer" "$mac/Contents/Helpers/macrdp-app"
codesign --force --sign - --identifier io.github.t0rr3sp3dr0.macrdp.app "$mac/Contents/Helpers/macrdp-app"
codesign --force --sign - --identifier io.github.t0rr3sp3dr0.macrdp.viewer "$mac"
codesign --verify --strict "$mac"

dmgdir=$(mktemp -d)
cp -R "$mac" "$dmgdir/"
ln -s /Applications "$dmgdir/Applications"
rm -f "$out/macrdp-viewer-$version.dmg"
hdiutil create -volname "macrdp Viewer $version" -srcfolder "$dmgdir" -fs HFS+ -format UDZO \
	"$out/macrdp-viewer-$version.dmg"
rm -rf "$dmgdir"

# ---- The iPhone and iPad app ----
payload="$tmp/Payload"
ios="$payload/macrdp Viewer.app"
mkdir -p "$ios"
transport iphoneos arm64-apple-ios17.0
xcrun -sdk iphoneos swiftc "${swiftflags[@]}" -parse-as-library -target arm64-apple-ios17.0 \
	"${c[@]}" "${core[@]}" "${app[@]}" -o "$ios/macrdp-viewer"
sdkver=$(xcrun -sdk iphoneos --show-sdk-version)
cat > "$ios/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
$(plist_common "macrdp Viewer" macrdp-viewer io.github.t0rr3sp3dr0.macrdp.viewer)
	<key>MinimumOSVersion</key><string>17.0</string>
	<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
	<key>DTPlatformName</key><string>iphoneos</string>
	<key>DTPlatformVersion</key><string>$sdkver</string>
	<key>DTSDKName</key><string>iphoneos$sdkver</string>
	<key>LSRequiresIPhoneOS</key><true/>
	<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
	<key>UIRequiredDeviceCapabilities</key><array><string>arm64</string></array>
	<key>UILaunchScreen</key><dict/>
	<key>UIApplicationSupportsIndirectInputEvents</key><true/>
	<key>UIRequiresFullScreen</key><true/>
	<key>UIStatusBarHidden</key><true/>
	<key>UISupportedInterfaceOrientations</key>
	<array>
		<string>UIInterfaceOrientationLandscapeLeft</string>
		<string>UIInterfaceOrientationLandscapeRight</string>
		<string>UIInterfaceOrientationPortrait</string>
	</array>
	<key>UISupportedInterfaceOrientations~ipad</key>
	<array>
		<string>UIInterfaceOrientationLandscapeLeft</string>
		<string>UIInterfaceOrientationLandscapeRight</string>
		<string>UIInterfaceOrientationPortrait</string>
		<string>UIInterfaceOrientationPortraitUpsideDown</string>
	</array>
	<key>UIApplicationSceneManifest</key>
	<dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
</dict>
</plist>
PLIST
plutil -lint "$ios/Info.plist" "$mac/Contents/Info.plist"
printf 'APPL????' > "$ios/PkgInfo"
rm -f "$out/macrdp-viewer-$version.ipa"
(cd "$tmp" && zip -qry "$out/macrdp-viewer-$version.ipa" Payload)
rm -rf "$tmp"
ls -la "$out"
