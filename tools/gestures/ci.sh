#!/bin/bash
# CI: a trackpad's gestures through macrdp's side (viewerhost) to this Mac.
# MACRDP_PASSWORD is the password it checks.
#
#   tools/gestures/ci.sh [OUTDIR]
set -uo pipefail
out=${1:-out/gestures}
mkdir -p "$out"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test -keyout "$out/key.pem" -out "$out/cert.pem" 2> /dev/null
build/viewerhost 3403 "$out/cert.pem" "$out/key.pem" > "$out/server.log" 2>&1 &
pid=$!
# Off by default in macOS: a swipe down for App Expose.
defaults write com.apple.dock showAppExposeGestureEnabled -bool true
killall Dock
(cd tools/gestures && exec python3 -m http.server 8123 --bind 127.0.0.1 > /dev/null 2>&1) &
web=$!
sleep 2
rc=0
perl -e 'alarm 200; exec @ARGV' build/viewer/macrdp-gesture-bench --port 3403 --user runner --tap build/gestureprobe \
	--page http://127.0.0.1:8123/page.html || rc=1
pkill -x Safari
kill $pid $web
echo "---- server log ----"
tail -30 "$out/server.log"
exit $rc
