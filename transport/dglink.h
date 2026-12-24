// macrdp: dgram.h with sockets, threads and a clock. macrdp has one port for
// all its viewers; a viewer has one of its own for its one link.
#pragma once

#include <sys/socket.h>

#include "dgram.h"

typedef struct dgport dgport;
typedef struct dglink dglink;

typedef struct
{
	void* context;
	bool (*seal)(void* context, const uint8_t* nonce, const uint8_t* aad, size_t aadSize, const uint8_t* in, size_t n, uint8_t* out);
	bool (*open)(void* context, const uint8_t* nonce, const uint8_t* aad, size_t aadSize, const uint8_t* in, size_t n, uint8_t* out);
	// A message has come: free it with free(). One at a time and in order, but
	// on any thread. Not to call dglink_free.
	void (*deliver)(void* context, uint32_t stream, uint32_t barrier, uint8_t* message, size_t n);
	// A message to send over TCP. Not to call anything of the link's.
	void (*tcp)(void* context, uint32_t stream, uint32_t number, uint32_t barrier, const uint8_t* message, size_t n);
} dglink_callbacks;

// Listens at an address (IPv6 ones take IPv4 too). NULL if it can't.
dgport* dgport_open(const struct sockaddr* address, socklen_t size);
void dgport_close(dgport* p); // after its links

// peer: macrdp's address, for a viewer; NULL for macrdp.
dglink* dglink_new(dgport* port, uint32_t connection, const struct sockaddr* peer, socklen_t peerSize, const dglink_callbacks* callbacks);
void dglink_free(dglink* l);

void dglink_send(dglink* l, uint32_t stream, const void* message, size_t n, bool bulk);
void dglink_receive_tcp(dglink* l, uint32_t stream, uint32_t number, uint32_t barrier, const void* message, size_t n);
void dglink_stats(dglink* l, dg_stats* stats);
