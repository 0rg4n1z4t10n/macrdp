// Checks server/askcode.c: the digits against values worked out apart (codetest.sh), and the waits.

#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "askcode.h"

static void waits(void)
{
	mrdp_ask_limits l = { 0 };
	double t = 1000;
	assert(mrdp_ask_wait(&l, "a", t) == 0);
	const double expected[] = { 10, 30, 120, 300 };
	for (int i = 0; i < 4; i++)
	{
		mrdp_ask_began(&l, "a", t);
		assert(mrdp_ask_wait(&l, "a", t) == expected[i]);
		t += 5; // leaves or is declined after 5 s: the wait starts then
		mrdp_ask_ended(&l, "a", false, t);
		assert(mrdp_ask_wait(&l, "a", t) == expected[i]);
		assert(mrdp_ask_wait(&l, "b", t) == 10);
		assert(mrdp_ask_wait(&l, "b", t + 10) == 0);
		t += expected[i];
		assert(mrdp_ask_wait(&l, "a", t) == 0);
	}

	// Many addresses: five requests in ten minutes, whoever sends them.
	memset(&l, 0, sizeof(l));
	int asked = 0;
	for (int i = 0; i < 36000; i++)
	{
		char address[16];
		snprintf(address, sizeof(address), "x%d", i);
		const double now = 1000 + i * 0.1;
		if (mrdp_ask_wait(&l, address, now) > 0)
			continue;
		mrdp_ask_began(&l, address, now);
		mrdp_ask_ended(&l, address, false, now);
		asked++;
	}
	assert(asked == 30); // in an hour

	// An accepted one clears its own address and no other's; a pause holds for everyone.
	memset(&l, 0, sizeof(l));
	for (int i = 0; i < 3; i++)
	{
		mrdp_ask_began(&l, i ? "a" : "b", 5000 + i);
		mrdp_ask_ended(&l, i ? "a" : "b", i == 2, 5000 + i);
	}
	assert(mrdp_ask_wait(&l, "a", 5012) == 0);
	mrdp_ask_began(&l, "b", 5012);
	mrdp_ask_ended(&l, "b", false, 5012);
	assert(mrdp_ask_wait(&l, "b", 5012) == 30);
	l.pausedUntil = 8600;
	assert(mrdp_ask_wait(&l, "a", 5000) == 3600);
	assert(mrdp_ask_wait(&l, "a", 8600) == 0);
}

int main(void)
{
	waits();
	uint8_t secret[32], viewers[32], macrdps[32], seal[32];
	for (int i = 0; i < 32; i++)
	{
		secret[i] = (uint8_t)i;
		viewers[i] = (uint8_t)(100 + i);
		macrdps[i] = (uint8_t)(200 + i);
	}
	mrdp_ask_commitment(macrdps, seal);
	for (int i = 0; i < 32; i++)
		printf("%02x", seal[i]);
	printf(" %06u\n", mrdp_ask_code(secret, viewers, macrdps));
	return 0;
}
