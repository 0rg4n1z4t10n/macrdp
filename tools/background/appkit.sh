#!/bin/bash
# How a window's tracking region gets its number: AppKit's call and the window
# server's side of it.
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
	echo 'disassemble -n "-[_NSTrackingAreaAKManager _updateStructuralRegionCreateIfNeeded:]"'
	for f in SLSAddTrackingRegion SLSAddStructuralRegion SLSStructuralRegionSetEventMask SLSCurrentCursorSeed SLSGetGlobalCursorData \
		SLSSetCursorFromBundle SLSSetWindowCursor SLSSetConnectionProperty; do
		echo "disassemble -n $f"
	done
} > "$dir/commands"
lldb -b -s "$dir/commands" "$dir/idle" 2>&1 | grep -v "^(lldb)" | sed 's/^ *0x[0-9a-f]* <\(+[0-9]*\)>:/\1/' | cut -c1-150 | head -900
echo "---- the window server's functions for pointers"
xcrun dyld_info -exports /System/Library/PrivateFrameworks/SkyLight.framework/SkyLight 2> /dev/null |
	grep -iE "Cursor" | awk '{print $NF}' | sort | head -120
