#!/bin/bash
# Reads how Apple's own fast Mac-to-Mac paths are built, on the Mac this runs on:
# Screen Sharing (and its High Performance mode), Sidecar, Universal Control,
# iPhone Mirroring, and the CoreDevice / Device Hub pieces. Read only: it lists
# files, entitlements, linked libraries, imported functions and strings, and
# changes nothing on the Mac.
#
#   tools/research/apple-paths.sh OUTDIR IMAGESCAN
#
# IMAGESCAN is the built tools/research/imagescan, which reads libraries that
# live only in the dyld shared cache.
set -uo pipefail
out=${1:?output directory}
scan=${2:?imagescan binary}
mkdir -p "$out"

section() { printf '\n==== %s\n' "$*"; }

# Functions, keys and strings worth looking for: private capture in SkyLight /
# CoreGraphics, VideoToolbox settings, input injection, transport.
capture_re='SLS[A-Za-z]*(Capture|Stream|Surface|Shadow|Virtual)|CGS[A-Za-z]*(Capture|Stream)|CGDisplayStream|SCStream|SCContentFilter|SCScreenshot|IOSurface(Create|Lookup)|CGVirtualDisplay|RemoteDisplay'
vt_re='kVT[A-Za-z_]*|VTCompression|VTDecompression|EnableLowLatency|LowLatency|HEVC|hvc1|hevc|ProRes|444|LTR|ReferenceBuffer|SliceCount|MaxFrameDelay|PrioritizeEncodingSpeed|SpatialAdaptiveQP|RealTime'
input_re='CGEventPost|CGEventCreate|CGSPostEvent|SLSPostEvent|SLEvent|IOHIDUserDevice|IOHIDEventSystemClient|IOHIDEventCreate|IOHIDPostEvent|HIDVirtual|VirtualHID|kIOHID|AXUIElementPost|universalhid|digitizer'
net_re='QUIC|quic|nw_|Network\.framework|RTP|RTCP|SRTP|UDP|AWDL|IDS|AVConference|VCSession|VCMediaStream|FEC|DTLS|TLS'

dump_binary() {
	local f=$1 name
	name=$(basename "$f" | tr ' ' '_')
	[ -e "$f" ] || { echo "missing: $f"; return; }
	section "binary: $f"
	file "$f" | sed 's/^/  /'
	echo "-- entitlements"
	codesign -d --entitlements - --xml "$f" 2>/dev/null | plutil -convert xml1 -o - - 2>/dev/null |
		grep -E '<key>' | sed -E 's/.*<key>(.*)<\/key>.*/  \1/' | sort -u
	echo "-- linked libraries"
	otool -L "$f" 2>/dev/null | tail -n +2 | awk '{print "  " $1}' | sort -u
	echo "-- imported functions and data (capture, encode, input, network)"
	{ dyld_info -imports "$f" 2>/dev/null || nm -u "$f" 2>/dev/null; } |
		grep -oE '_[A-Za-z_][A-Za-z0-9_$]*' | grep -E "$capture_re|$vt_re|$input_re|$net_re" | sed 's/^/  /' | sort -u | head -300
	echo "-- strings (capture, encode, input, network)"
	strings -a "$f" 2>/dev/null | grep -E "$capture_re|$vt_re|$input_re|$net_re" | sort -u | head -300 | sed 's/^/  /'
	strings -a "$f" > "$out/strings-$name.txt" 2>/dev/null
}

dump_library() {
	local lib=$1
	section "library (shared cache): $lib"
	echo "-- linked libraries"
	dyld_info -linked_dylibs "$lib" 2>/dev/null | tail -n +2 | sed 's/^/ /' | head -80
	echo "-- imported functions and data (capture, encode, input, network)"
	dyld_info -imports "$lib" 2>/dev/null | grep -oE '_[A-Za-z_][A-Za-z0-9_$]*' |
		grep -E "$capture_re|$vt_re|$input_re|$net_re" | sed 's/^/  /' | sort -u | head -300
	echo "-- classes"
	"$scan" "$lib" '.' classes 2>&1 | head -200 | sed 's/^/  /'
	echo "-- strings and selectors (capture, encode, input, network)"
	"$scan" "$lib" "$capture_re|$vt_re|$input_re|$net_re" all 2>&1 | head -400 | sed 's/^/  /'
}

{
section "system"
sw_vers
uname -m
sysctl -n hw.model machdep.cpu.brand_string 2>/dev/null
xcodebuild -version 2>/dev/null | head -2
xcode-select -p
system_profiler SPDisplaysDataType 2>/dev/null | sed -n '1,40p'

section "where the pieces live"
for d in /System/Library/CoreServices/RemoteManagement /System/Library/CoreServices/Applications \
	/System/Applications /usr/libexec /System/Library/CoreServices; do
	echo "-- $d"
	ls "$d" 2>/dev/null | grep -iE 'screen|sidecar|continuity|universal|mirror|remote|airplay|rapport|hid|display|devicehub|coredevice' | sed 's/^/  /'
done
echo "-- private frameworks"
# Frameworks in the shared cache still have their bundle folders on disk.
ls /System/Library/PrivateFrameworks 2>/dev/null |
	grep -iE 'screen|sidecar|continuity|universal|mirror|remote|airplay|rapport|hid|display|conference|coredevice|devicekit|replicator|oneness|skylight' |
	sed 's/^/  /'
echo "-- developer frameworks"
ls /Library/Developer/PrivateFrameworks 2>/dev/null | sed 's/^/  /'
} > "$out/00-overview.txt" 2>&1

# The programs on disk.
bins=(
	"/System/Library/CoreServices/RemoteManagement/screensharingd.bundle/Contents/MacOS/screensharingd"
	"/System/Library/CoreServices/RemoteManagement/ScreensharingAgent.bundle/Contents/MacOS/ScreensharingAgent"
	"/System/Library/CoreServices/RemoteManagement/SSMenuAgent.app/Contents/MacOS/SSMenuAgent"
	"/System/Library/CoreServices/Applications/Screen Sharing.app/Contents/MacOS/Screen Sharing"
	"/System/Applications/Utilities/Screen Sharing.app/Contents/MacOS/Screen Sharing"
	"/usr/libexec/SidecarRelay"
	"/usr/libexec/sidecarrelay"
	"/System/Library/CoreServices/UniversalControl.app/Contents/MacOS/UniversalControl"
	"/System/Applications/iPhone Mirroring.app/Contents/MacOS/iPhone Mirroring"
	"/usr/libexec/remoted"
	"/usr/libexec/remotepairingd"
	"/usr/libexec/remotectl"
	"/usr/libexec/rapportd"
	"/usr/libexec/sharingd"
	"/usr/libexec/AirPlayXPCHelper"
)
# Anything else with a matching name, found rather than guessed.
while IFS= read -r f; do bins+=("$f"); done < <(
	find /System/Library/CoreServices /usr/libexec /System/Applications /System/Library/PrivateFrameworks \
		-maxdepth 6 -type f -perm -111 \
		\( -iname '*screenshar*' -o -iname '*sidecar*' -o -iname '*screencontinuity*' -o -iname '*mirroring*' \
		-o -iname '*remotedisplay*' -o -iname '*universalcontrol*' \) 2>/dev/null | sort -u)
for f in "${bins[@]}"; do dump_binary "$f"; done > "$out/10-binaries.txt" 2>&1

# Frameworks in the shared cache.
libs=(
	/System/Library/PrivateFrameworks/ScreenSharing.framework/ScreenSharing
	/System/Library/PrivateFrameworks/ScreenSharingKit.framework/ScreenSharingKit
	/System/Library/PrivateFrameworks/ScreenSharingServer.framework/ScreenSharingServer
	/System/Library/PrivateFrameworks/SidecarCore.framework/SidecarCore
	/System/Library/PrivateFrameworks/SidecarUI.framework/SidecarUI
	/System/Library/PrivateFrameworks/ScreenContinuityServices.framework/ScreenContinuityServices
	/System/Library/PrivateFrameworks/UniversalControl.framework/UniversalControl
	/System/Library/PrivateFrameworks/AVConference.framework/AVConference
	/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight
	/System/Library/PrivateFrameworks/RemoteDisplay.framework/RemoteDisplay
	/System/Library/PrivateFrameworks/RemoteXPC.framework/RemoteXPC
	/System/Library/PrivateFrameworks/RemoteServiceDiscovery.framework/RemoteServiceDiscovery
	/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit
)
while IFS= read -r d; do
	n=$(basename "$d" .framework)
	libs+=("$d/$n")
done < <(ls -d /System/Library/PrivateFrameworks/*.framework 2>/dev/null |
	grep -iE 'screenshar|sidecar|screencontinuity|remotedisplay|universalcontrol|replicator|oneness')
printf '%s\n' "${libs[@]}" | sort -u | while read -r l; do dump_library "$l"; done > "$out/20-libraries.txt" 2>&1

# Which private capture functions SkyLight offers at all, by name.
{
section "SkyLight capture, stream and virtual display functions"
dyld_info -exports /System/Library/PrivateFrameworks/SkyLight.framework/SkyLight 2>/dev/null |
	grep -E 'Capture|DisplayStream|Shadow|VirtualDisplay|HWCapture|FrameBuffer|Framebuffer' | awk '{print "  " $NF}' | sort -u
section "CoreGraphics capture and virtual display functions"
dyld_info -exports /System/Library/Frameworks/CoreGraphics.framework/CoreGraphics 2>/dev/null |
	grep -E 'Capture|DisplayStream|VirtualDisplay|HWCapture' | awk '{print "  " $NF}' | sort -u
section "IOKit HID injection functions"
dyld_info -exports /System/Library/Frameworks/IOKit.framework/IOKit 2>/dev/null |
	grep -E 'IOHIDUserDevice|IOHIDEventSystemClientDispatch|IOHIDPostEvent|IOHIDEventCreate(Keyboard|Digitizer|Pointer|Scroll)' |
	awk '{print "  " $NF}' | sort -u
} > "$out/30-private-functions.txt" 2>&1

# CoreDevice: can a Mac be a target, and does macOS ship the device-side services?
{
section "CoreDevice frameworks and tools"
ls -la /Library/Developer/PrivateFrameworks 2>/dev/null
xcrun --find devicectl 2>/dev/null && xcrun devicectl --version 2>/dev/null
section "devicectl: devices this Mac sees (does it list itself?)"
xcrun devicectl list devices --json-output /tmp/devices.json >/dev/null 2>&1; cat /tmp/devices.json 2>/dev/null | head -80
xcrun devicectl list devices 2>&1 | head -20
section "devicectl commands"
xcrun devicectl help 2>&1 | head -60
xcrun devicectl device help 2>&1 | head -80
section "remotectl: RemoteXPC devices and services on this Mac"
remotectl list 2>&1 | head -40
sudo -n remotectl dumpstate 2>&1 | head -200
section "launchd services macOS offers over RemoteXPC (RemoteServices key)"
for p in /System/Library/LaunchDaemons/*.plist /System/Library/LaunchAgents/*.plist; do
	if plutil -extract RemoteServices xml1 -o - "$p" >/dev/null 2>&1; then
		echo "-- $p"
		plutil -extract RemoteServices xml1 -o - "$p" 2>/dev/null | grep -E '<key>' | sed -E 's/.*<key>(.*)<\/key>.*/  \1/'
	fi
done
section "launchd: remoted and remotepairingd"
for p in /System/Library/LaunchDaemons/com.apple.remoted.plist /System/Library/LaunchDaemons/com.apple.remotepairingd.plist \
	/System/Library/LaunchAgents/com.apple.remotepairingd.plist; do
	[ -f "$p" ] && { echo "-- $p"; plutil -p "$p"; }
done
section "Device-side CoreDevice daemons anywhere on this Mac (dtremotedisplayd, dtuhidd, dtscreencaptured, dtdeviceinfod)"
find /System /usr /Library /Applications/Xcode*.app -maxdepth 10 \
	\( -name 'dtremotedisplayd*' -o -name 'dtuhidd*' -o -name 'dtscreencaptured*' -o -name 'dtdeviceinfod*' \
	-o -name 'dtappserviced*' -o -name '*DDI*.dmg' -o -name 'CoreDeviceDDIs' \) 2>/dev/null | head -40
section "Developer disk images"
ls -la /Library/Developer/DeveloperDiskImages 2>/dev/null
find /Applications/Xcode*.app/Contents -maxdepth 6 -iname '*DeveloperDiskImage*' 2>/dev/null | head
section "CoreDevice: feature identifiers and platforms it knows"
for lib in /Library/Developer/PrivateFrameworks/CoreDevice.framework/CoreDevice \
	/Library/Developer/PrivateFrameworks/CoreDevice.framework/Versions/A/CoreDevice; do
	[ -e "$lib" ] || continue
	echo "-- $lib"
	strings -a "$lib" | grep -E '^com\.apple\.coredevice\.(feature|service|action)' | sort -u | head -300
	echo "-- platform and Mac-target strings"
	strings -a "$lib" | grep -iE 'macOS|\bmac\b|localhost|thisMac|hostDevice|isLocal' | sort -u | head -80
	break
done
section "Mac's own CoreDevice-style services (com.apple.coredevice.* in launchd)"
grep -l 'coredevice' /System/Library/LaunchDaemons/*.plist /System/Library/LaunchAgents/*.plist /Library/LaunchDaemons/*.plist 2>/dev/null
launchctl print system 2>/dev/null | grep -iE 'remote|coredevice|devicehub|dt[a-z]+d' | head -40
} > "$out/40-coredevice.txt" 2>&1

ls -la "$out"
