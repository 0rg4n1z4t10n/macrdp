#!/bin/bash
# CI: macrdp Viewer's benchmark against macrdp (viewerhost), pictures of a
# scrolling page, over each network of nets.h, by TCP and by UDP; and that UDP
# steps aside where it does not get through.
#
#   tools/transport/viewer.sh SECONDS [networks...]
set -uo pipefail
cd "$(dirname "$0")/../.."
seconds=${1:-12}
shift || true
export MACRDP_PASSWORD=ci-secret
mkdir -p build
[ -x build/viewer/macrdp-bench ] || tools/build-viewer.sh 0.0.0 build/viewer bench || exit 1
[ -x build/viewerhost ] || tools/remoteapps/build-viewerhost.sh build/viewerhost || exit 1
clang -fobjc-arc -O2 -Wall -mmacosx-version-min=14.0 -o build/motion tools/transport/motion.m -framework AppKit -framework QuartzCore || exit 1
clang -O2 -Wall -o build/badnet tools/transport/badnet.c || exit 1
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test -keyout build/key.pem -out build/cert.pem 2> /dev/null
now=/tmp/badnet
echo clean > $now
sudo build/badnet $now &
build/viewerhost 3402 build/cert.pem build/key.pem --set capture-detail=best > build/viewerhost.log 2>&1 &
host=$!
build/motion 3000 &
motion=$!
trap 'kill $host $motion; sudo pkill -x badnet' EXIT
sleep 3
rc=0
bench() { # network, then options
	echo "$1" > $now
	sleep 0.2
	perl -e 'alarm shift; exec @ARGV' $((seconds + 25)) build/viewer/macrdp-bench --host 10.77.0.2 --port 3402 --user runner --seconds "$seconds" "${@:2}" |
		grep -a "error\|timestamps\|pictures,\|gaps\|UDP" | sed "s/^macrdp-bench: /$1 ${*:$#}: /" | grep -v "Mbit/s  latency" || true
	[ "${PIPESTATUS[0]}" = 0 ] || rc=1
	sleep 1
}
for name in ${*:-clean clean clean clean wifi wifi loss1 loss3 bursts gaps jitter}; do
	bench "$name" --tcp
	bench "$name" --expect-udp
done
if [ $# = 0 ]; then
	echo "---- UDP blocked"
	bench noudp --expect-tcp
fi
kill -0 $host || { echo "error: viewerhost is gone"; rc=1; }
echo "---- macrdp's log"
grep -a "viewer" build/viewerhost.log | tail -60
exit $rc
