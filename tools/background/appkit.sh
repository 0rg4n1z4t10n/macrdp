#!/bin/bash
# When a click brings its window to the front: AppKit's side of it.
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
	echo "image lookup -r -n WindowOrdering AppKit"
	for f in "-[NSWindow(NSEventRouting) _handleMouseDownEvent:isDelayedEvent:]" "-[NSWindow _shouldOrderFrontOnMouseDown:]"; do
		echo "disassemble -n '$f'"
	done
} > "$dir/commands"
lldb -b -s "$dir/commands" "$dir/idle" 2>&1 | grep -v "^(lldb)" | sed 's/^ *0x[0-9a-f]* <\(+[0-9]*\)>:/\1/' | cut -c1-150 | head -900
