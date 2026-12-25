#!/bin/bash
# Builds viewerhost (viewerhost.m) with OpenSSL's static libraries.
#
#   tools/remoteapps/build-viewerhost.sh OUT
set -euo pipefail
out=${1:?output file}
cd "$(dirname "$0")/../.."
ssl=$(brew --prefix openssl@3)
mkdir -p "$(dirname "$out")"
pids=()
objects=$(mktemp -d)
for f in tools/remoteapps/viewerhost.m server/{viewer,modes,guide,viewerencoder,viewerlink,remoteapps,windowstream,appaudio,agent,input,gestures,direct,slider,cursor,capture,encoder,vdisplay,auth,ask}.m server/{settings,askcode}.c transport/*.c; do
	arc=; [ "${f##*.}" = m ] && arc=-fobjc-arc
	clang $arc -O2 -Wall -Wextra -Wno-unused-parameter -Wno-unused-result -mmacosx-version-min=14.0 \
		-DMRDP_NO_RDP -Iserver -I"$ssl/include" -c "$f" -o "$objects/$(basename "$f").o" &
	pids+=($!)
done
rc=0
for p in "${pids[@]}"; do wait "$p" || rc=1; done
[ $rc = 0 ] || exit 1
frameworks=()
for f in Foundation AppKit QuartzCore CoreGraphics CoreMedia CoreVideo VideoToolbox ScreenCaptureKit IOSurface \
	ApplicationServices OpenDirectory ImageIO; do frameworks+=(-framework "$f"); done
clang -mmacosx-version-min=14.0 "$objects"/*.o "$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a" "${frameworks[@]}" -lcompression -o "$out"
rm -rf "$objects"
