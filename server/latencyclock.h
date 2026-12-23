// macrdp: the latency clock, for measuring any client the same way.
//
// A window with the time to the millisecond in large digits: photograph (or
// film in slow motion) the Mac's screen and the client's copy of it side by
// side, and the difference between the two times is the latency, whatever
// the client (Windows App, Screen Sharing, the macrdp viewer).
//
// And a strip of 24 squares at the top-left corner of the shared screen that
// carries the same time as a binary number (white 1, black 0, after a white
// then a black square), which the macrdp viewer reads from every picture it
// decodes to measure the latency from the Mac's screen to its own, on the
// server's clock: square i is 16 points wide, at x = 16 i, from the top of
// the screen; the number is the Mac's uptime in milliseconds, modulo 2^22,
// most significant bit first.
#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>

#define MRDP_CLOCK_CELL_POINTS 16
#define MRDP_CLOCK_BITS 22

// Main thread only. display: the screen to put the strip on.
void mrdp_latency_clock_show(bool show, CGDirectDisplayID display);
bool mrdp_latency_clock_shown(void);
