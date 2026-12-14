// Shared memory between capturebench --animate and rdptest --latency, so the
// test client can tell when each colour it decodes was drawn on the server.
// Both run on the same Mac and use the CLOCK_UPTIME_RAW clock.
#pragma once

#include <stdint.h>

#define MRDP_LAT_MAGIC 0x6d726470u
#define MRDP_LAT_LEVELS 50

// Level i is drawn as grey (20 + 4 i).
static inline int mrdp_lat_level(int grey)
{
	const int i = (grey - 20 + 2) / 4;
	return (grey >= 18 && i >= 0 && i < MRDP_LAT_LEVELS) ? i : -1;
}

typedef struct
{
	uint32_t magic;
	uint32_t displayWidth; // display size in pixels
	uint32_t displayHeight;
	uint32_t px; // where to read the colour, in display pixels from the top left
	uint32_t py;
	uint32_t reserved;
	volatile uint64_t commitNs[MRDP_LAT_LEVELS]; // when each level was last drawn
	// A square of one-pixel red and blue columns, to see whether colour
	// detail survives (4:2:0 blends it to purple). Display pixels, top left.
	uint32_t stripesX;
	uint32_t stripesY;
	uint32_t stripesSize; // 0: none
} mrdp_lat_shm;
