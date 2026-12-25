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
// pointer or shows a tooltip) only after the window server's word that the
// pointer has entered the window. regions: what the window server's number for
// the window's area can be. AppKit ignores all but the right one.
void mrdp_direct_enter(pid_t pid, uint32_t window, const uint64_t* regions, size_t n, CGPoint at, CGPoint local, double height);

// What that number can be: fewer the closer to the app's start samples were
// taken. None if it isn't known. also: how many more numbers the app may have
// used up.
size_t mrdp_direct_regions(pid_t pid, uint32_t window, uint64_t also, uint64_t* out, size_t max);
void mrdp_direct_sample(void);

// Tells the app, and only the app, that it is active or no longer is.
void mrdp_direct_set_active(pid_t pid, uint32_t window, bool active);
// The same of its key window, as when the window server makes one key.
void mrdp_direct_make_key(pid_t pid, uint32_t window);
