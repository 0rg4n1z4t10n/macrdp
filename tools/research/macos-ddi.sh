#!/bin/bash
# What Xcode's developer disk image for macOS holds: the CoreDevice services a
# Mac offers when another Mac connects to it as a development device. The
# question is whether it carries Device Hub's live screen (dtremotedisplayd),
# remote input (dtuhidd) and screenshot (dtscreencaptured) daemons, as the
# iOS and tvOS images do. Read only: the images are mounted read-only.
#
#   tools/research/macos-ddi.sh
set -uo pipefail

section() { printf '\n==== %s\n' "$*"; }

section "developer disk images Xcode installed"
for d in /Library/Developer/DeveloperDiskImages /Library/Developer/CoreDevice/CandidateDDIs; do
	echo "-- $d"
	find "$d" -maxdepth 5 2>/dev/null | head -60
done
xcrun devicectl list preferredDDI 2>&1 | head -40

inspect() {
	local image=$1 mnt
	mnt=$(mktemp -d)
	section "image: $image"
	if ! hdiutil attach -readonly -nobrowse -noverify -mountpoint "$mnt" "$image" >/dev/null 2>&1; then
		echo "could not mount"
		return
	fi
	echo "-- launchd jobs"
	find "$mnt" \( -path '*LaunchDaemons/*.plist' -o -path '*LaunchAgents/*.plist' \) 2>/dev/null | sort | sed "s#$mnt##"
	echo "-- programs"
	find "$mnt" -type f -perm -111 2>/dev/null | sed "s#$mnt##" | sort | head -200
	echo "-- services they offer over RemoteXPC, and CoreDevice features they name"
	find "$mnt" \( -path '*LaunchDaemons/*.plist' -o -path '*LaunchAgents/*.plist' \) 2>/dev/null | while read -r p; do
		local label prog
		label=$(plutil -extract Label raw -o - "$p" 2>/dev/null)
		echo "  job $label"
		plutil -extract RemoteServices xml1 -o - "$p" 2>/dev/null | grep -E '<key>com\.' |
			sed -E 's/.*<key>(.*)<\/key>.*/    service \1/'
		prog=$(plutil -extract ProgramArguments.0 raw -o - "$p" 2>/dev/null || plutil -extract Program raw -o - "$p" 2>/dev/null)
		[ -n "$prog" ] && [ -f "$mnt$prog" ] && {
			strings -a "$mnt$prog" | grep -E '^com\.apple\.coredevice\.(feature|service)' | sort -u | sed 's/^/    names /'
			codesign -d --entitlements - --xml "$mnt$prog" 2>/dev/null | plutil -convert xml1 -o - - 2>/dev/null |
				grep -E '<key>' | sed -E 's/.*<key>(.*)<\/key>.*/    entitlement \1/' | sort -u
		}
	done
	# A cryptex inside the image is itself a disk image.
	find "$mnt" -maxdepth 4 \( -name '*.dmg' -o -name '*.cryptex' \) 2>/dev/null | while read -r inner; do
		echo "-- contains $inner"
	done
	hdiutil detach "$mnt" >/dev/null 2>&1
}

while IFS= read -r img; do inspect "$img"; done < <(
	find /Library/Developer/DeveloperDiskImages /Library/Developer/CoreDevice/CandidateDDIs \
		-name '*.dmg' 2>/dev/null | grep -iE 'macos|iOS_DDI' | sort)

section "the same daemons anywhere in the images, by name"
for img in $(find /Library/Developer/DeveloperDiskImages /Library/Developer/CoreDevice/CandidateDDIs -name '*.dmg' 2>/dev/null); do
	mnt=$(mktemp -d)
	hdiutil attach -readonly -nobrowse -noverify -mountpoint "$mnt" "$img" >/dev/null 2>&1 || continue
	echo "-- $img"
	find "$mnt" -name 'dt*d' -type f 2>/dev/null | sed "s#$mnt##" | sort
	hdiutil detach "$mnt" >/dev/null 2>&1
done
