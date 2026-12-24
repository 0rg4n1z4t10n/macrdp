#!/bin/bash
# What AppKit asks before it passes a mouse move to tracking areas: the calls
# and branches of its methods for that.
set -uo pipefail
dir=$(mktemp -d)
cat > "$dir/idle.m" <<'M'
#import <AppKit/AppKit.h>
int main(void) { [NSApplication sharedApplication]; sleep(60); }
M
clang -g -o "$dir/idle" "$dir/idle.m" -framework AppKit
{
	echo "breakpoint set -n sleep"
	echo run
	for m in "-[_NSTrackingAreaAKManager mouseMoved:]" "-[_NSTrackingAreaAKManager _mouseMoved:]" \
		"-[_NSTrackingAreaAKManager _updateActiveTrackingAreasForWindowLocation:modifierFlags:]" \
		"-[_NSTrackingAreaAKManager _routeEnterExitEvent:]" "-[_NSTrackingAreaAKManager routeEnterExitEvent:]" \
		"-[_NSTrackingAreaAKManager _setupStructuralRegionIfNeeded]" \
		"-[_NSTrackingAreaAKManager _updateStructuralRegionCreateIfNeeded:]" \
		"-[NSWindow(NSEventRouting) _reallySendEvent:isDelayedEvent:]"; do
		echo "disassemble -n \"$m\""
	done
} > "$dir/commands"
lldb -b -s "$dir/commands" "$dir/idle" > "$dir/out" 2>&1
grep -v "^(lldb)" "$dir/out" | sed 's/0x[0-9a-f]* <\(+[0-9]*\)>:/\1/' | grep -E "^AppKit|call|j[a-z]+ |;|bl |b\.|cbn?z|tbn?z" | cut -c1-170 | head -1500
echo "---- the window server's functions for regions"
xcrun dyld_info -exports /System/Library/PrivateFrameworks/SkyLight.framework/SkyLight 2> /dev/null |
	grep -iE "structural|tracking|FindWindow|Cursor.*(Window|Conn|Process)|KeyFocus" | awk '{print $NF}' | sort | head -100
