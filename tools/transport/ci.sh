#!/bin/bash
# CI: the tests of transport/, then linkbench over each network of nets.h, on
# Linux or a Mac.
#
#   tools/transport/ci.sh [seconds] [networks...]
set -euo pipefail
cd "$(dirname "$0")/../.."
seconds=${1:-12}
shift || true
flags=(-O2 -Wall -Wextra)
libs=(-lssl -lcrypto)
if [ "$(uname)" = Darwin ]; then
	ssl=$(brew --prefix openssl@3)
	flags+=(-mmacosx-version-min=14.0 -I"$ssl/include")
	libs=("$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a")
else
	flags+=(-D_GNU_SOURCE -pthread)
	[ "$(uname -m)" = x86_64 ] && flags+=(-mssse3)
	libs+=(-lm)
fi
mkdir -p build
cc "${flags[@]}" -o build/linkbench tools/transport/linkbench.c transport/*.c "${libs[@]}"
cc "${flags[@]}" -g -fsanitize=address,undefined -fno-sanitize-recover=undefined -o build/simtest-checked \
	tools/transport/simtest.c transport/dgram.c transport/fec.c -lm
cc "${flags[@]}" -o build/simtest tools/transport/simtest.c transport/dgram.c transport/fec.c -lm
build/simtest-checked > build/simtest-checked.log 2>&1 &
checked=$!
build/simtest
wait $checked || { cat build/simtest-checked.log; exit 1; }
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test -keyout build/key.pem -out build/cert.pem 2> /dev/null
cc "${flags[@]}" -o build/badnet tools/transport/badnet.c -lm
port=3411
now=/tmp/badnet
echo clean > $now
sudo build/badnet $now &
build/linkbench serve $port build/cert.pem build/key.pem tcp "${MBPS:-40}" 60 &
servers=$!
build/linkbench serve $((port + 1)) build/cert.pem build/key.pem udp "${MBPS:-40}" 60 &
servers="$servers $!"
sleep 1
rc=0
# One right after the other, as GitHub's machines are faster at some times than at others.
for name in ${*:-clean wifi loss1 loss3 bursts gaps jitter narrow shallow}; do
	echo "$name" > $now
	sleep 0.2
	for how in TCP UDP; do
		perl -e 'alarm shift; exec @ARGV' $((seconds + 15)) build/linkbench view 10.77.0.2 $([ $how = TCP ] && echo $port || echo $((port + 1))) "$seconds" \
			"$name $how" | tee build/view.log || { echo "FAIL  $name $how"; rc=1; }
		[ $how = TCP ] || awk '/ fps / && $3 >= 10 { ok = 1 } END { exit !ok }' build/view.log ||
			{ echo "FAIL  $name $how: under 10 pictures a second"; rc=1; }
		sleep 1
	done
done
kill $servers
sudo pkill -x badnet
exit $rc
