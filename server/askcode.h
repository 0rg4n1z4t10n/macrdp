// macrdp: the six digits that both ends show when a viewer asks to be let in
// (ask.h), and how often viewers may ask.
//
// The digits come from a secret of the one TLS connection between the two
// (RFC 9266's exporter) and a random number from each side. Someone in the
// middle has a connection to each end, so the two ends show different digits.
// macrdp commits to its number before it sees the viewer's, so nobody can try
// numbers until the digits agree: each request is one guess in a million.
#pragma once

#include <stdbool.h>
#include <stdint.h>

#define MRDP_ASK_LABEL "EXPORTER-macrdp-ask"
#define MRDP_ASK_BYTES 32 // the secret, the numbers and the commitment

void mrdp_ask_commitment(const uint8_t number[MRDP_ASK_BYTES], uint8_t out[MRDP_ASK_BYTES]);
// 0 to 999999.
uint32_t mrdp_ask_code(const uint8_t secret[MRDP_ASK_BYTES], const uint8_t viewers[MRDP_ASK_BYTES],
                       const uint8_t macrdps[MRDP_ASK_BYTES]);

// ---- How often ----

#define MRDP_ASK_KEPT 5
#define MRDP_ASK_WINDOW_S 600

// The requests of the last ten minutes that nobody accepted. An address waits
// longer after each of its own; after five from anywhere, everyone waits.
typedef struct
{
	struct
	{
		char address[64];
		double at; // seconds; 0: unused
	} kept[MRDP_ASK_KEPT];
	double pausedUntil;
	double quietUntil; // after each of them nobody may ask for a moment: a popup must not take another's place
} mrdp_ask_limits;

// How many seconds address has to wait before it may ask; 0: it may now.
double mrdp_ask_wait(const mrdp_ask_limits* l, const char* address, double now);
// It asks now. Counted from here on, so that leaving early does not help.
void mrdp_ask_began(mrdp_ask_limits* l, const char* address, double now);
void mrdp_ask_ended(mrdp_ask_limits* l, const char* address, bool accepted, double now);
