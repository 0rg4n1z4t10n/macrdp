// macrdp: messages between macrdp and macrdp Viewer over UDP, beside their
// TLS connection. This is the protocol alone, with no sockets, threads or
// clocks of its own (dglink.h has those), so that tests can run it over a
// made-up network. See docs/viewer-transport.md.
//
// Each side sends messages on numbered streams. A stream's messages arrive
// whole and in order, whatever happens to those of the others. Control
// messages are stream 0: a message of another stream never arrives before the
// control messages that were sent before it.
//
// A message that can't go by UDP (no answer from the other side, or too large
// to be worth it) goes to the tcp callback instead, with the same number: the
// other side puts it in its place with dg_receive_tcp.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define DG_KEY_SIZE 32
#define DG_TAG_SIZE 16
#define DG_NONCE_SIZE 12
#define DG_MAX_DATAGRAM 1440
#define DG_MIN_DATAGRAM 1200
#define DG_MAX_ADDRESS 28
#define DG_CONTROL 0

typedef struct dg dg;

typedef struct
{
	void* context;
	// AES-256-GCM with this side's key to send, the other side's to receive.
	// The tag is the last DG_TAG_SIZE bytes of what is sealed.
	bool (*seal)(void* context, const uint8_t* nonce, const uint8_t* aad, size_t aadSize, const uint8_t* in, size_t n, uint8_t* out);
	bool (*open)(void* context, const uint8_t* nonce, const uint8_t* aad, size_t aadSize, const uint8_t* in, size_t n, uint8_t* out);
	// Sends a datagram. address is as it was given to dg_receive or dg_new.
	void (*output)(void* context, const void* address, size_t addressSize, const uint8_t* datagram, size_t n);
	// A message has come. Free it with free().
	void (*deliver)(void* context, uint32_t stream, uint32_t barrier, uint8_t* message, size_t n);
	// A message to send over TCP, in this order.
	void (*tcp)(void* context, uint32_t stream, uint32_t number, uint32_t barrier, const uint8_t* message, size_t n);
} dg_callbacks;

typedef struct
{
	bool usable;            // messages go by UDP now
	double rttMs, lossRate; // of datagrams, before parity and resending
	double rateMbps;        // what the network is thought to carry
	double queueMs;         // how long datagrams wait in the network
	uint64_t datagrams, lost, resent, recovered; // recovered: pieces worked out from parity
	uint64_t messages, messagesByTcp;
	uint32_t datagramSize;
} dg_stats;

// The viewer's side passes macrdp's address, macrdp's side none: it learns the
// viewer's from datagrams that only the viewer can have made.
dg* dg_new(bool viewer, uint32_t connection, const void* address, size_t addressSize, const dg_callbacks* callbacks, uint64_t nowNs);
void dg_free(dg* d);

// bulk: rather by TCP, so that nothing else has to wait for it.
void dg_send(dg* d, uint32_t stream, const uint8_t* message, size_t n, bool bulk, uint64_t nowNs);

// The connection number of a datagram, or 0 if it is not one of ours.
uint32_t dg_connection(const uint8_t* datagram, size_t n);
// nowNs may be when it arrived rather than when it was read. Returns whether it
// was genuine.
bool dg_receive(dg* d, const void* address, size_t addressSize, const uint8_t* datagram, size_t n, uint64_t nowNs);
void dg_receive_tcp(dg* d, uint32_t stream, uint32_t number, uint32_t barrier, const uint8_t* message, size_t n);

// Sends what may be sent now. Returns when to call it again at the latest.
uint64_t dg_poll(dg* d, uint64_t nowNs);

void dg_get_stats(dg* d, dg_stats* stats);
