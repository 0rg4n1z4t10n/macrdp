// macrdp: trackpad gestures, posted as a trackpad's own events look.
#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>

// The numbers of the viewer protocol (docs/viewer-protocol.md).
enum
{
	MRDP_GESTURE_MAGNIFY = 1,
	MRDP_GESTURE_ROTATE = 2,
	MRDP_GESTURE_SMART_MAGNIFY = 3,
	MRDP_GESTURE_PAGE_SWIPE = 4,
	MRDP_GESTURE_PRESSURE = 5,
	MRDP_GESTURE_LOOK_UP = 6,
	// What the Dock takes: 16 plus an IOHIDGestureMotion, less one.
	MRDP_GESTURE_DOCK_SIDEWAYS = 16,
	MRDP_GESTURE_DOCK_VERTICAL = 17,
	MRDP_GESTURE_DOCK_PINCH = 18,
	MRDP_GESTURE_LAST = 29
};

enum
{
	MRDP_GESTURE_AS_FIELDS = 1, // in the event's own fields
	MRDP_GESTURE_AS_HID = 2     // as the HID event attached to it
};

typedef struct
{
	uint8_t kind;
	uint8_t phase; // 0 none, 1 began, 2 changed, 3 ended, 4 cancelled, 5 may begin
	double value;
	double vx, vy; // of a press: its stage, and how near it is to the next
} mrdp_gesture;

// What a trackpad sends beside a scroll that has phases: apps follow a swipe
// between pages by it. The phase is as in mrdp_gesture.
void mrdp_gesture_post_scroll(CGEventSourceRef source, double dx, double dy, uint8_t phase, CGPoint at, CGEventFlags flags);

void mrdp_gesture_post(CGEventSourceRef source, const mrdp_gesture* g, CGPoint at, CGEventFlags flags);

// The parts, for tools/gestures.
CGEventRef mrdp_gesture_event(CGEventSourceRef source, const mrdp_gesture* g, int how);
// The empty gesture event that goes with each Dock swipe.
CGEventRef mrdp_gesture_companion(CGEventSourceRef source);
