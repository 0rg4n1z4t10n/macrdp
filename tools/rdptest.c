// rdptest: a headless RDP client for testing macrdp.
//
// Connects with the FreeRDP client library, decodes everything into memory,
// counts the screen updates for a while and can save the last picture.
// Based on FreeRDP's sample client (client/Sample, Apache License 2.0).
//
// Usage: rdptest [--seconds N] [--min-frames N] [--screenshot FILE.bmp] [--resize WxH[@scale]]
//                [--move-mouse] [--latency FILE] [--as-ios]
//                [--acks windows-app] [--steady-updates FROM TO]
//                <FreeRDP options, e.g. /v:host /u:user /p:pass>
//
// --as-ios offers the graphics capabilities Windows App 11.3 on iPhone offers
// (no H.264) and fails if the server sends a codec that app cannot decode.
//
// --acks windows-app acknowledges frames the way Windows App on iPhone was
// seen to: it suspends acknowledgements at the first frame, acknowledges
// every frame again from 4 s, suspends them again at 8 s and acknowledges
// again from 10 s (all counted from the first frame). macrdp 0.0.6 froze
// when acknowledgements came back.
//
// --steady-updates FROM TO fails unless graphics frames keep arriving from
// FROM to TO seconds after the first one: no gap of more than a second. The
// screen must keep changing meanwhile (an animation runs on the server).

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <freerdp/channels/channels.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/constants.h>
#include <freerdp/client/disp.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/freerdp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/input.h>
#include <freerdp/pointer.h>
#include <winpr/string.h>
#include <winpr/synch.h>
#include <winpr/user.h>

#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

#include "latency_shm.h"

#define MAX_SAMPLES 100000

typedef struct
{
	rdpClientContext common;
	unsigned long paints;
	unsigned long resizes;
	double firstPaint; // seconds since start, or 0
} testContext;

static const mrdp_lat_shm* g_lat;
static double g_latency[MAX_SAMPLES];
static size_t g_nlatency;
static int g_lastLevel = -1;
static unsigned long g_unreadable;

// Reads the animated square's colour and, when it changed, records how long
// ago the server drew it.
static void sample_latency(rdpGdi* gdi)
{
	if (!g_lat || g_lat->magic != MRDP_LAT_MAGIC || !g_lat->displayWidth)
		return;
	const size_t x = (size_t)g_lat->px * (size_t)gdi->width / g_lat->displayWidth;
	const size_t y = (size_t)g_lat->py * (size_t)gdi->height / g_lat->displayHeight;
	if (x >= (size_t)gdi->width || y >= (size_t)gdi->height)
		return;
	const BYTE* p = gdi->primary_buffer + y * gdi->stride + x * 4; // BGRA
	const int level = mrdp_lat_level(p[1]);
	if (level < 0)
	{
		g_unreadable++;
		return;
	}
	if (level == g_lastLevel)
		return;
	g_lastLevel = level;
	const uint64_t drawn = g_lat->commitNs[level];
	const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	if (drawn && now > drawn && now - drawn < 2000000000ull && g_nlatency < MAX_SAMPLES)
		g_latency[g_nlatency++] = (double)(now - drawn) / 1e6;
}

// How much of the one-pixel red/blue stripes survived: the average |R - B|
// over the stripes' inner part, 255 when sharp, near 0 when blended to purple.
// Returns -1 when there are no stripes to look at.
static double stripes_detail(rdpGdi* gdi)
{
	if (!g_lat || g_lat->magic != MRDP_LAT_MAGIC || !g_lat->stripesSize ||
	    (size_t)gdi->width != g_lat->displayWidth || (size_t)gdi->height != g_lat->displayHeight)
		return -1;
	const size_t margin = 8;
	if (g_lat->stripesSize <= 2 * margin)
		return -1;
	double sum = 0;
	size_t n = 0;
	for (size_t y = g_lat->stripesY + margin; y < g_lat->stripesY + g_lat->stripesSize - margin; y++)
		for (size_t x = g_lat->stripesX + margin; x < g_lat->stripesX + g_lat->stripesSize - margin;
		     x++)
		{
			if (x >= (size_t)gdi->width || y >= (size_t)gdi->height)
				continue;
			const BYTE* p = gdi->primary_buffer + y * gdi->stride + x * 4; // BGRA
			sum += abs((int)p[2] - (int)p[0]);
			n++;
		}
	return n ? sum / (double)n : -1;
}

static int cmp_double(const void* a, const void* b)
{
	const double x = *(const double*)a, y = *(const double*)b;
	return (x > y) - (x < y);
}

static double now_s(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static double g_start;

// Pointer updates seen, to check that the server sends the pointer.
static unsigned long g_pointerNew, g_pointerCached, g_pointerPosition;
static unsigned g_pointerW, g_pointerH, g_pointerBpp, g_pointerOpaque;
static pPointerNew g_origPointerNew;
static pPointerCached g_origPointerCached;
static pPointerPosition g_origPointerPosition;

// Clipboard: offers g_clipSend to the server and records text it offers.
static const char* g_clipSend;
static char g_clipReceived[256];
static unsigned long g_clipServerRequests;
// --clip-reannounce: announce our text again every second, as Windows App on
// iPhone does whenever it comes to the front, until the server first fetches
// it (so later steps of a test are not raced by new announcements).
static BOOL g_clipReannounce;
static CliprdrClientContext* g_clip;
static unsigned long g_clipAnnounced;

static UINT clip_send_list(CliprdrClientContext* clip)
{
	g_clipAnnounced++;
	CLIPRDR_FORMAT format = { .formatId = CF_UNICODETEXT, .formatName = NULL };
	CLIPRDR_FORMAT_LIST list = { 0 };
	list.common.msgType = CB_FORMAT_LIST;
	list.numFormats = g_clipSend ? 1 : 0;
	list.formats = g_clipSend ? &format : NULL;
	return clip->ClientFormatList(clip, &list);
}

static UINT clip_monitor_ready(CliprdrClientContext* clip, const CLIPRDR_MONITOR_READY* ready)
{
	CLIPRDR_GENERAL_CAPABILITY_SET general = { 0 };
	general.capabilitySetType = CB_CAPSTYPE_GENERAL;
	general.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
	general.version = CB_CAPS_VERSION_2;
	general.generalFlags = CB_USE_LONG_FORMAT_NAMES;
	CLIPRDR_CAPABILITIES caps = { 0 };
	caps.common.msgType = CB_CLIP_CAPS;
	caps.cCapabilitiesSets = 1;
	caps.capabilitySets = (CLIPRDR_CAPABILITY_SET*)&general;
	UINT rc = clip->ClientCapabilities(clip, &caps);
	if (rc != CHANNEL_RC_OK)
		return rc;
	return clip_send_list(clip);
}

static UINT clip_server_caps(CliprdrClientContext* clip, const CLIPRDR_CAPABILITIES* caps)
{
	return CHANNEL_RC_OK;
}

static UINT clip_server_format_list(CliprdrClientContext* clip, const CLIPRDR_FORMAT_LIST* list)
{
	CLIPRDR_FORMAT_LIST_RESPONSE response = { 0 };
	response.common.msgType = CB_FORMAT_LIST_RESPONSE;
	response.common.msgFlags = CB_RESPONSE_OK;
	UINT rc = clip->ClientFormatListResponse(clip, &response);
	if (rc != CHANNEL_RC_OK)
		return rc;
	for (UINT32 i = 0; i < list->numFormats; i++)
	{
		if (list->formats[i].formatId == CF_UNICODETEXT)
		{
			CLIPRDR_FORMAT_DATA_REQUEST request = { 0 };
			request.common.msgType = CB_FORMAT_DATA_REQUEST;
			request.requestedFormatId = CF_UNICODETEXT;
			return clip->ClientFormatDataRequest(clip, &request);
		}
	}
	return CHANNEL_RC_OK;
}

static UINT clip_server_format_list_response(CliprdrClientContext* clip,
                                             const CLIPRDR_FORMAT_LIST_RESPONSE* response)
{
	return CHANNEL_RC_OK;
}

static UINT clip_server_data_response(CliprdrClientContext* clip,
                                      const CLIPRDR_FORMAT_DATA_RESPONSE* response)
{
	if ((response->common.msgFlags & CB_RESPONSE_FAIL) || !response->requestedFormatData)
		return CHANNEL_RC_OK;
	char* text = ConvertWCharNToUtf8Alloc((const WCHAR*)response->requestedFormatData,
	                                      response->common.dataLen / sizeof(WCHAR), NULL);
	if (text)
	{
		strncpy(g_clipReceived, text, sizeof(g_clipReceived) - 1);
		free(text);
		fprintf(stderr, "rdptest: clipboard from server: '%s'\n", g_clipReceived);
	}
	return CHANNEL_RC_OK;
}

static UINT clip_server_data_request(CliprdrClientContext* clip,
                                     const CLIPRDR_FORMAT_DATA_REQUEST* request)
{
	g_clipServerRequests++;
	CLIPRDR_FORMAT_DATA_RESPONSE response = { 0 };
	response.common.msgType = CB_FORMAT_DATA_RESPONSE;
	size_t len = 0;
	WCHAR* data = NULL;
	if (g_clipSend && request->requestedFormatId == CF_UNICODETEXT)
		data = ConvertUtf8ToWCharAlloc(g_clipSend, &len);
	if (data)
	{
		response.common.msgFlags = CB_RESPONSE_OK;
		response.common.dataLen = (UINT32)((len + 1) * sizeof(WCHAR));
		response.requestedFormatData = (const BYTE*)data;
	}
	else
		response.common.msgFlags = CB_RESPONSE_FAIL;
	UINT rc = clip->ClientFormatDataResponse(clip, &response);
	free(data);
	return rc;
}

// Display control: ask the server for another desktop size, as a client
// does when its window is resized.
static DispClientContext* g_disp;
static UINT32 g_resizeW, g_resizeH, g_resizeScale = 100;
// The desktop size the resize should bring (the server may send a phone
// twice the pixels it asks for); by default the size asked for. With
// --resize-expect shape, any new size of the asked-for shape (portrait or
// landscape) will do.
static UINT32 g_expectW, g_expectH;
static BOOL g_expectShape;
static int g_firstW, g_firstH; // the desktop before the resize
static double g_resizeAt = 4;
static double g_resizeSent;  // seconds since start, or 0
static double g_resizeShown; // seconds since start, or 0
static unsigned long g_paintsAfterResize;

static BOOL send_resize(void)
{
	DISPLAY_CONTROL_MONITOR_LAYOUT m = { 0 };
	m.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
	m.Width = g_resizeW;
	m.Height = g_resizeH;
	m.PhysicalWidth = g_resizeW * 254 / 960; // about 96 dpi, in mm
	m.PhysicalHeight = g_resizeH * 254 / 960;
	m.Orientation = g_resizeH > g_resizeW ? ORIENTATION_PORTRAIT : ORIENTATION_LANDSCAPE;
	m.DesktopScaleFactor = g_resizeScale;
	m.DeviceScaleFactor = g_resizeScale >= 150 ? 180 : 100;
	return g_disp->SendMonitorLayout(g_disp, 1, &m) == CHANNEL_RC_OK;
}

// --as-ios: Windows App 11.3.6 on iOS 27 offers these graphics capability
// sets (from its own log), and its build has decoders for these codecs only:
// it has no RemoteFX (CAVIDEO) decoder, and its capabilities turn H.264 off.
static BOOL g_asIOS;
static unsigned long g_badCodec;
static UINT16 g_badCodecId;
static UINT16 g_lastCodecId = 0xFFFF;
static pcRdpgfxCapsAdvertise g_origCapsAdvertise;
static pcRdpgfxSurfaceCommand g_origSurfaceCommand;

static const RDPGFX_CAPSET k_iosCaps[] = {
	{ .version = 0x00080004, .length = 4, .flags = 0x02 },
	{ .version = 0x00080105, .length = 4, .flags = 0x02 },
	{ .version = 0x000a0002, .length = 4, .flags = 0x22 },
	{ .version = 0x000a0200, .length = 4, .flags = 0x22 },
	{ .version = 0x000a0301, .length = 4, .flags = 0x20 },
	{ .version = 0x000a0400, .length = 4, .flags = 0x22 },
	{ .version = 0x000b0101, .length = 4, .flags = 0x1a2 },
	{ .version = 0x000b0300, .length = 4, .flags = 0x1a2 },
};

static BOOL ios_decodes(UINT16 codecId)
{
	switch (codecId)
	{
		case RDPGFX_CODECID_UNCOMPRESSED:
		case RDPGFX_CODECID_CLEARCODEC:
		case RDPGFX_CODECID_PLANAR:
		case RDPGFX_CODECID_CAPROGRESSIVE:
		case RDPGFX_CODECID_ALPHA:
			return TRUE;
		default:
			return FALSE;
	}
}

static UINT ios_caps_advertise(RdpgfxClientContext* context, const RDPGFX_CAPS_ADVERTISE_PDU* pdu)
{
	(void)pdu;
	RDPGFX_CAPSET caps[ARRAYSIZE(k_iosCaps)];
	memcpy(caps, k_iosCaps, sizeof(caps));
	const RDPGFX_CAPS_ADVERTISE_PDU ios = { .capsSetCount = ARRAYSIZE(caps), .capsSets = caps };
	fprintf(stderr, "rdptest: offering Windows App on iPhone's %zu graphics capability sets\n",
	        ARRAYSIZE(caps));
	return g_origCapsAdvertise(context, &ios);
}

// Windows App (Microsoft's decoder) keeps the frame index of the progressive
// stream and does not apply a frame whose index is not above the last one it
// saw; FreeRDP's decoder ignores the index. As the iPhone, rdptest drops such
// frames too, so a server that numbers them wrongly leaves old tiles on screen.
static unsigned long g_progressiveFrames;
static unsigned long g_progressiveIgnored;
static BOOL g_progressiveSeen;
static UINT32 g_progressiveLastIndex;

static BOOL progressive_frame_is_new(const RDPGFX_SURFACE_COMMAND* cmd)
{
	const BYTE* p = cmd->data;
	size_t left = cmd->length;
	while (left >= 6)
	{
		const UINT16 type = (UINT16)(p[0] | (p[1] << 8));
		const UINT32 len = (UINT32)p[2] | ((UINT32)p[3] << 8) | ((UINT32)p[4] << 16) |
		                   ((UINT32)p[5] << 24);
		if (len < 6 || len > left)
			break;
		if (type == 0xCCC1 && len >= 12) // FRAME_BEGIN: frameIndex follows the header
		{
			const UINT32 index = (UINT32)p[6] | ((UINT32)p[7] << 8) | ((UINT32)p[8] << 16) |
			                     ((UINT32)p[9] << 24);
			g_progressiveFrames++;
			if (g_progressiveSeen && index <= g_progressiveLastIndex)
			{
				if (g_progressiveIgnored++ == 0)
					fprintf(stderr,
					        "rdptest: progressive frame %u after frame %u: Windows App would "
					        "not show it\n",
					        index, g_progressiveLastIndex);
				return FALSE;
			}
			g_progressiveSeen = TRUE;
			g_progressiveLastIndex = index;
			return TRUE;
		}
		p += len;
		left -= len;
	}
	return TRUE;
}

static UINT ios_surface_command(RdpgfxClientContext* context, const RDPGFX_SURFACE_COMMAND* cmd)
{
	if (cmd->codecId != g_lastCodecId)
	{
		g_lastCodecId = cmd->codecId;
		fprintf(stderr, "rdptest: server sends graphics codec 0x%04x\n", cmd->codecId);
	}
	if (g_asIOS && !ios_decodes(cmd->codecId))
	{
		if (g_badCodec++ == 0)
			fprintf(stderr,
			        "rdptest: ERROR: the server sent codec 0x%04x, which Windows App on iPhone "
			        "cannot decode (it disconnects with error 0x200d)\n",
			        cmd->codecId);
		g_badCodecId = cmd->codecId;
	}
	if (cmd->codecId == RDPGFX_CODECID_CAPROGRESSIVE && !progressive_frame_is_new(cmd))
		return CHANNEL_RC_OK; // what Windows App does: the frame is not applied
	return g_origSurfaceCommand ? g_origSurfaceCommand(context, cmd) : CHANNEL_RC_OK;
}

// Frames as they arrive, for --steady-updates: one count per 100 ms.
#define FRAME_SLOTS 6000
static unsigned g_frameSlots[FRAME_SLOTS];
static unsigned long g_endFrames;
static double g_firstFrameAt; // when the first graphics frame came
static BOOL g_acksLikeWindowsApp;
static int g_ackPhase; // 0 suspended at start, 1 acking, 2 suspended again, 3 acking
static unsigned long g_acksSent;
static pcRdpgfxEndFrame g_origEndFrame;

// Sends a frame acknowledgement on the graphics channel (MS-RDPEGFX
// 2.2.2.13), past the library, which then sends none of its own.
static void send_frame_ack(RdpgfxClientContext* gfx, UINT32 queueDepth, UINT32 frameId)
{
	GENERIC_DYNVC_PLUGIN* plugin = (GENERIC_DYNVC_PLUGIN*)gfx->handle;
	if (!plugin || !plugin->listener_callback || !plugin->listener_callback->channel_callback)
		return;
	IWTSVirtualChannel* channel = plugin->listener_callback->channel_callback->channel;
	if (!channel)
		return;
	BYTE pdu[20];
	const UINT32 fields[3] = { queueDepth, frameId, (UINT32)g_endFrames };
	pdu[0] = (BYTE)RDPGFX_CMDID_FRAMEACKNOWLEDGE;
	pdu[1] = 0;
	pdu[2] = 0; // flags
	pdu[3] = 0;
	pdu[4] = sizeof(pdu);
	pdu[5] = pdu[6] = pdu[7] = 0;
	for (int i = 0; i < 3; i++)
		for (int b = 0; b < 4; b++)
			pdu[8 + i * 4 + b] = (BYTE)(fields[i] >> (8 * b));
	if (channel->Write(channel, sizeof(pdu), pdu, NULL) == CHANNEL_RC_OK)
		g_acksSent++;
}

static UINT on_end_frame(RdpgfxClientContext* context, const RDPGFX_END_FRAME_PDU* pdu)
{
	const UINT rc = g_origEndFrame ? g_origEndFrame(context, pdu) : CHANNEL_RC_OK;
	g_endFrames++;
	if (!g_firstFrameAt)
		g_firstFrameAt = now_s();
	const double t = now_s() - g_firstFrameAt; // since the first frame
	const long slot = (long)(t * 10);
	if (slot >= 0 && slot < FRAME_SLOTS)
		g_frameSlots[slot]++;
	if (g_acksLikeWindowsApp)
	{
		const int phase = t < 4 ? 0 : t < 8 ? 1 : t < 10 ? 2 : 3;
		if (phase != g_ackPhase)
		{
			fprintf(stderr, "rdptest: %.1f s: %s frame acknowledgements\n", t,
			        phase % 2 ? "sending" : "suspending");
			g_ackPhase = phase;
			if (phase == 2)
				send_frame_ack(context, SUSPEND_FRAME_ACKNOWLEDGEMENT, pdu->frameId);
		}
		if (phase % 2)
			send_frame_ack(context, 0, pdu->frameId);
	}
	return rc;
}

// Checks that frames kept coming from `from` to `to` seconds: no gap over a
// second. Returns the longest gap in seconds, and where it started.
static double longest_gap(double from, double to, double* where)
{
	double longest = 0, last = from;
	*where = from;
	const long end = (long)(to * 10) < FRAME_SLOTS ? (long)(to * 10) : FRAME_SLOTS;
	for (long slot = (long)(from * 10); slot < end; slot++)
	{
		if (!g_frameSlots[slot])
			continue;
		const double t = slot / 10.0;
		if (t - last > longest)
		{
			longest = t - last;
			*where = last;
		}
		last = t;
	}
	if (to - last > longest)
	{
		longest = to - last;
		*where = last;
	}
	return longest;
}

static void on_channel_connected(void* ctx, const ChannelConnectedEventArgs* e)
{
	if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0)
	{
		g_disp = (DispClientContext*)e->pInterface;
		return;
	}
	if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0)
	{
		RdpgfxClientContext* gfx = (RdpgfxClientContext*)e->pInterface;
		if (gfx)
		{
			g_origEndFrame = gfx->EndFrame;
			gfx->EndFrame = on_end_frame;
		}
		if (g_asIOS && gfx)
		{
			// The library's own handlers are set by now (subscribed first).
			g_origCapsAdvertise = gfx->CapsAdvertise;
			gfx->CapsAdvertise = ios_caps_advertise;
		}
		if (gfx)
		{
			// Every codec the server uses is logged; as iOS, one it
			// can't decode fails the test.
			g_origSurfaceCommand = gfx->SurfaceCommand;
			gfx->SurfaceCommand = ios_surface_command;
		}
		return;
	}
	if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) != 0)
		return;
	CliprdrClientContext* clip = (CliprdrClientContext*)e->pInterface;
	g_clip = clip;
	clip->MonitorReady = clip_monitor_ready;
	clip->ServerCapabilities = clip_server_caps;
	clip->ServerFormatList = clip_server_format_list;
	clip->ServerFormatListResponse = clip_server_format_list_response;
	clip->ServerFormatDataResponse = clip_server_data_response;
	clip->ServerFormatDataRequest = clip_server_data_request;
}

static BOOL on_pointer_new(rdpContext* context, const POINTER_NEW_UPDATE* p)
{
	g_pointerNew++;
	g_pointerBpp = p->xorBpp;
	g_pointerW = p->colorPtrAttr.width;
	g_pointerH = p->colorPtrAttr.height;
	g_pointerOpaque = 0;
	if (p->xorBpp == 32 && p->colorPtrAttr.xorMaskData)
	{
		for (UINT32 i = 3; i < p->colorPtrAttr.lengthXorMask; i += 4)
			g_pointerOpaque += p->colorPtrAttr.xorMaskData[i] > 128;
	}
	return g_origPointerNew ? g_origPointerNew(context, p) : TRUE;
}

static BOOL on_pointer_cached(rdpContext* context, const POINTER_CACHED_UPDATE* p)
{
	g_pointerCached++;
	return g_origPointerCached ? g_origPointerCached(context, p) : TRUE;
}

static BOOL on_pointer_position(rdpContext* context, const POINTER_POSITION_UPDATE* p)
{
	g_pointerPosition++;
	return g_origPointerPosition ? g_origPointerPosition(context, p) : TRUE;
}

static BOOL on_begin_paint(rdpContext* context)
{
	rdpGdi* gdi = context->gdi;
	gdi->primary->hdc->hwnd->invalid->null = TRUE;
	return TRUE;
}

static BOOL on_end_paint(rdpContext* context)
{
	testContext* tc = (testContext*)context;
	rdpGdi* gdi = context->gdi;
	if (gdi->primary->hdc->hwnd->invalid->null)
		return TRUE;
	if (tc->paints == 0)
		tc->firstPaint = now_s() - g_start;
	tc->paints++;
	if (g_resizeSent == 0)
	{
		g_firstW = gdi->width;
		g_firstH = gdi->height;
	}
	const BOOL expected =
	    g_expectShape
	        ? ((gdi->height > gdi->width) == (g_resizeH > g_resizeW) &&
	           (gdi->width != g_firstW || gdi->height != g_firstH))
	        : ((UINT32)gdi->width == g_expectW && (UINT32)gdi->height == g_expectH);
	if (g_resizeSent > 0 && expected)
	{
		if (g_resizeShown == 0)
			g_resizeShown = now_s() - g_start;
		g_paintsAfterResize++;
	}
	sample_latency(gdi);
	return TRUE;
}

static BOOL on_desktop_resize(rdpContext* context)
{
	testContext* tc = (testContext*)context;
	rdpSettings* settings = context->settings;
	tc->resizes++;
	return gdi_resize(context->gdi, freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth),
	                  freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight));
}

static BOOL on_pre_connect(freerdp* instance)
{
	rdpSettings* settings = instance->context->settings;
	// Windows App on iPhone says it runs on iOS.
	if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType,
	                                 g_asIOS ? OSMAJORTYPE_IOS : OSMAJORTYPE_MACINTOSH))
		return FALSE;
	if (PubSub_SubscribeChannelConnected(instance->context->pubSub,
	                                     freerdp_client_OnChannelConnectedEventHandler) < 0)
		return FALSE;
	if (PubSub_SubscribeChannelDisconnected(instance->context->pubSub,
	                                        freerdp_client_OnChannelDisconnectedEventHandler) < 0)
		return FALSE;
	if (PubSub_SubscribeChannelConnected(instance->context->pubSub, on_channel_connected) < 0)
		return FALSE;
	return TRUE;
}

static BOOL on_post_connect(freerdp* instance)
{
	if (!gdi_init(instance, PIXEL_FORMAT_BGRA32))
		return FALSE;
	rdpUpdate* update = instance->context->update;
	update->BeginPaint = on_begin_paint;
	update->EndPaint = on_end_paint;
	update->DesktopResize = on_desktop_resize;
	g_origPointerNew = update->pointer->PointerNew;
	g_origPointerCached = update->pointer->PointerCached;
	g_origPointerPosition = update->pointer->PointerPosition;
	update->pointer->PointerNew = on_pointer_new;
	update->pointer->PointerCached = on_pointer_cached;
	update->pointer->PointerPosition = on_pointer_position;
	return TRUE;
}

static void on_post_disconnect(freerdp* instance)
{
	PubSub_UnsubscribeChannelConnected(instance->context->pubSub,
	                                   freerdp_client_OnChannelConnectedEventHandler);
	PubSub_UnsubscribeChannelDisconnected(instance->context->pubSub,
	                                      freerdp_client_OnChannelDisconnectedEventHandler);
	gdi_free(instance);
}

static BOOL client_new(freerdp* instance, rdpContext* context)
{
	(void)context;
	instance->PreConnect = on_pre_connect;
	instance->PostConnect = on_post_connect;
	instance->PostDisconnect = on_post_disconnect;
	return TRUE;
}

static void put32(FILE* f, uint32_t v)
{
	fputc(v & 0xFF, f);
	fputc((v >> 8) & 0xFF, f);
	fputc((v >> 16) & 0xFF, f);
	fputc((v >> 24) & 0xFF, f);
}

static void put16(FILE* f, uint16_t v)
{
	fputc(v & 0xFF, f);
	fputc((v >> 8) & 0xFF, f);
}

// Saves the decoded desktop as a 32-bit top-down BMP.
static BOOL save_bmp(rdpGdi* gdi, const char* path)
{
	FILE* f = fopen(path, "wb");
	if (!f)
		return FALSE;
	const uint32_t w = (uint32_t)gdi->width, h = (uint32_t)gdi->height;
	const uint32_t size = w * h * 4;
	fputc('B', f);
	fputc('M', f);
	put32(f, 54 + size);
	put32(f, 0);
	put32(f, 54);
	put32(f, 40);
	put32(f, w);
	put32(f, (uint32_t)(-(int32_t)h));
	put16(f, 1);
	put16(f, 32);
	put32(f, 0);
	put32(f, size);
	put32(f, 2835);
	put32(f, 2835);
	put32(f, 0);
	put32(f, 0);
	for (uint32_t y = 0; y < h; y++)
		fwrite(gdi->primary_buffer + (size_t)y * gdi->stride, 4, w, f);
	fclose(f);
	return TRUE;
}

// How many distinct-looking pixels the picture has, from a coarse sample: a
// black or single-colour desktop means nothing was decoded.
static unsigned colour_variety(rdpGdi* gdi)
{
	unsigned seen[64] = { 0 };
	unsigned distinct = 0;
	for (int y = 0; y < gdi->height; y += 16)
	{
		for (int x = 0; x < gdi->width; x += 16)
		{
			const BYTE* p = gdi->primary_buffer + (size_t)y * gdi->stride + (size_t)x * 4;
			const unsigned key = ((p[0] >> 6) << 4) | ((p[1] >> 6) << 2) | (p[2] >> 6);
			if (!seen[key]++)
				distinct++;
		}
	}
	return distinct;
}

int main(int argc, char* argv[])
{
	double seconds = 10;
	unsigned long minFrames = 1;
	const char* screenshot = NULL;
	int moveMouse = 0;
	const char* latencyPath = NULL;
	double steadyFrom = -1, steadyTo = -1;

	// Our options first, then everything else goes to FreeRDP.
	char** rest = calloc((size_t)argc + 1, sizeof(char*));
	int nrest = 0;
	rest[nrest++] = argv[0];
	for (int i = 1; i < argc; i++)
	{
		if (strcmp(argv[i], "--seconds") == 0 && i + 1 < argc)
			seconds = atof(argv[++i]);
		else if (strcmp(argv[i], "--min-frames") == 0 && i + 1 < argc)
			minFrames = strtoul(argv[++i], NULL, 10);
		else if (strcmp(argv[i], "--screenshot") == 0 && i + 1 < argc)
			screenshot = argv[++i];
		else if (strcmp(argv[i], "--as-ios") == 0)
			g_asIOS = TRUE;
		else if (strcmp(argv[i], "--move-mouse") == 0)
			moveMouse = 1;
		else if (strcmp(argv[i], "--latency") == 0 && i + 1 < argc)
			latencyPath = argv[++i];
		else if (strcmp(argv[i], "--clip-send") == 0 && i + 1 < argc)
			g_clipSend = argv[++i];
		else if (strcmp(argv[i], "--clip-reannounce") == 0)
			g_clipReannounce = TRUE;
		else if (strcmp(argv[i], "--resize") == 0 && i + 1 < argc)
		{
			// WxH, or WxH@scale for a scale in percent
			if (sscanf(argv[++i], "%ux%u@%u", &g_resizeW, &g_resizeH, &g_resizeScale) < 2)
			{
				fprintf(stderr, "rdptest: --resize takes WxH or WxH@scale\n");
				return 2;
			}
		}
		else if (strcmp(argv[i], "--resize-expect") == 0 && i + 1 < argc)
		{
			if (strcmp(argv[i + 1], "shape") == 0)
			{
				g_expectShape = TRUE;
				i++;
			}
			else if (sscanf(argv[++i], "%ux%u", &g_expectW, &g_expectH) != 2)
			{
				fprintf(stderr, "rdptest: --resize-expect takes WxH or shape\n");
				return 2;
			}
		}
		else if (strcmp(argv[i], "--resize-at") == 0 && i + 1 < argc)
			g_resizeAt = atof(argv[++i]);
		else if (strcmp(argv[i], "--acks") == 0 && i + 1 < argc)
		{
			if (strcmp(argv[++i], "windows-app") != 0)
			{
				fprintf(stderr, "rdptest: --acks takes windows-app\n");
				return 2;
			}
			g_acksLikeWindowsApp = TRUE;
		}
		else if (strcmp(argv[i], "--steady-updates") == 0 && i + 2 < argc)
		{
			steadyFrom = atof(argv[++i]);
			steadyTo = atof(argv[++i]);
		}
		else
			rest[nrest++] = argv[i];
	}

	if (!g_expectW && !g_expectShape)
	{
		g_expectW = g_resizeW;
		g_expectH = g_resizeH;
	}

	if (latencyPath)
	{
		const int fd = open(latencyPath, O_RDONLY);
		if (fd >= 0)
		{
			void* m = mmap(NULL, sizeof(mrdp_lat_shm), PROT_READ, MAP_SHARED, fd, 0);
			close(fd);
			if (m != MAP_FAILED)
				g_lat = m;
		}
		if (!g_lat)
			fprintf(stderr, "rdptest: cannot open %s\n", latencyPath);
	}

	RDP_CLIENT_ENTRY_POINTS entry = { 0 };
	entry.Version = RDP_CLIENT_INTERFACE_VERSION;
	entry.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
	entry.ContextSize = sizeof(testContext);
	entry.ClientNew = client_new;

	rdpContext* context = freerdp_client_context_new(&entry);
	if (!context)
		return 2;
	testContext* tc = (testContext*)context;

	const int status = freerdp_client_settings_parse_command_line(context->settings, nrest, rest, FALSE);
	if (status)
		return freerdp_client_settings_command_line_status_print(context->settings, status, nrest,
		                                                         rest);
	// The library then sends one acknowledgement, suspending them, at the
	// first frame; on_end_frame sends the rest.
	if (g_acksLikeWindowsApp &&
	    !freerdp_settings_set_bool(context->settings, FreeRDP_GfxSuspendFrameAck, TRUE))
		return 2;
	if (freerdp_client_start(context) != 0)
		return 2;

	freerdp* instance = context->instance;
	g_start = now_s();
	int rc = 1;
	if (!freerdp_connect(instance))
	{
		fprintf(stderr, "rdptest: connection failed: 0x%08x\n",
		        freerdp_get_last_error(context));
		goto done;
	}
	const double connected = now_s() - g_start;
	fprintf(stderr, "rdptest: connected in %.2f s\n", connected);

	double lastMove = 0;
	double lastAnnounce = 0;
	int step = 0;
	while (!freerdp_shall_disconnect_context(context))
	{
		const double t = now_s() - g_start;
		if (t >= seconds)
			break;

		HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
		const DWORD n = freerdp_get_event_handles(context, handles, ARRAYSIZE(handles));
		if (n == 0)
			break;
		if (WaitForMultipleObjects(n, handles, FALSE, 50) == WAIT_FAILED)
			break;
		if (!freerdp_check_event_handles(context))
		{
			fprintf(stderr, "rdptest: connection lost: 0x%08x\n",
			        freerdp_get_last_error(context));
			break;
		}

		if (g_resizeW && g_resizeSent == 0 && t >= g_resizeAt)
		{
			if (!g_disp)
			{
				// A slow connection opens the channel late; wait a while.
				if (t >= g_resizeAt + 6)
				{
					fprintf(stderr, "rdptest: the server offers no display control; cannot resize\n");
					g_resizeSent = -1;
				}
			}
			else if (send_resize())
			{
				g_resizeSent = t;
				fprintf(stderr, "rdptest: asked for %ux%u at %u%% after %.1f s\n", g_resizeW,
				        g_resizeH, g_resizeScale, t);
			}
			else
			{
				fprintf(stderr, "rdptest: sending the layout failed\n");
				g_resizeSent = -1;
			}
		}

		if (g_clipReannounce && g_clipSend && g_clip && g_clipAnnounced > 0 && g_clipServerRequests == 0 &&
		    t - lastAnnounce >= 1.0)
		{
			lastAnnounce = t;
			(void)clip_send_list(g_clip);
		}

		if (moveMouse && context->gdi && t - lastMove > 0.05)
		{
			lastMove = t;
			const int w = context->gdi->width, h = context->gdi->height;
			const UINT16 x = (UINT16)(w / 4 + (step * 7) % (w / 2));
			const UINT16 y = (UINT16)(h / 4 + (step * 5) % (h / 2));
			step++;
			freerdp_input_send_mouse_event(context->input, PTR_FLAGS_MOVE, x, y);
		}
	}

	const double elapsed = now_s() - g_start - connected;
	rdpGdi* gdi = context->gdi;
	const unsigned variety = gdi ? colour_variety(gdi) : 0;
	fprintf(stderr,
	        "rdptest: %lu screen updates in %.1f s (%.1f per second), first after %.2f s, "
	        "desktop %dx%d, %u colour groups, %lu resizes\n",
	        tc->paints, elapsed, elapsed > 0 ? (double)tc->paints / elapsed : 0.0, tc->firstPaint,
	        gdi ? gdi->width : 0, gdi ? gdi->height : 0, variety, tc->resizes);
	fprintf(stderr,
	        "rdptest: pointer: %lu shapes (last %ux%u, %u bpp, %u opaque pixels), %lu cached, "
	        "%lu moves\n",
	        g_pointerNew, g_pointerW, g_pointerH, g_pointerBpp, g_pointerOpaque, g_pointerCached,
	        g_pointerPosition);
	fprintf(stderr,
	        "rdptest: clipboard: announced our text %lu times, server fetched it %lu times, "
	        "got '%s' from it\n",
	        g_clipAnnounced, g_clipServerRequests, g_clipReceived);
	if (g_nlatency > 0)
	{
		qsort(g_latency, g_nlatency, sizeof(double), cmp_double);
		fprintf(stderr,
		        "rdptest: end-to-end latency (server draws -> client decoded): p50 %.1f ms, "
		        "p95 %.1f ms, max %.1f ms (n=%zu, unreadable %lu)\n",
		        g_latency[g_nlatency / 2], g_latency[(size_t)(g_nlatency * 0.95)],
		        g_latency[g_nlatency - 1], g_nlatency, g_unreadable);
	}
	else if (g_lat)
		fprintf(stderr, "rdptest: no latency samples (unreadable %lu)\n", g_unreadable);
	if (gdi)
	{
		const double detail = stripes_detail(gdi);
		if (detail >= 0)
			fprintf(stderr,
			        "rdptest: colour detail: red/blue pixel stripes keep %.0f of 255 "
			        "(255 sharp, 0 blended)\n",
			        detail);
	}
	if (g_resizeW)
	{
		if (g_resizeShown > 0)
			fprintf(stderr, "rdptest: resize to %ux%u: shown after %.0f ms, %lu updates at %dx%d\n",
			        g_resizeW, g_resizeH, (g_resizeShown - g_resizeSent) * 1000, g_paintsAfterResize,
			        gdi ? gdi->width : 0, gdi ? gdi->height : 0);
		else
			fprintf(stderr, "rdptest: resize to %ux%u: not shown (desktop %dx%d, expected %ux%u)\n",
			        g_resizeW, g_resizeH, gdi ? gdi->width : 0, gdi ? gdi->height : 0, g_expectW,
			        g_expectH);
	}
	if (screenshot && gdi)
	{
		if (save_bmp(gdi, screenshot))
			fprintf(stderr, "rdptest: saved %s\n", screenshot);
	}
	rc = (tc->paints >= minFrames && variety > 1) ? 0 : 1;
	if (g_asIOS)
	{
		if (g_badCodec)
		{
			fprintf(stderr, "rdptest: %lu updates used codecs Windows App on iPhone can't decode (last 0x%04x)\n",
			        g_badCodec, g_badCodecId);
			rc = 1;
		}
		if (g_progressiveFrames)
		{
			fprintf(stderr,
			        "rdptest: progressive frames: %lu, %lu not shown because their frame index "
			        "did not go up\n",
			        g_progressiveFrames, g_progressiveIgnored);
			if (g_progressiveIgnored)
				rc = 1;
		}
		if (!g_origCapsAdvertise)
		{
			fprintf(stderr, "rdptest: the graphics pipeline never opened\n");
			rc = 1;
		}
	}
	if (g_resizeW && g_paintsAfterResize < 10)
		rc = 1;
	if (g_acksLikeWindowsApp)
	{
		fprintf(stderr, "rdptest: sent %lu frame acknowledgements like Windows App\n", g_acksSent);
		if (g_ackPhase < 3 || !g_acksSent)
		{
			fprintf(stderr, "rdptest: ERROR: the session ended before acknowledgements came back\n");
			rc = 1;
		}
	}
	if (steadyTo > steadyFrom && steadyFrom >= 0)
	{
		double where = 0;
		const double gap = longest_gap(steadyFrom, steadyTo, &where);
		fprintf(stderr,
		        "rdptest: %lu graphics frames; from %.0f to %.0f s the longest wait for one was "
		        "%.1f s (from %.1f s)\n",
		        g_endFrames, steadyFrom, steadyTo, gap, where);
		if (gap > 1.0)
		{
			fprintf(stderr,
			        "rdptest: ERROR: the picture stopped updating at %.1f s while the screen kept "
			        "changing\n",
			        where);
			rc = 1;
		}
	}
	freerdp_disconnect(instance);

done:
	freerdp_client_stop(context);
	freerdp_client_context_free(context);
	free(rest);
	return rc;
}
