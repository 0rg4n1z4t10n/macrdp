#!/bin/bash
# Checks the digits both ends show for a request (server/askcode.c) against
# Python's own hashes, and how often requests are taken. Needs OpenSSL.
#
#   tools/ask/codetest.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
flags=()
if command -v brew > /dev/null; then flags=(-I"$(brew --prefix openssl@3)/include" -L"$(brew --prefix openssl@3)/lib"); fi
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cc -O1 -g -Wall -Wextra -fsanitize=address,undefined -Iserver ${flags[@]+"${flags[@]}"} \
	tools/ask/codetest.c server/askcode.c -lcrypto -lm -o "$dir/codetest"
got=$("$dir/codetest")
want=$(python3 -c '
import hashlib, hmac
secret, viewers, macrdps = bytes(range(32)), bytes(range(100, 132)), bytes(range(200, 232))
code = hmac.new(secret, b"macrdp ask code" + viewers + macrdps, "sha256").digest()
print(hashlib.sha256(b"macrdp ask commitment" + macrdps).hexdigest(), "%06d" % (int.from_bytes(code[:8], "big") % 1000000))')
echo "$got"
[ "$got" = "$want" ] || { echo "::error::expected $want"; exit 1; }
echo "ask: the digits and the waits are right"
