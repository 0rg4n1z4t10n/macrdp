// macrdp: server configuration.
#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>

#include "auth.h"

typedef struct
{
	const char* certFile;
	const char* keyFile;
	mrdp_auth_mode auth;
	CGDirectDisplayID display;
	int fps;         // capture and encode rate
	int maxWidth;    // scale wider displays down to this width, 0 for native
	int bitrateKbps; // 0 picks one from the resolution
	int desktopWidth; // the RDP desktop size, which is the capture size
	int desktopHeight;
	int maxInflight; // frames sent but not yet acknowledged by the client
	const char* statsFile; // append per-frame timings here (for tests), or NULL
	const char* dumpFrameFile; // write the last BGRA picture here as a session ends (tests)
	bool noClipboard;      // do not share the clipboard
	bool noAudio;          // do not send the Mac's sound
	bool avc444;           // full colour detail (AVC444v2) when the client can
	bool virtualDisplay;   // a virtual display of the client's size, mirrored
	const char* samFile;   // with NLA: user names and NT hashes the client may sign in with, else NULL
} mrdp_config;
