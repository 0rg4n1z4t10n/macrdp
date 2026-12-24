// Shared memory in which wintestapp tells the tools beside it when it drew what.
#pragma once

#include <stdint.h>

#define WINSHM_MAGIC 0x77696e31u
#define WINSHM_LEVELS 50
#define WINSHM_WINDOWS 24

typedef struct
{
	volatile uint32_t windowNumber; // 0: no such window
	volatile float x, y;            // where the grey patch is, points from the window's top left
	volatile float width, height;   // the window's size, points
	volatile uint32_t frozen;       // a level it stays on, +1 (0: animating)
	volatile uint64_t commitNs[WINSHM_LEVELS]; // CLOCK_UPTIME_RAW, when each grey was last drawn
} winshm_window;

typedef struct
{
	uint32_t magic;
	uint32_t pid;
	volatile uint64_t commandNs; // when the last command was carried out
	winshm_window windows[WINSHM_WINDOWS];
} winshm;

static inline int winshm_level(int grey)
{
	const int i = (grey - 20 + 2) / 4;
	return (grey >= 18 && i >= 0 && i < WINSHM_LEVELS) ? i : -1;
}
