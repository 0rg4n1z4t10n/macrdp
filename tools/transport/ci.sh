#!/bin/bash
# CI: the tests of transport/, then linkbench over each network of nets.h.
#
#   tools/transport/ci.sh [seconds] [networks...]
set -euo pipefail
cd "$(dirname "$0")/../.."
seconds=${1:-12}
shift || true
ssl=$(brew --prefix openssl@3)
mkdir -p build
clang -O2 -Wall -Wextra -mmacosx-version-min=14.0 -I"$ssl/include" -o build/linkbench tools/transport/linkbench.c transport/*.c \
	"$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a"
clang -O2 -Wall -Wextra -o build/simtest tools/transport/simtest.c transport/dgram.c transport/fec.c
build/simtest
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test -keyout build/key.pem -out build/cert.pem 2> /dev/null
clang -O2 -Wall -o build/badnet tools/transport/badnet.c
port=3411
now=/tmp/badnet
echo clean > $now
sudo build/badnet $now &
build/linkbench serve $port build/cert.pem build/key.pem tcp "${MBPS:-40}" 60 &
build/linkbench serve $((port + 1)) build/cert.pem build/key.pem udp "${MBPS:-40}" 60 &
sleep 1
# One right after the other, as these Macs are faster at some times than at others.
for name in ${*:-clean wifi loss1 loss3 bursts gaps jitter narrow shallow}; do
	echo "$name" > $now
	sleep 0.2
	for how in 0 1; do
		perl -e 'alarm shift; exec @ARGV' $((seconds + 15)) build/linkbench view 10.77.0.2 $((port + how)) "$seconds" \
			"$name $([ $how = 0 ] && echo TCP || echo UDP)" || true
		sleep 1
	done
done
kill %2 %3
sudo pkill -x badnet
