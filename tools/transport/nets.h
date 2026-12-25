// macrdp: the networks that simtest and badnet make up.
#pragma once

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

typedef struct
{
	const char* name;
	double mbps, delayMs, queueKB; // delay: one way
	double loss;
	double jitterMs;               // the longest; most is much shorter
	double burstEvery, burstMs, burstLoss;
	double gapEvery, gapMs;        // nothing gets through
	double reorder, duplicate, corrupt;
	bool blocked, noUDP;
	uint32_t largest;
} net;

static const net g_nets[] = {
	{ .name = "clean", .mbps = 1000, .delayMs = 0.5, .queueKB = 512 },
	{ .name = "wifi", .mbps = 300, .delayMs = 1.5, .queueKB = 512, .loss = 0.001 },
	{ .name = "loss1", .mbps = 300, .delayMs = 1.5, .queueKB = 512, .loss = 0.01 },
	{ .name = "loss3", .mbps = 300, .delayMs = 1.5, .queueKB = 512, .loss = 0.03 },
	{ .name = "bursts", .mbps = 300, .delayMs = 1.5, .queueKB = 512, .burstEvery = 0.4, .burstMs = 10, .burstLoss = 0.5 },
	{ .name = "gaps", .mbps = 300, .delayMs = 1.5, .queueKB = 512, .gapEvery = 1.6, .gapMs = 100 },
	{ .name = "jitter", .mbps = 300, .delayMs = 1, .queueKB = 512, .loss = 0.002, .jitterMs = 10 },
	{ .name = "narrow", .mbps = 30, .delayMs = 5, .queueKB = 100, .loss = 0.001 },
	{ .name = "noudp", .mbps = 1000, .delayMs = 0.5, .queueKB = 512, .noUDP = true },
	{ .name = "shallow", .mbps = 100, .delayMs = 1, .queueKB = 30 },
};
#define NETS (int)(sizeof(g_nets) / sizeof(*g_nets))

static inline const net* net_named(const char* name)
{
	for (int i = 0; i < NETS; i++)
	{
		if (!strcmp(g_nets[i].name, name))
			return &g_nets[i];
	}
	return NULL;
}

// The delay at a time: a new one every few milliseconds, most of them short,
// as Wi-Fi's are. What it holds up arrives bunched, not out of order.
static double net_jitter(const net* n, uint64_t ns)
{
	uint64_t x = (ns / 3000000) * 0x9e3779b97f4a7c15ull;
	x ^= x >> 29;
	x *= 0xbf58476d1ce4e5b9ull;
	x ^= x >> 32;
	const double u = (double)(uint32_t)x / 4294967296.0;
	return n->jitterMs * u * u * u;
}

// Whether a datagram sent now is lost to the air. r: random, 0 to 1.
static bool net_loses(const net* n, uint64_t ns, double r)
{
	const double t = (double)ns / 1e9;
	if (n->blocked || (n->gapEvery > 0 && fmod(t, n->gapEvery) > n->gapEvery - n->gapMs / 1000))
		return true;
	const bool burst = n->burstEvery > 0 && fmod(t, n->burstEvery) > n->burstEvery - n->burstMs / 1000;
	return r < (burst ? n->burstLoss : n->loss);
}
