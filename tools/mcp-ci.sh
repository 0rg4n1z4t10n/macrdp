#!/bin/bash
# CI: builds macrdp-mcp and a window to test it on, starts macrdp (already
# built in build/) and runs tools/mcp_test.py against it. MACRDP_PASSWORD is
# the password macrdp checks (--auth password).
#
#   tools/mcp-ci.sh [OUTDIR]
set -uo pipefail
out=${1:-out/mcp}
mkdir -p "$out"
set -e
tools/build-mcp.sh 0.0.0 build/mcp binary
app=build/MCPTestApp.app
mkdir -p "$app/Contents/MacOS"
xcrun -sdk macosx swiftc -O -target "$(uname -m)-apple-macos14.0" tools/mcp-testapp.swift \
	-o "$app/Contents/MacOS/MCPTestApp"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>MCPTestApp</string>
<key>CFBundleExecutable</key><string>MCPTestApp</string>
<key>CFBundleIdentifier</key><string>io.github.t0rr3sp3dr0.macrdp.mcptest</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"
xcrun -sdk macosx swiftc -O tools/keyprobe.swift -o build/keyprobe
set +e

./build/macrdp --port 3393 --viewer-port 3401 --auth password --verbose --no-audio > "$out/server.log" 2>&1 &
pid=$!
sleep 4
rc=0
perl -e 'alarm 600; exec @ARGV' python3 tools/mcp_test.py build/mcp/macrdp-mcp 3401 "$PWD/$app" "$out" || rc=1
screencapture -x "$out/after.png"
pkill -x MCPTestApp
kill $pid
sleep 1
echo "---- macrdp-mcp's log ----"
tail -50 "$out/mcp-stderr.log"
echo "---- server log ----"
grep -a "viewer\|request\|error\|agent" "$out/server.log" | tail -80
exit $rc
