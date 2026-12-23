// macrdp: the server side of the macrdp viewer's own protocol.
//
// The macrdp viewer (iPhone, iPad, Mac) is a client written for this server
// alone: HEVC from VideoToolbox's low-latency encoder (full colour, 4:4:4,
// where the Mac's encoder and the viewer's decoder take it), over TLS on TCP,
// with the Mac's own key codes and pixel scrolling for input. The protocol
// is in docs/viewer-protocol.md.
#pragma once

#include <stdbool.h>

#include "config.h"

#define MRDP_VIEWER_PORT 3399

// Starts accepting viewers on their own thread, and announces the Mac over
// Bonjour (_macrdp._tcp). config is the server's own: each connection copies
// it when it starts. False when the port could not be opened.
bool mrdp_viewer_listen(const mrdp_config* config, const char* address, long port);

// What the viewer sessions are doing, for the menu: how many are connected.
int mrdp_viewer_sessions(void);
