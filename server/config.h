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
	bool virtualDisplay;   // a virtual display of the client's size, mirrored
	const char* samFile;   // with NLA: user names and NT hashes the client may sign in with, else NULL
	// Settings for picture quality and speed (see settings.h), changeable
	// in the app's menu and with --set.
	int retina;         // macOS draws the virtual display at twice the pixels (HiDPI)
	int pictureSize;    // mrdp_picture_size
	int captureMethod;  // mrdp_capture_method
	int captureDetail;  // ScreenCaptureKit: 0 best (Retina pixels), 1 nominal
	int captureQueue;   // ScreenCaptureKit's queue depth
	int codec;          // mrdp_codec
	int stillPicture;   // mrdp_still: what a still screen gets
	int stillDelayMs;   // how long the screen must be still first
	int motionDetail;   // mrdp_motion: RemoteFX detail while the screen moves
	int maxUnsent;      // frames being encoded or waiting for the connection
	int transport;      // mrdp_transport
	int appsDisplay;    // remote apps' windows go on a virtual display of their own
	int appsPointer;    // remote apps are worked with this Mac's own pointer
	int viewerUDP;      // macrdp Viewer gets its pictures by UDP where that works
	bool ask;           // macrdp Viewer can ask the person at this Mac to let it in (ask.h)
} mrdp_config;

typedef enum
{
	MRDP_SIZE_AUTO = 0,   // the client's size; twice that for phones and tablets
	MRDP_SIZE_CLIENT = 1, // the client's size
	MRDP_SIZE_DOUBLE = 2, // twice the client's size
} mrdp_picture_size;

typedef enum
{
	MRDP_TRANSPORT_TCP = 0, // TCP only
	MRDP_TRANSPORT_UDP = 1, // offer RDP over UDP (MS-RDPEUDP), fall back to TCP
} mrdp_transport;

typedef enum
{
	MRDP_CAPTURE_SCK = 0,
	MRDP_CAPTURE_CGDISPLAYSTREAM = 1,
} mrdp_capture_method;

typedef enum
{
	MRDP_CODEC_AUTO = 0,     // H.264 where the client takes it, else RemoteFX Progressive
	MRDP_CODEC_H264 = 1,     // AVC420
	MRDP_CODEC_AVC444 = 2,   // AVC444v2
	MRDP_CODEC_PROGRESSIVE = 3, // RemoteFX Progressive
	MRDP_CODEC_REMOTEFX = 4, // RemoteFX (CAVIDEO)
} mrdp_codec;

typedef enum
{
	MRDP_STILL_LOSSLESS = 0, // the exact pixels (Planar)
	MRDP_STILL_FINE = 1,     // RemoteFX at full detail
	MRDP_STILL_NONE = 2,
} mrdp_still;

typedef enum
{
	MRDP_MOTION_AUTO = 0,     // standard detail for large changes
	MRDP_MOTION_FULL = 1,
	MRDP_MOTION_STANDARD = 2,
} mrdp_motion;
