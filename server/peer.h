// macrdp: one RDP client connection.
#pragma once

#include <freerdp/peer.h>

#include "config.h"

// Runs a client connection on the calling thread until it ends.
// Takes ownership of `client`.
void mrdp_peer_run(freerdp_peer* client, const mrdp_config* config);
