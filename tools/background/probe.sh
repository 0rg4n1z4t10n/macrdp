#!/bin/bash
# Builds the probe of input to one app and runs it: what each way of sending
# events does to an app and to the app in front of it.
#
#   tools/background/probe.sh OUTDIR
set -uo pipefail
cd "$(dirname "$0")/../.."
out=${1:-out/background}
mkdir -p "$out" build
out=$(cd "$out" && pwd)
clang -fobjc-arc -O1 -Wall -mmacosx-version-min=14.0 -o build/inputprobe tools/background/inputprobe.m \
	-framework AppKit -framework ApplicationServices || exit 1
xcrun -sdk macosx swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.0" tools/background/target.swift -o build/target || exit 1
sw_vers
limit() { perl -e 'alarm shift; exec @ARGV' "$@"; }

target() { build/target "$1/target.log" "$1/target.json" 40 50 & sleep 3; }
front() { build/target "$1/front.log" "$1/front.json" 620 330 front & sleep 3; }

for mode in ${MODES-ways states parts keys latency}; do
	echo "######## $mode"
	dir=$(mktemp -d "$out/$mode.XXXX")
	[ $mode = switching ] && export SECOND=1
	target "$dir"
	unset SECOND
	front "$dir"
	limit 330 build/inputprobe $mode "$dir"
	pkill -x target
	[ $mode = settings -o $mode = rows -o $mode = firsts ] && pkill -x "System Settings"
	sleep 1
done
screencapture -x "$out/screen.png"

page() { # bundle identifier, name, command...
	local id=$1 name=$2 dir
	shift 2
	echo "######## $name"
	dir=$(mktemp -d "$out/$name.XXXX")
	python3 tools/background/pageserver.py 8099 tools/background/page.html "$dir/page.log" "$dir/page.json" &
	local server=$!
	sleep 1
	"$@" > "$dir/browser.out" 2>&1 &
	for _ in $(seq 40); do [ -s "$dir/page.json" ] && break; sleep 1; done
	sleep 3
	front "$dir"
	limit 150 build/inputprobe browser "$id" "$dir"
	pkill -x target
	kill $server
	osascript -e "quit app id \"$id\"" > /dev/null 2>&1 &
	sleep 3
}
url=http://127.0.0.1:8099/
[ -n "${NO_PAGES-}" ] && exit 0
page com.apple.Safari Safari open -a Safari $url
[ -d "/Applications/Google Chrome.app" ] && page com.google.Chrome Chrome \
	"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --no-first-run --no-default-browser-check \
	--user-data-dir="$out/chrome" --window-position=40,50 --window-size=700,600 $url
[ -d /Applications/Firefox.app ] && page org.mozilla.firefox Firefox /Applications/Firefox.app/Contents/MacOS/firefox \
	--profile "$(mktemp -d)" --width 700 --height 600 $url
exit 0
