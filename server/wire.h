// macrdp: building and reading the viewer protocol's messages: a 32-bit
// little-endian length, a type byte, then fields (little-endian). See
// docs/viewer-protocol.md.
#pragma once

#import <Foundation/Foundation.h>

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "gestures.h"

static inline void put8(NSMutableData* d, uint8_t v)
{
	[d appendBytes:&v length:1];
}
static inline void put16(NSMutableData* d, uint16_t v)
{
	uint8_t b[2] = { (uint8_t)v, (uint8_t)(v >> 8) };
	[d appendBytes:b length:2];
}
static inline void put32(NSMutableData* d, uint32_t v)
{
	uint8_t b[4] = { (uint8_t)v, (uint8_t)(v >> 8), (uint8_t)(v >> 16), (uint8_t)(v >> 24) };
	[d appendBytes:b length:4];
}
static inline void put64(NSMutableData* d, uint64_t v)
{
	put32(d, (uint32_t)v);
	put32(d, (uint32_t)(v >> 32));
}
static inline void putf(NSMutableData* d, float f)
{
	uint32_t v;
	memcpy(&v, &f, 4);
	put32(d, v);
}
static inline void putstr(NSMutableData* d, const char* s)
{
	const size_t n = s ? MIN(strlen(s), 65535) : 0;
	put16(d, (uint16_t)n);
	if (n)
		[d appendBytes:s length:n];
}
// A message with room for its length, filled in by finish().
static inline NSMutableData* message(uint8_t type)
{
	NSMutableData* d = [NSMutableData dataWithCapacity:64];
	put32(d, 0);
	put8(d, type);
	return d;
}
static inline NSData* finish(NSMutableData* d)
{
	const uint32_t n = (uint32_t)(d.length - 4);
	uint8_t* p = d.mutableBytes;
	p[0] = (uint8_t)n;
	p[1] = (uint8_t)(n >> 8);
	p[2] = (uint8_t)(n >> 16);
	p[3] = (uint8_t)(n >> 24);
	return d;
}

typedef struct
{
	const uint8_t* p;
	size_t n;
	bool bad;
} reader;

static inline const uint8_t* take(reader* r, size_t n)
{
	if (r->bad || r->n < n)
	{
		r->bad = true;
		return NULL;
	}
	const uint8_t* p = r->p;
	r->p += n;
	r->n -= n;
	return p;
}
static inline uint8_t get8(reader* r)
{
	const uint8_t* p = take(r, 1);
	return p ? p[0] : 0;
}
static inline uint16_t get16(reader* r)
{
	const uint8_t* p = take(r, 2);
	return p ? (uint16_t)(p[0] | (p[1] << 8)) : 0;
}
static inline uint32_t get32(reader* r)
{
	const uint8_t* p = take(r, 4);
	return p ? ((uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) |
	            ((uint32_t)p[3] << 24))
	         : 0;
}
static inline uint64_t get64(reader* r)
{
	const uint64_t lo = get32(r);
	return lo | ((uint64_t)get32(r) << 32);
}
static inline float getf(reader* r)
{
	const uint32_t v = get32(r);
	float f;
	memcpy(&f, &v, 4);
	return isfinite(f) ? f : 0;
}
// A string as a new C string (free it), or NULL.
static inline char* getstr(reader* r)
{
	const uint16_t n = get16(r);
	const uint8_t* p = take(r, n);
	if (!p)
		return NULL;
	char* s = malloc((size_t)n + 1);
	if (!s)
		return NULL;
	memcpy(s, p, n);
	s[n] = '\0';
	return s;
}
static inline mrdp_gesture get_gesture(reader* r)
{
	mrdp_gesture g = { 0 };
	g.kind = get8(r);
	g.phase = get8(r);
	g.value = getf(r);
	g.vx = getf(r);
	g.vy = getf(r);
	return g;
}
