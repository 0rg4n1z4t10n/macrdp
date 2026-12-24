#!/bin/bash
# AppKit's methods between a mouse move and tracking areas.
set -uo pipefail
dir=$(mktemp -d)
cat > "$dir/idle.m" <<'M'
#import <AppKit/AppKit.h>
int main(void) { [NSApplication sharedApplication]; sleep(60); }
M
clang -g -o "$dir/idle" "$dir/idle.m" -framework AppKit
cat > "$dir/commands" <<'L'
breakpoint set -n sleep
run
image lookup -r -n "NSTrackingAreaAKManager" AppKit
image lookup -r -n "ActiveTrackingAreas" AppKit
L
lldb -b -s "$dir/commands" "$dir/idle" 2>&1 | grep -o "Summary: .*" | sort -u | head -120
