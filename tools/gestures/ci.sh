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
perl -e 'alarm 230; exec @ARGV' build/viewer/macrdp-gesture-bench --port 3403 --user runner --tap build/gestureprobe \
	--page http://127.0.0.1:8123/page.html || rc=1
pkill -x Safari
# The viewer itself, with its settings and password as if typed before.
gui="dist/macrdp Viewer.app/Contents/MacOS/macrdp-viewer"
id=io.github.t0rr3sp3dr0.macrdp.viewer
if [ -x "$gui" ]; then
	defaults write $id host 127.0.0.1
	defaults write $id port -int 3403
	defaults write $id user runner
	# In a keychain whose password is known, so that macOS doesn't ask about the viewer.
	keys=$(mktemp -d)/test.keychain-db
	security create-keychain -p test "$keys"
	security default-keychain -s "$keys"
	security list-keychains -s "$keys"
	security unlock-keychain -p test "$keys"
	security add-generic-password -A -s $id -a "127.0.0.1|runner" -w "$MACRDP_PASSWORD" "$keys"
	hash=$(codesign -dvvv "dist/macrdp Viewer.app" 2>&1 | sed -n 's/^CDHash=//p')
	security set-generic-password-partition-list -S "apple-tool:,apple:,unsigned:,cdhash:$hash" -s $id -k test "$keys" > /dev/null
	kill $pid
	sleep 1
	build/viewerhost 3403 "$out/cert.pem" "$out/key.pem" > "$out/viewer.log" 2>&1 &
	pid=$!
	sleep 1
	# Not with open: this way it has the Accessibility that this script has.
	"$gui" > "$out/gui.log" 2>&1 &
	viewer=$!
	sleep 3
	perl -e 'alarm 80; exec @ARGV' build/gestureprobe viewer $viewer "$out/viewer.log" || rc=1
	kill $viewer
fi
kill $pid $web
echo "---- server log ----"
tail -15 "$out/server.log"
grep -a "gesture\|viewer" "$out/viewer.log" 2> /dev/null | head -30
exit $rc
