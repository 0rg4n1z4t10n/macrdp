// macrdp: events to one app's window, past the pointer and the app in front.
//
// The window server hands an event posted this way to the app as it is, so the
// Mac's pointer, its front app and the order of its windows stay as they are.
// The app takes it as the user's as long as it believes it is active, which it
// can be told on its own.
#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

// Whether this macOS has what it takes.
bool mrdp_direct_available(void);

// The toolkit of an app that takes the pointer's place from the pointer itself,
// or drops events that come this way, so that it needs the real pointer. NULL:
// none that is known.
const char* mrdp_direct_refused_by(pid_t pid);

// local: where in the window a mouse event is, in points from its top left.
void mrdp_direct_post_mouse(CGEventRef event, pid_t pid, uint32_t window, CGPoint local);
void mrdp_direct_post_key(CGEventRef event, pid_t pid);

// AppKit passes a window's mouse moves on (to what lights up, changes the
// pointer or shows a tooltip) only between the window server's words that the
// pointer has entered the window and that it has left. region: the window
// server's number for the window's area. AppKit ignores any other number.
void mrdp_direct_cross(pid_t pid, uint32_t window, uint64_t region, bool in, CGPoint at, CGPoint local, double height);

// What that number can be, for a window that opened after the first call of
// mrdp_direct_count. Fewer than max; 0 when it isn't known.
size_t mrdp_direct_regions(pid_t pid, uint32_t window, uint64_t* out, size_t max);
// Notes how far the window server has counted. The more often around a new
// window, the fewer numbers its region can have.
void mrdp_direct_count(void);
// The same of programs, around the start of an app.
void mrdp_direct_count_programs(void);

// Tells the app, and only the app, that it is active or no longer is.
void mrdp_direct_set_active(pid_t pid, uint32_t window, bool active);
// The same of its key window, as when the window server makes one key.
void mrdp_direct_make_key(pid_t pid, uint32_t window);
