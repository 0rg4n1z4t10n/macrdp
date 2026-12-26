// macrdp: the digits of a request to be let in, and how often to take one. See askcode.h.

#include "askcode.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

#include <openssl/evp.h>
#include <openssl/hmac.h>

static const char kCommitment[] = "macrdp ask commitment";
static const char kCode[] = "macrdp ask code";

void mrdp_ask_commitment(const uint8_t number[MRDP_ASK_BYTES], uint8_t out[MRDP_ASK_BYTES])
{
	uint8_t in[sizeof(kCommitment) - 1 + MRDP_ASK_BYTES];
	memcpy(in, kCommitment, sizeof(kCommitment) - 1);
	memcpy(in + sizeof(kCommitment) - 1, number, MRDP_ASK_BYTES);
	EVP_Digest(in, sizeof(in), out, NULL, EVP_sha256(), NULL);
}

uint32_t mrdp_ask_code(const uint8_t secret[MRDP_ASK_BYTES], const uint8_t viewers[MRDP_ASK_BYTES],
                       const uint8_t macrdps[MRDP_ASK_BYTES])
{
	uint8_t in[sizeof(kCode) - 1 + 2 * MRDP_ASK_BYTES];
	memcpy(in, kCode, sizeof(kCode) - 1);
	memcpy(in + sizeof(kCode) - 1, viewers, MRDP_ASK_BYTES);
	memcpy(in + sizeof(kCode) - 1 + MRDP_ASK_BYTES, macrdps, MRDP_ASK_BYTES);
	uint8_t mac[EVP_MAX_MD_SIZE] = { 0 };
	unsigned int n = 0;
	HMAC(EVP_sha256(), secret, MRDP_ASK_BYTES, in, sizeof(in), mac, &n);
	uint64_t v = 0;
	for (int i = 0; i < 8; i++)
		v = v << 8 | mac[i];
	return (uint32_t)(v % 1000000);
}

static bool recent(double at, double now)
{
	return at > 0 && now - at < MRDP_ASK_WINDOW_S;
}

double mrdp_ask_wait(const mrdp_ask_limits* l, const char* address, double now)
{
	static const double kWaits[MRDP_ASK_KEPT + 1] = { 0, 10, 30, 120, 300, MRDP_ASK_WINDOW_S };
	int all = 0, own = 0;
	double oldest = INFINITY, ownNewest = 0;
	for (int i = 0; i < MRDP_ASK_KEPT; i++)
	{
		const double at = l->kept[i].at;
		if (!recent(at, now))
			continue;
		all++;
		oldest = fmin(oldest, at);
		if (strncmp(l->kept[i].address, address, sizeof(l->kept[i].address) - 1) == 0)
		{
			own++;
			ownNewest = fmax(ownNewest, at);
		}
	}
	double wait = fmax(0, fmax(l->pausedUntil, l->quietUntil) - now);
	if (own)
		wait = fmax(wait, ownNewest + kWaits[own] - now);
	if (all == MRDP_ASK_KEPT)
		wait = fmax(wait, oldest + MRDP_ASK_WINDOW_S - now);
	return wait;
}

void mrdp_ask_began(mrdp_ask_limits* l, const char* address, double now)
{
	int slot = 0;
	for (int i = 1; i < MRDP_ASK_KEPT; i++)
		if (l->kept[i].at < l->kept[slot].at)
			slot = i;
	snprintf(l->kept[slot].address, sizeof(l->kept[slot].address), "%s", address);
	l->kept[slot].at = now;
}

void mrdp_ask_ended(mrdp_ask_limits* l, const char* address, bool accepted, double now)
{
	if (accepted)
	{
		for (int i = 0; i < MRDP_ASK_KEPT; i++)
			if (strncmp(l->kept[i].address, address, sizeof(l->kept[i].address) - 1) == 0)
				memset(&l->kept[i], 0, sizeof(l->kept[i]));
		return;
	}
	l->quietUntil = now + 10;
	int newest = -1;
	for (int i = 0; i < MRDP_ASK_KEPT; i++)
		if (l->kept[i].at > 0 && strncmp(l->kept[i].address, address, sizeof(l->kept[i].address) - 1) == 0 &&
		    (newest < 0 || l->kept[i].at > l->kept[newest].at))
			newest = i;
	if (newest >= 0)
		l->kept[newest].at = now;
}
