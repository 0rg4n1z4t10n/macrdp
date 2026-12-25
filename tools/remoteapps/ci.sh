#!/bin/bash
# CI: works an app's windows through macrdp (build/macrdp, else viewerhost) as macrdp
# Viewer does, then some of the Mac's own apps (unless TOUR=0), then with the
# viewer itself (unless GUI=0). MACRDP_PASSWORD is
# the password macrdp checks.
#
#   tools/remoteapps/ci.sh [OUTDIR] [macrdp options...]
set -uo pipefail
out=${1:-out/apps}
shift || true
mkdir -p "$out"
set -e
app=build/WinTestApp.app
mkdir -p "$app/Contents/MacOS"
clang -fobjc-arc -O2 -Wall -mmacosx-version-min=14.0 -o "$app/Contents/MacOS/WinTestApp" \
	tools/remoteapps/wintestapp.m -framework AppKit -framework QuartzCore
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>WinTestApp</string>
<key>CFBundleExecutable</key><string>WinTestApp</string>
<key>CFBundleIdentifier</key><string>io.github.t0rr3sp3dr0.macrdp.wintest</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
[ -x build/viewer/macrdp-apps-bench ] || tools/build-viewer.sh 0.0.0 build/viewer bench
set +e

if [ -x build/macrdp ]; then
	./build/macrdp --port 3393 --viewer-port 3402 --auth password --verbose --no-audio "$@" > "$out/server.log" 2>&1 &
else
	# Without FreeRDP: the same code but for RDP itself.
	[ -x build/viewerhost ] || tools/remoteapps/build-viewerhost.sh build/viewerhost || exit 1
	openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test -keyout "$out/key.pem" -out "$out/cert.pem" 2>/dev/null
	build/viewerhost 3402 "$out/cert.pem" "$out/key.pem" "$@" > "$out/server.log" 2>&1 &
fi
pid=$!
sleep 3
rc=0
[ -x build/macrdp ] || export SOUND=1
for ((i = 0; i < ${SOUNDS:-0}; i++)); do
	perl -e 'alarm 40; exec @ARGV' build/viewer/macrdp-apps-bench --port 3402 --user runner --app "$PWD/$app" --sound | grep "SOUND\|FAIL"
	grep " sound " /tmp/wintestapp.log
	pkill -x WinTestApp
done
if [ "${SOUNDS:-0}" != 0 ]; then
	grep -a "sound" "$out/server.log"
	kill $pid
	exit 0
fi
perl -e 'alarm 150; exec @ARGV' build/viewer/macrdp-apps-bench --port 3402 --user runner --app "$PWD/$app" \
	--json "$out/results.json" --images || rc=1
pkill -x WinTestApp
if [ "${TOUR:-1}" = 1 ]; then
	# Safari's first start on a new Mac keeps it busy for a while.
	open -g -a Safari
	for i in 1 2 3; do
		sleep 7
		echo "Safari alone: $(ps -Aro %cpu,comm | sed -n 2,6p | awk '{n = split($2, p, "/"); printf "%s %s, ", $1, p[n]}')"
	done
	pkill -x Safari
	for id in com.apple.TextEdit com.apple.Safari com.apple.finder com.apple.systempreferences com.apple.Notes; do
		echo "---- $id"
		(sleep 9; echo "busy: $(ps -Aro %cpu,comm | sed -n 2,7p | awk '{n = split($2, p, "/"); printf "%s %s, ", $1, p[n]}')") &
		perl -e 'alarm 90; exec @ARGV' build/viewer/macrdp-apps-bench --port 3402 --user runner --tour "$id" --images \
			--json "$out/tour-$id.json" || rc=1
	done
fi
gui="dist/macrdp Viewer.app/Contents/MacOS/macrdp-viewer"
if [ -x "$gui" ] && [ "${GUI:-1}" = 1 ]; then
	echo "---- macrdp Viewer's own windows"
	xcrun -sdk macosx swiftc -O tools/remoteapps/guitest.swift -o build/guitest 2>&1 | grep -v warning
	perl -e 'alarm 100; exec @ARGV' build/guitest "$gui" "$PWD/$app" 3402 runner || rc=1
	pkill -x macrdp-app
	pkill -x WinTestApp
fi
if kill -0 $pid 2> /dev/null; then
	kill $pid
	sleep 1
else
	echo "FAIL  macrdp's side crashed"
	rc=1
	sleep 5
	python3 - <<'PY'
import glob, json, os
for f in sorted(glob.glob(os.path.expanduser("~/Library/Logs/DiagnosticReports/*.ips")))[-4:]:
    head, body = open(f).read().split("\n", 1)
    r = json.loads(body)
    print(os.path.basename(f), r.get("exception"), r.get("lastExceptionBacktrace", "")and"exception")
    t = r["threads"][r.get("faultingThread", 0)]
    print("  queue", t.get("queue"))
    for x in t["frames"][:24]:
        print("   ", r["usedImages"][x["imageIndex"]].get("name"), x.get("symbol"), x.get("symbolLocation"), hex(x["imageOffset"]))
PY
fi
echo "---- pictures that came late ----"
grep -a "its last picture" "$out/server.log" | head -20
echo "---- sound ----"
grep -a "sound" "$out/server.log" | head -20
echo "---- server log ----"
grep -a "viewer\|window\|app\|display\|error" "$out/server.log" | tail -90
exit $rc
