// macrdp: keyboard and mouse injection.
#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

#include "gestures.h"

typedef struct mrdp_input mrdp_input;

// The user data (kCGEventSourceUserData) of the events made here, so that macrdp knows its own.
#define MRDP_INPUT_MARK 0x6d72647000000001ll

// bounds: the shared display in global points. width/height: the RDP desktop
// size in pixels. Client coordinates are scaled from one to the other.
mrdp_input* mrdp_input_new(CGRect bounds, uint32_t width, uint32_t height);
void mrdp_input_free(mrdp_input* in);
void mrdp_input_set_geometry(mrdp_input* in, CGRect bounds, uint32_t width, uint32_t height);

// From here on events go to one window of one app (direct.h), without the
// pointer. origin: its top left, in global points. pid 0: to the pointer again.
void mrdp_input_aim(mrdp_input* in, pid_t pid, uint32_t window, CGPoint origin);

bool mrdp_input_has_access(void);

void mrdp_input_synchronize(mrdp_input* in, uint32_t flags);
void mrdp_input_keyboard(mrdp_input* in, uint16_t flags, uint8_t code);
void mrdp_input_unicode(mrdp_input* in, uint16_t flags, uint16_t code);
void mrdp_input_mouse(mrdp_input* in, uint16_t flags, uint16_t x, uint16_t y);
void mrdp_input_extended_mouse(mrdp_input* in, uint16_t flags, uint16_t x, uint16_t y);
void mrdp_input_release_all(mrdp_input* in);
void mrdp_input_release_buttons(mrdp_input* in);
// The app has seen to a press's release in another way.
void mrdp_input_forget_buttons(mrdp_input* in);

// For the macrdp viewer, which speaks in the desktop's pixels and the Mac's
// own key codes. x and y are desktop pixels (fractions allowed).
void mrdp_input_move_to(mrdp_input* in, double x, double y);
// button: 0 left, 1 right, 2 middle, 3 and 4 the side buttons.
void mrdp_input_button_at(mrdp_input* in, int button, bool down, double x, double y);
// Pixel deltas as NSEvent's scrollingDeltaX/Y give them (positive y: content
// moves down). phase: 0 none (a wheel), 1 began, 2 changed, 3 ended,
// 4 cancelled, 5 may begin. momentum: 0 none, 1 began, 2 changed, 3 ended.
void mrdp_input_scroll_pixels(mrdp_input* in, double dx, double dy, int phase, int momentum);
// The same where the pointer was last moved to, which it may not have reached.
void mrdp_input_scroll_pixels_there(mrdp_input* in, double dx, double dy, int phase, int momentum);
// Where the pointer was last moved to.
void mrdp_input_gesture(mrdp_input* in, const mrdp_gesture* g);
// A Mac virtual key code (kVK_*).
void mrdp_input_mac_key(mrdp_input* in, uint16_t keycode, bool down);
// Types text that has no key, as the iPhone's on-screen keyboard sends it.
void mrdp_input_text(mrdp_input* in, const uint16_t* utf16, size_t count);
