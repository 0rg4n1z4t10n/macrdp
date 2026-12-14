// macrdp: keyboard and mouse injection.
#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct mrdp_input mrdp_input;

// bounds: the shared display in global points. width/height: the RDP desktop
// size in pixels. Client coordinates are scaled from one to the other.
mrdp_input* mrdp_input_new(CGRect bounds, uint32_t width, uint32_t height);
void mrdp_input_free(mrdp_input* in);
void mrdp_input_set_geometry(mrdp_input* in, CGRect bounds, uint32_t width, uint32_t height);

bool mrdp_input_has_access(void);

void mrdp_input_synchronize(mrdp_input* in, uint32_t flags);
void mrdp_input_keyboard(mrdp_input* in, uint16_t flags, uint8_t code);
void mrdp_input_unicode(mrdp_input* in, uint16_t flags, uint16_t code);
void mrdp_input_mouse(mrdp_input* in, uint16_t flags, uint16_t x, uint16_t y);
void mrdp_input_extended_mouse(mrdp_input* in, uint16_t flags, uint16_t x, uint16_t y);
void mrdp_input_release_all(mrdp_input* in);
