// rdptest: a headless RDP client for testing macrdp.
//
// Connects with the FreeRDP client library, decodes everything into memory,
// counts the screen updates for a while and can save the last picture.
// Based on FreeRDP's sample client (client/Sample, Apache License 2.0).
//
// Usage: rdptest [--seconds N] [--min-frames N] [--screenshot FILE.bmp]
//                [--move-mouse] <FreeRDP options, e.g. /v:host /u:user /p:pass>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <freerdp/channels/channels.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/freerdp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/input.h>
#include <winpr/synch.h>

typedef struct
{
	rdpClientContext common;
	unsigned long paints;
	unsigned long resizes;
	double firstPaint; // seconds since start, or 0
} testContext;

static double now_s(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static double g_start;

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
	if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_MACINTOSH))
		return FALSE;
	if (PubSub_SubscribeChannelConnected(instance->context->pubSub,
	                                     freerdp_client_OnChannelConnectedEventHandler) < 0)
		return FALSE;
	if (PubSub_SubscribeChannelDisconnected(instance->context->pubSub,
	                                        freerdp_client_OnChannelDisconnectedEventHandler) < 0)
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
		else if (strcmp(argv[i], "--move-mouse") == 0)
			moveMouse = 1;
		else
			rest[nrest++] = argv[i];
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
	if (screenshot && gdi)
	{
		if (save_bmp(gdi, screenshot))
			fprintf(stderr, "rdptest: saved %s\n", screenshot);
	}
	rc = (tc->paints >= minFrames && variety > 1) ? 0 : 1;
	freerdp_disconnect(instance);

done:
	freerdp_client_stop(context);
	freerdp_client_context_free(context);
	free(rest);
	return rc;
}
