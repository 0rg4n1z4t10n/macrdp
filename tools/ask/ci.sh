#!/bin/bash
# CI: a viewer asks to be let in, and the popup is answered in every way
# (docs/asking.md). Uses viewerhost, whose popups can be made to end sooner, and macrdp-bench.
#
#   tools/ask/ci.sh [OUTDIR]
set -uo pipefail
out=${1:-out/ask}
mkdir -p "$out" build
[ -x build/viewer/macrdp-bench ] || tools/build-viewer.sh 0.0.0 build/viewer bench || exit 1
[ -x build/viewerhost ] || tools/remoteapps/build-viewerhost.sh build/viewerhost || exit 1
clang -fobjc-arc -O2 -Wall -mmacosx-version-min=14.0 -o build/press tools/ask/press.m \
	-framework AppKit -framework ApplicationServices -framework IOKit || exit 1
for n in mac middle; do
	openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$n" -keyout "$out/$n.key" -out "$out/$n.crt" 2> /dev/null
done
export MACRDP_PASSWORD=ci-secret
failures=0
check() { # what, then a command
	local what=$1
	shift
	if "$@"; then echo "ok    $what"; else echo "FAIL  $what"; failures=$((failures + 1)); fi
}
says() { grep -aqF -- "$2" "$1"; }
silent() { ! grep -aqF -- "$2" "$1"; }

server=
serve() { # name, then viewerhost's options
	[ -n "$server" ] && kill "$server" 2> /dev/null && wait "$server" 2> /dev/null
	log=$out/server-$1.log
	shift
	build/viewerhost 3410 "$out/mac.crt" "$out/mac.key" "$@" > "$log" 2>&1 &
	server=$!
	sleep 3
}
viewer=
asks() { # name, port, seconds, then macrdp-bench's options: sets viewer, seen (its log) and code
	rm -f "$out/code"
	seen=$out/viewer-$1.log
	local name=$1 port=$2 seconds=$3
	shift 3
	perl -e "alarm $((seconds + 20)); exec @ARGV" build/viewer/macrdp-bench --host 127.0.0.1 --port "$port" \
		--seconds "$seconds" --min-frames 0 --ask "$name" --ask-code "$out/code" "$@" > "$seen" 2>&1 &
	viewer=$!
	for _ in $(seq 50); do
		[ -s "$out/code" ] && break
		kill -0 $viewer 2> /dev/null || break
		sleep 0.1
	done
	code=$(cat "$out/code" 2> /dev/null)
	sleep 1.6
}
gone() { # until the viewer has left
	wait "$viewer" 2> /dev/null
	return 0
}
press() { build/press "$@" "$server" | tee -a "$out/press.log"; sleep 0.7; }
panel() { build/press read "$server"; }
panels() { build/press count "$server"; }

echo "---- not allowed"
serve off
asks Early 3410 6
gone
check "a Mac that takes no requests says so" says "$seen" "That Mac takes no requests."
check "and shows no popup" silent "$log" "asks to be let in"

echo "---- accepted"
serve on --ask
asks 'Ana "x"  '$'\342\200\256''evil' 3410 45 --try-files --move-test
panel | tee "$out/popup.txt"
screencapture -x "$out/popup.png"
check "the popup shows the viewer's code, $code" says "$out/popup.txt" "$code"
check "the name is cleaned up" says "$out/popup.txt" "Ana x evil"
for how in post forged topid; do
	press Accept $how
	check "a click by a program ($how) does not accept" silent "$log" "was let in"
done
press Control hid
press Accept hid
if silent "$log" "was let in"; then
	echo "      (no click like a real mouse's here: by accessibility)"
	press Control ax
	press Accept ax
fi
check "accepted" says "$log" "was let in"
sleep 3
check "the viewer is in" says "$seen" "connected to"
check "and may control" says "$log" "was let in: Control"
panel | tee "$out/visit.txt"
screencapture -x "$out/visit.png"
check "a panel says who is connected" says "$out/visit.txt" "sees this Mac"
check "files are refused" says "$seen" "Only a connection signed in with the password"
first=$viewer first_seen=$seen

echo "---- another one asks meanwhile"
asks Bob 3410 20
press Accept ax
check "accessibility accepts nothing while someone is connected" silent "$log" '"Bob" was let in'
press Accept post
check "nor does a click by a program" silent "$log" '"Bob" was let in'
press Control ax
panel > "$out/bob.txt"
check "or raises what may be done" says "$out/bob.txt" "click or type"
press Decline ax
gone
check "declined" says "$seen" "declined"
asks Bob 3410 5
gone
check "asking again at once has to wait" says "$seen" "takes no requests for another"
press Stop ax
viewer=$first
gone
check "Stop ends it, and the viewer is told" says "$first_seen" "ended the connection"
check "the panel is gone" [ "$(panels)" = 0 ]

echo "---- no answer, and someone in the middle"
export MACRDP_ASK_SECONDS=8
serve quick --ask
python3 tools/ask/middle.py 3411 3410 "$out/middle.crt" "$out/middle.key" &
middle=$!
sleep 1
asks Eve 3411 4
panel | tee "$out/middle.txt"
check "someone in the middle: both ends show a code" [ -n "$code" -a "$(grep -cE '[0-9]{3} [0-9]{3}$' "$out/middle.txt")" = 1 ]
check "and not the same one ($code there)" silent "$out/middle.txt" "$code"
gone
panel > "$out/left.txt"
check "the popup says when the viewer leaves" says "$out/left.txt" "is no longer asking"
sleep 5
check "and goes" [ "$(panels)" = 0 ]
kill $middle
sleep 6
asks Carl 3410 20
gone
check "no answer is a no" says "$seen" "Nobody answered"
check "with no popup left" [ "$(panels)" = 0 ]

echo "---- the password still works"
perl -e 'alarm 30; exec @ARGV' build/viewer/macrdp-bench --host 127.0.0.1 --port 3410 --seconds 3 --min-frames 0 > "$out/viewer-password.log" 2>&1
check "the right one" says "$out/viewer-password.log" "connected to"
MACRDP_PASSWORD=wrong perl -e 'alarm 30; exec @ARGV' build/viewer/macrdp-bench --host 127.0.0.1 --port 3410 --seconds 3 --min-frames 0 > "$out/viewer-wrong.log" 2>&1
check "a wrong one does not" silent "$out/viewer-wrong.log" "connected to"
check "nor nothing at all" silent "$log" "visitor ''"

echo "---- the Mac gets locked"
unset MACRDP_ASK_SECONDS
serve lock --ask
asks Dan 3410 25
press Accept hid
silent "$log" "was let in" && press Accept ax
check "accepted, to watch" says "$log" "was let in: Only Watch"
build/press lock
gone
if python3 - <<'P'
import subprocess, sys
sys.exit(0 if b"CGSSessionScreenIsLocked" in subprocess.run(["ioreg", "-n", "Root", "-d1", "-a"], capture_output=True).stdout else 1)
P
then
	check "locking ends the connection" says "$seen" "was locked"
	asks Fay 3410 5
	gone
	check "and nobody can be asked" says "$seen" "that Mac is locked"
else
	echo "      (this Mac did not lock)"
fi

kill "$server"
for f in "$out"/server-*.log; do echo "---- $f"; grep -a "ask:\|viewer\|error\|mode" "$f" | grep -v "fps captured" | tail -60; done
for f in "$out"/viewer-*.log; do echo "---- $f"; tail -5 "$f"; done
echo "ask: $failures failed"
[ $failures = 0 ]
