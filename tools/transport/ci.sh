#!/bin/bash
# CI: linkbench over each network of net.sh.
#
#   tools/transport/ci.sh [seconds] [networks...]
set -euo pipefail
cd "$(dirname "$0")/../.."
seconds=${1:-15}
shift || true
ssl=$(brew --prefix openssl@3)
mkdir -p build
clang -O2 -Wall -Wextra -mmacosx-version-min=14.0 -I"$ssl/include" -o build/linkbench tools/transport/linkbench.c \
	"$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test -keyout build/key.pem -out build/cert.pem 2> /dev/null
net=tools/transport/net.sh
port=3411
$net setup $port
trap '$net off' EXIT
for how in ${HOW:-tcp}; do
	echo "== $how"
	build/linkbench serve $port build/cert.pem build/key.pem "$how" "${MBPS:-40}" 60 &
	server=$!
	sleep 1
	for name in ${*:-$($net list)}; do
		$net use "$name"
		build/linkbench view 127.0.0.1 $port "$seconds" "$name" || true
		sleep 1.5
	done
	kill $server
	sleep 0.5
done
