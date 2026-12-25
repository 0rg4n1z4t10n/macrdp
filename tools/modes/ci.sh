#!/bin/bash
# CI: watching, pointing things out and controlling through macrdp's side
# (viewerhost), then with macrdp Viewer itself. MACRDP_PASSWORD is the
# password macrdp checks. GUI=0 leaves out the second part.
#
#   tools/modes/ci.sh [OUTDIR]
set -uo pipefail
out=${1:-out/modes}
mkdir -p "$out"
tools/remoteapps/build-testapp.sh || exit 1
[ -x build/viewerhost ] || tools/remoteapps/build-viewerhost.sh build/viewerhost || exit 1
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test -keyout "$out/key.pem" -out "$out/cert.pem" 2> /dev/null
rc=0
rm -f /tmp/wintestapp.log
perl -e 'alarm 240; exec @ARGV' build/viewer/macrdp-modes-bench --host-program build/viewerhost --cert "$out/cert.pem" \
	--key "$out/key.pem" --out "$out" --app "$PWD/build/WinTestApp.app" || rc=1
pkill -x viewerhost
pkill -x WinTestApp
echo "---- server log ----"
grep -av "fps captured\|request" "$out/server.log" | tail -70
gui="dist/macrdp Viewer.app/Contents/MacOS/macrdp-viewer"
id=io.github.t0rr3sp3dr0.macrdp.viewer
if [ -x "$gui" ] && [ "${GUI:-1}" = 1 ]; then
	echo "---- macrdp Viewer"
	mkdir -p "$out/gui"
	defaults write $id host 127.0.0.1
	defaults write $id port -int 3412
	defaults write $id user "$(id -un)"
	defaults write $id startMode -int 2
	# In a keychain whose password is known, so that macOS doesn't ask about the viewer.
	keys=$(mktemp -d)/test.keychain-db
	security create-keychain -p test "$keys"
	security default-keychain -s "$keys"
	security list-keychains -s "$keys"
	security unlock-keychain -p test "$keys"
	security add-generic-password -A -s $id -a "127.0.0.1|$(id -un)" -w "$MACRDP_PASSWORD" "$keys"
	hash=$(codesign -dvvv "dist/macrdp Viewer.app" 2>&1 | sed -n 's/^CDHash=//p')
	security set-generic-password-partition-list -S "apple-tool:,apple:,unsigned:,cdhash:$hash" -s $id -k test "$keys" > /dev/null
	build/viewerhost 3412 "$out/cert.pem" "$out/key.pem" > "$out/gui/server.log" 2>&1 &
	server=$!
	sleep 1
	"$gui" > "$out/gui/viewer.log" 2>&1 &
	viewer=$!
	sleep 3
	perl -e 'alarm 120; exec @ARGV' build/viewer/macrdp-modes-bench --gui $viewer --log "$out/gui/server.log" --out "$out/gui" || rc=1
	kill $viewer $server
	grep -a "mode\|viewer" "$out/gui/server.log" | head -20
fi
rm -f "$out/key.pem"
for f in "$out"/*.png "$out"/gui/*.png; do sips -Z 1000 "$f" > /dev/null 2>&1; done
exit $rc
