#!/bin/bash
# CI: an RDP client while this Mac lets others only watch: it gets the picture,
# and neither moves the pointer nor shares its clipboard. Needs build/macrdp and
# build/rdptest. MACRDP_PASSWORD is the password macrdp checks.
#
#   tools/modes/rdp.sh [OUTDIR]
set -uo pipefail
out=${1:-out/modes-rdp}
mkdir -p "$out"
printf '#import <CoreGraphics/CoreGraphics.h>\n#include <stdio.h>\nint main(void) { CGPoint p = CGEventGetLocation(CGEventCreate(NULL)); printf("%%.0f,%%.0f\\n", p.x, p.y); }\n' \
	> "$out/pointer.m"
clang -o "$out/pointer" "$out/pointer.m" -framework CoreGraphics -framework CoreFoundation || exit 1
rc=0
session() { # what others may do, port
	./build/macrdp --port "$2" --viewer-port $(($2 + 100)) --auth password --verbose --no-audio --set "others-may=$1" \
		> "$out/server-$1.log" 2>&1 &
	local pid=$!
	sleep 3
	printf 'on the Mac' | pbcopy
	local before after
	before=$("$out/pointer")
	perl -e 'alarm 40; exec @ARGV' ./build/rdptest --seconds 8 --min-frames 1 --move-mouse --screenshot "$out/client-$1.bmp" \
		--clip-send 'from the client' "/v:127.0.0.1:$2" /u:runner "/p:$MACRDP_PASSWORD" /cert:ignore /sec:tls /gfx:avc420 \
		/log-level:WARN > "$out/client-$1.log" 2>&1 || { echo "FAIL  $1: no picture"; tail -20 "$out/client-$1.log"; rc=1; }
	after=$("$out/pointer")
	# Kept as a promise that the client fills in, so gone once it leaves.
	local offered given
	offered=$(grep -c "offering it to Mac apps" "$out/server-$1.log")
	given=$(grep -c "clipboard from server" "$out/client-$1.log")
	kill $pid
	echo "$1: the pointer went from $before to $after, the client's clipboard was offered $offered times, the Mac's given $given"
	if [ "$1" = watch ]; then
		[ "$before" = "$after" ] && [ "$offered" = 0 ] && [ "$given" = 0 ] || { echo "FAIL  watching did something"; rc=1; }
		grep -a "mode watch" "$out/server-$1.log" || true
	else
		[ "$before" != "$after" ] && [ "$offered" != 0 ] || { echo "FAIL  controlling did nothing"; rc=1; }
	fi
	sips -s format png "$out/client-$1.bmp" --out "$out/client-$1.png" > /dev/null 2>&1
	rm -f "$out/client-$1.bmp"
}
session watch 3421
session control 3422
exit $rc
