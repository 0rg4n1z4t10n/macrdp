// macrdp: trackpad gestures, posted as a trackpad's own events look.
//
// macOS has no public way to post a pinch or a swipe. A trackpad's are
// CGEvents of type 29 (gesture) and 30 (for the Dock), with what happened in
// undocumented fields and in an attached IOHIDEvent. WebKit's test runner
// (CoreGraphicsTestSPI.h) and IOHIDFamily (IOHIDEventTypes.h) name them.

#import <Foundation/Foundation.h>

#include <dlfcn.h>
#include <math.h>
#include <time.h>

#include "gestures.h"

enum
{
	EVENT_GESTURE = 29,
	EVENT_DOCK = 30
};

enum
{
	FIELD_HID_TYPE = 110,
	FIELD_ZOOM = 113,
	FIELD_ROTATION = 114,
	FIELD_SWIPE = 115,
	FIELD_SCROLL_X = 118,
	FIELD_SCROLL_Y = 119,
	FIELD_SWIPE_MOTION = 123,
	FIELD_SWIPE_PROGRESS = 124,
	FIELD_SWIPE_VX = 129,
	FIELD_SWIPE_VY = 130,
	FIELD_PHASE = 132,
	FIELD_SWIPE_MASK = 134,
	FIELD_FLAVOR = 138,
	FIELD_STAGE = 143,
	FIELD_BEHAVIOR = 144,
	FIELD_TRANSITION = 147,
	FIELD_PRESSURE = 148
};

enum
{
	HID_ROTATION = 5,
	HID_SCROLL = 6,
	HID_ZOOM = 8,
	HID_VELOCITY = 9,
	HID_PAGE_SWIPE = 16,
	HID_ZOOM_TOGGLE = 22,
	HID_DOCK_SWIPE = 23,
	HID_FORCE = 32
};

#define BEHAVIOR_DEEP_CLICK 5

// Of mrdp_gesture's phases.
static const int64_t phases[] = { 0, 1, 2, 4, 8, 128 };

typedef CFTypeRef hid_event;

static struct
{
	hid_event (*create)(CFAllocatorRef, uint32_t type, uint64_t time, uint32_t options);
	void (*setInteger)(hid_event, uint32_t field, CFIndex value);
	void (*setFloat)(hid_event, uint32_t field, double value);
	void (*append)(hid_event, hid_event child, uint32_t options);
	void (*attach)(CGEventRef, hid_event);
} hid;

static bool have_hid(void)
{
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		void* iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
		void* skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
		if (!iokit || !skylight)
			return;
		hid.create = dlsym(iokit, "IOHIDEventCreate");
		hid.setInteger = dlsym(iokit, "IOHIDEventSetIntegerValue");
		hid.setFloat = dlsym(iokit, "IOHIDEventSetFloatValue");
		hid.append = dlsym(iokit, "IOHIDEventAppendEvent");
		hid.attach = dlsym(skylight, "SLEventSetIOHIDEvent");
	});
	return hid.create && hid.setInteger && hid.setFloat && hid.append && hid.attach;
}

static uint32_t hid_type(uint8_t kind)
{
	switch (kind)
	{
		case MRDP_GESTURE_MAGNIFY:
			return HID_ZOOM;
		case MRDP_GESTURE_ROTATE:
			return HID_ROTATION;
		case MRDP_GESTURE_SMART_MAGNIFY:
			return HID_ZOOM_TOGGLE;
		case MRDP_GESTURE_PAGE_SWIPE:
			return HID_PAGE_SWIPE;
		case MRDP_GESTURE_PRESSURE:
			return HID_FORCE;
		default:
			return kind >= MRDP_GESTURE_DOCK_SIDEWAYS && kind <= MRDP_GESTURE_LAST ? HID_DOCK_SWIPE : 0;
	}
}

// Which way a page swipe goes: IOHIDSwipeMask.
static int64_t swipe_mask(const mrdp_gesture* g)
{
	if (g->vx != 0)
		return g->vx > 0 ? 4 : 8;
	if (g->vy != 0)
		return g->vy > 0 ? 1 : 2;
	return 0;
}

static hid_event hid_payload(const mrdp_gesture* g, uint32_t type, int64_t phase)
{
	const uint32_t base = type << 16;
	const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	// Read by macOS 27, where the next space is the other way than in the fields.
	const double sideways = g->kind == MRDP_GESTURE_DOCK_SIDEWAYS ? -1 : 1;
	hid_event e = hid.create(NULL, type, now, (uint32_t)phase << 24);
	if (!e)
		return NULL;
	switch (type)
	{
		case HID_ZOOM:
		case HID_ROTATION:
			hid.setFloat(e, base | 2, g->value);
			break;
		case HID_PAGE_SWIPE:
			hid.setInteger(e, base | 0, swipe_mask(g));
			break;
		case HID_DOCK_SWIPE:
			hid.setInteger(e, base | 1, g->kind - MRDP_GESTURE_DOCK_SIDEWAYS + 1);
			hid.setFloat(e, base | 2, sideways * g->value);
			hid.setInteger(e, base | 5, 3);
			break;
		case HID_FORCE:
			break;
		default:
			break;
	}
	if (type == HID_DOCK_SWIPE && (g->phase == 3 || g->phase == 4))
	{
		hid_event v = hid.create(NULL, HID_VELOCITY, now, 0);
		if (v)
		{
			hid.setFloat(v, HID_VELOCITY << 16, sideways * g->vx);
			hid.setFloat(v, (HID_VELOCITY << 16) | 1, g->vy);
			hid.append(e, v, 0);
			CFRelease(v);
		}
	}
	return e;
}

CGEventRef mrdp_gesture_event(CGEventSourceRef source, const mrdp_gesture* g, int how)
{
	const uint32_t type = hid_type(g->kind);
	if (!type || g->phase > 5)
		return NULL;
	const bool dock = type == HID_DOCK_SWIPE;
	const int64_t phase = phases[g->phase];
	CGEventRef e = CGEventCreate(source);
	if (!e)
		return NULL;
	CGEventSetType(e, dock ? EVENT_DOCK : EVENT_GESTURE);
	if (how & MRDP_GESTURE_AS_FIELDS)
	{
		CGEventSetIntegerValueField(e, FIELD_HID_TYPE, type);
		CGEventSetIntegerValueField(e, FIELD_PHASE, phase);
		if (type == HID_ZOOM)
			CGEventSetDoubleValueField(e, FIELD_ZOOM, g->value);
		else if (type == HID_ROTATION)
			CGEventSetDoubleValueField(e, FIELD_ROTATION, g->value);
		else if (type == HID_PAGE_SWIPE)
			CGEventSetIntegerValueField(e, FIELD_SWIPE, swipe_mask(g));
		else if (type == HID_FORCE)
		{
			CGEventSetDoubleValueField(e, FIELD_PRESSURE, g->value);
			CGEventSetIntegerValueField(e, FIELD_STAGE, (int64_t)g->vx);
			CGEventSetDoubleValueField(e, FIELD_TRANSITION, g->vy);
			CGEventSetIntegerValueField(e, FIELD_BEHAVIOR, BEHAVIOR_DEEP_CLICK);
		}
		else if (dock)
		{
			CGEventSetIntegerValueField(e, FIELD_SWIPE_MOTION, g->kind - MRDP_GESTURE_DOCK_SIDEWAYS + 1);
			CGEventSetDoubleValueField(e, FIELD_SWIPE_PROGRESS, g->value);
			CGEventSetDoubleValueField(e, FIELD_SWIPE_VX, g->vx);
			CGEventSetDoubleValueField(e, FIELD_SWIPE_VY, g->vy);
			CGEventSetIntegerValueField(e, FIELD_SWIPE_MASK, phase);
			CGEventSetIntegerValueField(e, FIELD_FLAVOR, 3);
		}
	}
	if ((how & MRDP_GESTURE_AS_HID) && have_hid())
	{
		hid_event h = hid_payload(g, type, phase);
		if (h)
		{
			hid.attach(e, h);
			CFRelease(h);
		}
	}
	return e;
}

CGEventRef mrdp_gesture_companion(CGEventSourceRef source)
{
	CGEventRef e = CGEventCreate(source);
	if (e)
		CGEventSetType(e, EVENT_GESTURE);
	return e;
}

static void post(CGEventRef e, CGPoint at, CGEventFlags flags)
{
	if (!e)
		return;
	CGEventSetLocation(e, at);
	CGEventSetFlags(e, flags);
	CGEventPost(kCGHIDEventTap, e);
	CFRelease(e);
}

void mrdp_gesture_post(CGEventSourceRef source, const mrdp_gesture* g, CGPoint at, CGEventFlags flags)
{
	post(mrdp_gesture_event(source, g, MRDP_GESTURE_AS_FIELDS | MRDP_GESTURE_AS_HID), at, flags);
	if (hid_type(g->kind) == HID_DOCK_SWIPE)
		post(mrdp_gesture_companion(source), at, flags);
}

void mrdp_gesture_post_scroll(CGEventSourceRef source, double dx, double dy, uint8_t phase, CGPoint at, CGEventFlags flags)
{
	CGEventRef e = phase <= 5 ? CGEventCreate(source) : NULL;
	if (!e)
		return;
	CGEventSetType(e, EVENT_GESTURE);
	CGEventSetIntegerValueField(e, FIELD_HID_TYPE, HID_SCROLL);
	CGEventSetIntegerValueField(e, FIELD_PHASE, phases[phase]);
	CGEventSetDoubleValueField(e, FIELD_SCROLL_X, dx);
	CGEventSetDoubleValueField(e, FIELD_SCROLL_Y, dy);
	post(e, at, flags);
}
