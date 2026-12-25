// macrdp: keyboard and mouse injection.
//
// The event handling follows FreeRDP's macOS shadow subsystem
// (server/shadow/Mac/mac_shadow.c, Copyright 2011-2014 Marc-Andre Moreau,
// Copyright 2026 Cong Zhang, Apache License 2.0).

#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>

#include <math.h>
#include <stdlib.h>

#ifndef MRDP_NO_RDP
#include <winpr/input.h>
#include <freerdp/input.h>
#endif

#import "direct.h"
#include "input.h"
#include "log.h"

#define CLICK_MS 500
#define CLICK_DISTANCE 4.0

enum
{
	KEY_D = 0x02,
	MAC_VK_COMMAND = 0x37,
	MAC_VK_SHIFT = 0x38,
	MAC_VK_CAPSLOCK = 0x39,
	MAC_VK_OPTION = 0x3A,
	MAC_VK_CONTROL = 0x3B,
	MAC_VK_RIGHT_COMMAND = 0x36,
	MAC_VK_RIGHT_SHIFT = 0x3C,
	MAC_VK_RIGHT_OPTION = 0x3D,
	MAC_VK_RIGHT_CONTROL = 0x3E,
	MAC_VK_FUNCTION = 0x3F
};

struct mrdp_input
{
	CGRect bounds;
	uint32_t width;
	uint32_t height;
	CGEventFlags modifiers;
	uint32_t buttonsDown;
	uint64_t lastClickTime;
	CGMouseButton lastClickButton;
	CGPoint lastClickPoint;
	int64_t clickCount;
	int32_t wheelRemainder[2];
	CGPoint lastPoint;
	bool keysDown[256];
	uint32_t gestures; // begun and not ended, a bit for each kind
	CGEventSourceRef source;
	pid_t aimedAt; // the app whose window events go to, or 0: the pointer
	uint32_t aimWindow;
	CGPoint aimOrigin;
	int64_t pressNumber;
	uint64_t pressNs;
	uint64_t clicksNs; // the first of the presses that came soon after each other
};

static uint64_t now_ms(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ULL;
}

static CGEventFlags modifier_flag(CGKeyCode keycode)
{
	switch (keycode)
	{
		case MAC_VK_SHIFT:
		case MAC_VK_RIGHT_SHIFT:
			return kCGEventFlagMaskShift;
		case MAC_VK_CONTROL:
		case MAC_VK_RIGHT_CONTROL:
			return kCGEventFlagMaskControl;
		case MAC_VK_OPTION:
		case MAC_VK_RIGHT_OPTION:
			return kCGEventFlagMaskAlternate;
		case MAC_VK_COMMAND:
		case MAC_VK_RIGHT_COMMAND:
			return kCGEventFlagMaskCommand;
		case MAC_VK_FUNCTION:
			return kCGEventFlagMaskSecondaryFn;
		default:
			return 0;
	}
}

static void post_key(mrdp_input* in, CGEventRef event)
{
	if (in->aimedAt)
		mrdp_direct_post_key(event, in->aimedAt);
	else
		CGEventPost(kCGHIDEventTap, event);
	CFRelease(event);
}

static void post_mouse(mrdp_input* in, CGEventRef event)
{
	if (in->aimedAt)
	{
		const CGPoint at = CGEventGetLocation(event);
		mrdp_direct_post_mouse(event, in->aimedAt, in->aimWindow,
		                       CGPointMake(at.x - in->aimOrigin.x, at.y - in->aimOrigin.y));
	}
	else
		CGEventPost(kCGHIDEventTap, event);
	CFRelease(event);
}

static void post_gesture(mrdp_input* in, CGEventRef event, CGPoint at)
{
	if (!event)
		return;
	CGEventSetLocation(event, at);
	CGEventSetFlags(event, in->modifiers);
	post_mouse(in, event);
}

bool mrdp_input_has_access(void)
{
	return AXIsProcessTrusted();
}

mrdp_input* mrdp_input_new(CGRect bounds, uint32_t width, uint32_t height)
{
	mrdp_input* in = calloc(1, sizeof(*in));
	if (!in)
		return NULL;
	in->source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
	if (in->source)
		CGEventSourceSetUserData(in->source, MRDP_INPUT_MARK);
	mrdp_input_set_geometry(in, bounds, width, height);
	in->lastClickButton = (CGMouseButton)UINT32_MAX;
	return in;
}

void mrdp_input_free(mrdp_input* in)
{
	if (!in)
		return;
	mrdp_input_release_all(in);
	if (in->source)
		CFRelease(in->source);
	free(in);
}

void mrdp_input_set_geometry(mrdp_input* in, CGRect bounds, uint32_t width, uint32_t height)
{
	in->bounds = bounds;
	in->width = width ? width : 1;
	in->height = height ? height : 1;
}

void mrdp_input_aim(mrdp_input* in, pid_t pid, uint32_t window, CGPoint origin)
{
	in->aimedAt = pid;
	in->aimWindow = window;
	in->aimOrigin = origin;
}

#ifndef MRDP_NO_RDP
void mrdp_input_synchronize(mrdp_input* in, uint32_t flags)
{
	// Caps Lock is the only lock key a Mac has. Posted events carry
	// in->modifiers, so following the client's state is enough.
	if (flags & KBD_SYNC_CAPS_LOCK)
		in->modifiers |= kCGEventFlagMaskAlphaShift;
	else
		in->modifiers &= ~kCGEventFlagMaskAlphaShift;
}
#endif

static void key_event(mrdp_input* in, CGKeyCode keycode, bool down)
{
	if ((keycode == MAC_VK_CAPSLOCK) && !down)
		return;

	CGEventRef event = CGEventCreateKeyboardEvent(in->source, keycode, down);
	if (!event)
		return;

	// Posted events do not move the system's modifier state, so modifiers are
	// tracked here and set on every event; a modifier key itself becomes a
	// flags-changed event, as from a real keyboard.
	const CGEventFlags modifier = modifier_flag(keycode);
	if (modifier)
	{
		if (down)
			in->modifiers |= modifier;
		else
			in->modifiers &= ~modifier;
		CGEventSetType(event, kCGEventFlagsChanged);
	}
	else if (keycode == MAC_VK_CAPSLOCK)
	{
		in->modifiers ^= kCGEventFlagMaskAlphaShift;
		CGEventSetType(event, kCGEventFlagsChanged);
	}

	if (keycode < 256)
		in->keysDown[keycode] = down;

	CGEventSetFlags(event, in->modifiers);
	post_key(in, event);
}

#ifndef MRDP_NO_RDP
void mrdp_input_keyboard(mrdp_input* in, uint16_t flags, uint8_t code)
{
	DWORD scancode = code;
	if (flags & KBD_FLAGS_EXTENDED)
		scancode |= KBDEXT;

	DWORD vkcode = GetVirtualKeyCodeFromVirtualScanCode(scancode, WINPR_KBD_TYPE_IBM_ENHANCED);
	if (flags & KBD_FLAGS_EXTENDED)
		vkcode |= KBDEXT;
	const DWORD keycode = GetKeycodeFromVirtualKeyCode(vkcode, WINPR_KEYCODE_TYPE_APPLE);

	// Apple's key code 0 is A: any other key that maps to 0 has no Mac key
	if ((keycode == 0) && ((vkcode & 0xFF) != VK_KEY_A))
	{
		MRDP_DBG("no Mac key for scancode 0x%04x", (unsigned)scancode);
		return;
	}

	const bool down = (flags & KBD_FLAGS_RELEASE) ? false : true;
	key_event(in, (CGKeyCode)keycode, down);
}

void mrdp_input_unicode(mrdp_input* in, uint16_t flags, uint16_t code)
{
	const bool down = (flags & KBD_FLAGS_RELEASE) ? false : true;
	CGEventRef event = CGEventCreateKeyboardEvent(in->source, 0, down);
	if (!event)
		return;
	const UniChar character = code;
	CGEventKeyboardSetUnicodeString(event, 1, &character);
	post_key(in, event);
}

static CGPoint to_point(const mrdp_input* in, uint16_t x, uint16_t y)
{
	const CGFloat sx = in->bounds.size.width / (CGFloat)in->width;
	const CGFloat sy = in->bounds.size.height / (CGFloat)in->height;
	return CGPointMake(in->bounds.origin.x + ((CGFloat)x + 0.5) * sx,
	                   in->bounds.origin.y + ((CGFloat)y + 0.5) * sy);
}
#endif

static void mouse_event(mrdp_input* in, CGEventType type, CGPoint point, CGMouseButton button,
                        int64_t clicks)
{
	CGEventRef event = CGEventCreateMouseEvent(in->source, type, point, button);
	if (!event)
		return;
	if (clicks > 0)
		CGEventSetIntegerValueField(event, kCGMouseEventClickState, clicks);
	// Movement deltas let apps that read them (games, 3D tools) follow the mouse.
	if ((type == kCGEventMouseMoved) || (type == kCGEventLeftMouseDragged) ||
	    (type == kCGEventRightMouseDragged) || (type == kCGEventOtherMouseDragged))
	{
		CGEventSetIntegerValueField(event, kCGMouseEventDeltaX,
		                            (int64_t)lround(point.x - in->lastPoint.x));
		CGEventSetIntegerValueField(event, kCGMouseEventDeltaY,
		                            (int64_t)lround(point.y - in->lastPoint.y));
	}
	if (in->aimedAt && type != kCGEventMouseMoved)
	{
		CGEventSetIntegerValueField(event, kCGMouseEventNumber, in->pressNumber);
		// A click puts its window over those of the app in front, unless
		// something was done at this Mac after the time on the event. The time
		// between clicks stays right.
		const int time = 58; // of the event, in ns
		const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
		if (type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown || type == kCGEventOtherMouseDown)
		{
			if (now - in->pressNs > 5 * NSEC_PER_SEC)
				in->clicksNs = now;
			in->pressNs = now;
		}
		CGEventSetIntegerValueField(event, (CGEventField)time, (int64_t)(NSEC_PER_SEC + now - in->clicksNs));
	}
	in->lastPoint = point;
	CGEventSetFlags(event, in->modifiers);
	post_mouse(in, event);
}

static void mouse_move(mrdp_input* in, CGPoint point)
{
	if (in->buttonsDown & (1u << kCGMouseButtonLeft))
		return mouse_event(in, kCGEventLeftMouseDragged, point, kCGMouseButtonLeft, 0);
	if (in->buttonsDown & (1u << kCGMouseButtonRight))
		return mouse_event(in, kCGEventRightMouseDragged, point, kCGMouseButtonRight, 0);
	for (uint32_t button = kCGMouseButtonCenter; button < 32; button++)
	{
		if (in->buttonsDown & (1u << button))
			return mouse_event(in, kCGEventOtherMouseDragged, point, (CGMouseButton)button, 0);
	}
	mouse_event(in, kCGEventMouseMoved, point, kCGMouseButtonLeft, 0);
}

static void mouse_button(mrdp_input* in, CGMouseButton button, bool down, CGPoint point)
{
	CGEventType type;
	switch (button)
	{
		case kCGMouseButtonLeft:
			type = down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp;
			break;
		case kCGMouseButtonRight:
			type = down ? kCGEventRightMouseDown : kCGEventRightMouseUp;
			break;
		default:
			type = down ? kCGEventOtherMouseDown : kCGEventOtherMouseUp;
			break;
	}

	// macOS counts clicks from the click state of the event itself
	if (down)
	{
		const uint64_t now = now_ms();
		if ((button == in->lastClickButton) && (now - in->lastClickTime <= CLICK_MS) &&
		    (fabs(point.x - in->lastClickPoint.x) <= CLICK_DISTANCE) &&
		    (fabs(point.y - in->lastClickPoint.y) <= CLICK_DISTANCE))
			in->clickCount++;
		else
			in->clickCount = 1;
		in->lastClickTime = now;
		in->lastClickButton = button;
		in->lastClickPoint = point;
		in->buttonsDown |= (1u << button);
		in->pressNumber++;
	}
	else
	{
		if (!(in->buttonsDown & (1u << button)))
			return;
		in->buttonsDown &= ~(1u << button);
	}

	const int64_t clicks = (button == in->lastClickButton) ? in->clickCount : 1;
	mouse_event(in, type, point, button, clicks);
}

#ifndef MRDP_NO_RDP
static void mouse_wheel(mrdp_input* in, uint16_t flags, bool horizontal)
{
	// 9-bit two's complement, 120 for one notch
	int32_t delta = flags & WheelRotationMask;
	if (flags & PTR_FLAGS_WHEEL_NEGATIVE)
		delta -= 0x200;

	// Send pixel scrolls so high resolution wheels and touchpads scroll
	// smoothly; 120 units (one notch) is about three lines.
	int32_t* remainder = &in->wheelRemainder[horizontal ? 1 : 0];
	*remainder += delta;
	const int32_t pixels = (*remainder * 40) / 120;
	if (pixels == 0)
		return;
	*remainder -= (pixels * 120) / 40;

	// RDP: positive is up, and right; Quartz: positive is up, and left
	const int32_t vertical = horizontal ? 0 : pixels;
	const int32_t sideways = horizontal ? -pixels : 0;
	CGEventRef event =
	    CGEventCreateScrollWheelEvent(in->source, kCGScrollEventUnitPixel, 2, vertical, sideways);
	if (!event)
		return;
	CGEventSetFlags(event, in->modifiers);
	post_mouse(in, event);
}

void mrdp_input_mouse(mrdp_input* in, uint16_t flags, uint16_t x, uint16_t y)
{
	if (flags & PTR_FLAGS_WHEEL)
		return mouse_wheel(in, flags, false);
	if (flags & PTR_FLAGS_HWHEEL)
		return mouse_wheel(in, flags, true);

	const CGPoint point = to_point(in, x, y);
	if (flags & PTR_FLAGS_MOVE)
		mouse_move(in, point);

	const bool down = (flags & PTR_FLAGS_DOWN) ? true : false;
	if (flags & PTR_FLAGS_BUTTON1)
		mouse_button(in, kCGMouseButtonLeft, down, point);
	else if (flags & PTR_FLAGS_BUTTON2)
		mouse_button(in, kCGMouseButtonRight, down, point);
	else if (flags & PTR_FLAGS_BUTTON3)
		mouse_button(in, kCGMouseButtonCenter, down, point);
}

void mrdp_input_extended_mouse(mrdp_input* in, uint16_t flags, uint16_t x, uint16_t y)
{
	const CGPoint point = to_point(in, x, y);
	if (flags & PTR_FLAGS_MOVE)
		mouse_move(in, point);

	// X1 and X2 are the fourth and fifth buttons, 3 and 4 counted from 0
	const bool down = (flags & PTR_XFLAGS_DOWN) ? true : false;
	if (flags & PTR_XFLAGS_BUTTON1)
		mouse_button(in, (CGMouseButton)3, down, point);
	else if (flags & PTR_XFLAGS_BUTTON2)
		mouse_button(in, (CGMouseButton)4, down, point);
}
#endif

void mrdp_input_release_all(mrdp_input* in)
{
	// Never leave a key or button stuck down when a client goes away
	for (uint32_t k = 0; k < 256; k++)
	{
		if (in->keysDown[k])
			key_event(in, (CGKeyCode)k, false);
	}
	mrdp_input_release_buttons(in);
	for (uint8_t kind = 0; kind < 32; kind++)
	{
		const mrdp_gesture g = { .kind = kind, .phase = 4 };
		if (in->gestures & (1u << kind))
			mrdp_input_gesture(in, &g);
	}
	in->modifiers &= kCGEventFlagMaskAlphaShift;
}

void mrdp_input_release_buttons(mrdp_input* in)
{
	const mrdp_gesture pressure = { .kind = MRDP_GESTURE_PRESSURE, .phase = 3 };
	mrdp_input_gesture(in, &pressure);
	for (uint32_t b = 0; b < 32; b++)
	{
		if (in->buttonsDown & (1u << b))
			mouse_button(in, (CGMouseButton)b, false, in->lastPoint);
	}
}

void mrdp_input_forget_buttons(mrdp_input* in)
{
	in->buttonsDown = 0;
}

// ---- The macrdp viewer's input ----

static CGPoint to_point_f(const mrdp_input* in, double x, double y)
{
	const CGFloat sx = in->bounds.size.width / (CGFloat)in->width;
	const CGFloat sy = in->bounds.size.height / (CGFloat)in->height;
	if (!in->aimedAt) // a window can reach past the screens
	{
		x = fmin(fmax(x, 0), (double)in->width - 0.01);
		y = fmin(fmax(y, 0), (double)in->height - 0.01);
	}
	return CGPointMake(in->bounds.origin.x + (CGFloat)x * sx, in->bounds.origin.y + (CGFloat)y * sy);
}

void mrdp_input_move_to(mrdp_input* in, double x, double y)
{
	mouse_move(in, to_point_f(in, x, y));
}

void mrdp_input_button_at(mrdp_input* in, int button, bool down, double x, double y)
{
	if (button < 0 || button > 31)
		return;
	const CGPoint point = to_point_f(in, x, y);
	if (fabs(point.x - in->lastPoint.x) > 0.01 || fabs(point.y - in->lastPoint.y) > 0.01)
		mouse_move(in, point);
	CGMouseButton b = kCGMouseButtonLeft;
	if (button == 1)
		b = kCGMouseButtonRight;
	else if (button == 2)
		b = kCGMouseButtonCenter;
	else if (button > 2)
		b = (CGMouseButton)button;
	if (down == ((in->buttonsDown & (1u << b)) != 0))
		return; // already in that state
	mouse_button(in, b, down, point);
}

static double g_scroll_rest[2];

static void scroll_pixels(mrdp_input* in, double dx, double dy, int phase, int momentum, const CGPoint* at)
{
	// Whole pixels in the event, with the fraction carried to the next one;
	// the exact amounts also go in the point-delta fields.
	g_scroll_rest[0] += dx;
	g_scroll_rest[1] += dy;
	const int32_t px = (int32_t)trunc(g_scroll_rest[0]);
	const int32_t py = (int32_t)trunc(g_scroll_rest[1]);
	g_scroll_rest[0] -= px;
	g_scroll_rest[1] -= py;

	CGEventRef event = CGEventCreateScrollWheelEvent(in->source, kCGScrollEventUnitPixel, 2, py, px);
	if (!event)
		return;
	static const int64_t phases[] = { 0, kCGScrollPhaseBegan, kCGScrollPhaseChanged,
		                              kCGScrollPhaseEnded, kCGScrollPhaseCancelled,
		                              kCGScrollPhaseMayBegin };
	static const int64_t momenta[] = { kCGMomentumScrollPhaseNone, kCGMomentumScrollPhaseBegin,
		                               kCGMomentumScrollPhaseContinue, kCGMomentumScrollPhaseEnd };
	if (phase > 0 || momentum > 0)
	{
		CGEventSetIntegerValueField(event, kCGScrollWheelEventIsContinuous, 1);
		if (phase >= 0 && phase <= 5)
			CGEventSetIntegerValueField(event, kCGScrollWheelEventScrollPhase, phases[phase]);
		if (momentum >= 0 && momentum <= 3)
			CGEventSetIntegerValueField(event, kCGScrollWheelEventMomentumPhase, momenta[momentum]);
	}
	CGEventSetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis1, py);
	CGEventSetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis2, px);
	CGEventSetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis1, dy / 10.0);
	CGEventSetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis2, dx / 10.0);
	CGEventSetFlags(event, in->modifiers);
	if (at || in->aimedAt)
		CGEventSetLocation(event, at ? *at : in->lastPoint);
	const CGPoint there = CGEventGetLocation(event);
	post_mouse(in, event);
	if (phase > 0)
		post_gesture(in, mrdp_gesture_scroll_event(in->source, dx, dy, (uint8_t)phase), there);
}

void mrdp_input_scroll_pixels(mrdp_input* in, double dx, double dy, int phase, int momentum)
{
	scroll_pixels(in, dx, dy, phase, momentum, NULL);
}

void mrdp_input_scroll_pixels_there(mrdp_input* in, double dx, double dy, int phase, int momentum)
{
	scroll_pixels(in, dx, dy, phase, momentum, &in->lastPoint);
}

void mrdp_input_gesture(mrdp_input* in, const mrdp_gesture* g)
{
	if (g->kind > 31)
		return;
	if (g->kind == MRDP_GESTURE_LOOK_UP)
	{
		// Look Up has a shortcut, Control-Command-D, and no event of its own.
		// Apps ignore it while a button is held, as it is in a force click.
		if (in->buttonsDown & (1u << kCGMouseButtonLeft))
		{
			const mrdp_gesture released = { .kind = MRDP_GESTURE_PRESSURE, .phase = 3 };
			mrdp_input_gesture(in, &released);
			mouse_button(in, kCGMouseButtonLeft, false, in->lastPoint);
		}
		const CGEventFlags held = in->modifiers;
		in->modifiers = kCGEventFlagMaskControl | kCGEventFlagMaskCommand;
		key_event(in, KEY_D, true);
		key_event(in, KEY_D, false);
		in->modifiers = held;
		return;
	}
	const uint32_t bit = 1u << g->kind;
	const bool ends = g->phase == 3 || g->phase == 4;
	if (g->kind == MRDP_GESTURE_PRESSURE && !ends && !(in->buttonsDown & (1u << kCGMouseButtonLeft)))
		return;
	if (g->phase == 1 || g->phase == 2)
		in->gestures |= bit;
	else if (ends)
	{
		if (!(in->gestures & bit))
			return;
		in->gestures &= ~bit;
	}
	if (g->phase != 2)
		MRDP_DBG("gesture %u, phase %u, %.3f, %.2f %.2f", g->kind, g->phase, g->value, g->vx, g->vy);
	post_gesture(in, mrdp_gesture_event(in->source, g, MRDP_GESTURE_AS_FIELDS | MRDP_GESTURE_AS_HID), in->lastPoint);
	if (g->kind >= MRDP_GESTURE_DOCK_SIDEWAYS)
		post_gesture(in, mrdp_gesture_companion(in->source), in->lastPoint);
}

void mrdp_input_mac_key(mrdp_input* in, uint16_t keycode, bool down)
{
	if (keycode > 0x7f)
		return;
	if (keycode == MAC_VK_CAPSLOCK)
	{
		// A Caps Lock press toggles; its release does nothing.
		if (down)
			key_event(in, (CGKeyCode)keycode, true);
		return;
	}
	key_event(in, (CGKeyCode)keycode, down);
}

void mrdp_input_text(mrdp_input* in, const uint16_t* utf16, size_t count)
{
	while (count > 0)
	{
		const size_t n = count > 20 ? 20 : count;
		for (int down = 1; down >= 0; down--)
		{
			CGEventRef event = CGEventCreateKeyboardEvent(in->source, 0, down ? true : false);
			if (!event)
				return;
			CGEventKeyboardSetUnicodeString(event, (UniCharCount)n, (const UniChar*)utf16);
			post_key(in, event);
		}
		utf16 += n;
		count -= n;
	}
}
