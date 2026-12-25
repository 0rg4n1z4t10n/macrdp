// macrdp: the quality and speed settings (see settings.h).
#include "settings.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHOICES(...) (const mrdp_choice[]){ __VA_ARGS__ }, sizeof((const mrdp_choice[]){ __VA_ARGS__ }) / sizeof(mrdp_choice)

const mrdp_setting mrdp_settings[] = {
	{ "retina", "Retina (HiDPI) Virtual Display",
	  "On: macOS draws the virtual display at twice the pixels, as on a Retina screen; sharper, "
	  "but more work for the Mac. Off: drawn at 1x, as in 0.0.6.",
	  offsetof(mrdp_config, retina), 1,
	  CHOICES({ 1, "on", "On" }, { 0, "off", "Off" }) },
	{ "picture-size", "Picture Size",
	  "How many pixels the client gets. Twice the client's size is the sharpest on phones and "
	  "Retina screens, and the most work.",
	  offsetof(mrdp_config, pictureSize), MRDP_SIZE_AUTO,
	  CHOICES({ MRDP_SIZE_AUTO, "auto", "Automatic (twice for small phone windows)" },
	          { MRDP_SIZE_CLIENT, "client", "The Client's Size" },
	          { MRDP_SIZE_DOUBLE, "double", "Twice the Client's Size" }) },
	{ "capture", "Screen Capture",
	  "How macrdp reads the screen. CGDisplayStream is the older API (no sound with it).",
	  offsetof(mrdp_config, captureMethod), MRDP_CAPTURE_SCK,
	  CHOICES({ MRDP_CAPTURE_SCK, "screencapturekit", "ScreenCaptureKit" },
	          { MRDP_CAPTURE_CGDISPLAYSTREAM, "cgdisplaystream", "CGDisplayStream" }) },
	{ "capture-detail", "Capture Detail (ScreenCaptureKit)",
	  "Best reads a Retina screen at its full pixels before scaling; Nominal reads it at its "
	  "size in points, which is less work.",
	  offsetof(mrdp_config, captureDetail), 0,
	  CHOICES({ 0, "best", "Best" }, { 1, "nominal", "Nominal" }) },
	{ "capture-queue", "Capture Buffers (ScreenCaptureKit)",
	  "Pictures ScreenCaptureKit can have ready at once.",
	  offsetof(mrdp_config, captureQueue), 6,
	  CHOICES({ 3, "3", "3" }, { 4, "4", "4" }, { 6, "6", "6" }, { 8, "8", "8" }) },
	{ "codec", "Codec",
	  "Automatic sends H.264 to clients that take it and RemoteFX Progressive to the others "
	  "(Windows App on iPhone). A client that can't take the one chosen gets the automatic one.",
	  offsetof(mrdp_config, codec), MRDP_CODEC_AUTO,
	  CHOICES({ MRDP_CODEC_AUTO, "auto", "Automatic" }, { MRDP_CODEC_H264, "h264", "H.264" },
	          { MRDP_CODEC_AVC444, "h264-444", "H.264 Full Colour (AVC444)" },
	          { MRDP_CODEC_PROGRESSIVE, "rfx-progressive", "RemoteFX Progressive" }) },
	// Classic RemoteFX (MRDP_CODEC_REMOTEFX) is not offered: Windows App on
	// iPhone can't decode it and disconnects (error 0x200d).
	{ "still", "Once the Screen Is Still",
	  "Lossless sends the exact pixels of what changed once the screen stops moving. Full "
	  "detail RemoteFX is near lossless and smaller (RemoteFX only).",
	  offsetof(mrdp_config, stillPicture), MRDP_STILL_LOSSLESS,
	  CHOICES({ MRDP_STILL_LOSSLESS, "lossless", "Send It Lossless" },
	          { MRDP_STILL_FINE, "full", "Send It at Full Detail (RemoteFX)" },
	          { MRDP_STILL_NONE, "nothing", "Send Nothing More" }) },
	{ "still-delay", "Still For",
	  "How long the screen must stay still before the picture is improved.",
	  offsetof(mrdp_config, stillDelayMs), 300,
	  CHOICES({ 100, "100", "0.1 s" }, { 300, "300", "0.3 s" }, { 1000, "1000", "1 s" }) },
	{ "motion-detail", "RemoteFX Detail While Moving",
	  "Standard detail is about half the size and quicker to encode and decode; full detail is "
	  "sharper.",
	  offsetof(mrdp_config, motionDetail), MRDP_MOTION_AUTO,
	  CHOICES({ MRDP_MOTION_AUTO, "auto", "Standard for Large Changes" },
	          { MRDP_MOTION_FULL, "full", "Always Full" },
	          { MRDP_MOTION_STANDARD, "standard", "Always Standard" }) },
	{ "fps", "Frame Rate", "The most pictures per second captured and sent.",
	  offsetof(mrdp_config, fps), 60,
	  CHOICES({ 30, "30", "30 fps" }, { 60, "60", "60 fps" }, { 120, "120", "120 fps" }) },
	{ "queued", "Frames Being Encoded at Once",
	  "Fewer: less delay; more: smoother on a slow link or encoder.",
	  offsetof(mrdp_config, maxUnsent), 2,
	  CHOICES({ 1, "1", "1" }, { 2, "2", "2" }, { 3, "3", "3" }, { 4, "4", "4" }) },
	{ "ahead", "Frames Ahead of the Client",
	  "Frames sent before the client says it has shown them. Don't Wait ignores the client's "
	  "acknowledgements.",
	  offsetof(mrdp_config, maxInflight), 2,
	  CHOICES({ 1, "1", "1" }, { 2, "2", "2" }, { 4, "4", "4" }, { 8, "8", "8" },
	          { 0, "nowait", "Don't Wait" }) },
	{ "bitrate", "H.264 Bit Rate", "Automatic is about 0.12 bits per pixel per frame.",
	  offsetof(mrdp_config, bitrateKbps), 0,
	  CHOICES({ 0, "auto", "Automatic" }, { 10000, "10000", "10 Mbit/s" },
	          { 20000, "20000", "20 Mbit/s" }, { 50000, "50000", "50 Mbit/s" },
	          { 100000, "100000", "100 Mbit/s" }) },
	{ "transport", "Network Transport (Experimental)",
	  "UDP carries the picture over RDP's own UDP transport, as Windows' RDP server does on a "
	  "local network, when the client offers it; it stays on TCP if UDP fails to start.",
	  offsetof(mrdp_config, transport), MRDP_TRANSPORT_TCP,
	  CHOICES({ MRDP_TRANSPORT_TCP, "tcp", "TCP Only" },
	          { MRDP_TRANSPORT_UDP, "udp", "UDP When the Client Offers It" }) },
	// In a menu of its own (app.m). The values are modes.h's.
	{ "others-may", "People Who Connect May",
	  "What macrdp Viewer, Windows App and other clients may do here, whatever they ask for. "
	  "Applies at once, to those connected too.",
	  offsetof(mrdp_config, othersMay), 3,
	  CHOICES({ 3, "control", "Control This Mac" }, { 2, "guide", "Point Things Out" },
	          { 1, "watch", "Only Watch" }) },
	{ "apps-screen", "Screen for Apps Opened from macrdp Viewer",
	  "Where an app's windows go while macrdp Viewer shows them as its own. A screen of their own "
	  "has the size and sharpness of the viewer's; it is added beside the Mac's while connected.",
	  offsetof(mrdp_config, appsDisplay), 0,
	  CHOICES({ 1, "own", "A Screen of Their Own" }, { 0, "mac", "The Mac's Screen" }) },
	{ "apps-input", "Mouse and Keyboard for Apps Opened from macrdp Viewer",
	  "Straight to the App leaves this Mac's pointer, its front app and the order of its windows "
	  "alone. With This Mac's Pointer is for apps that ignore that.",
	  offsetof(mrdp_config, appsPointer), 0,
	  CHOICES({ 0, "app", "Straight to the App" }, { 1, "pointer", "With This Mac's Pointer" }) },
	{ "viewer-transport", "macrdp Viewer's Network",
	  "By UDP, a lost packet no longer holds up everything behind it. Where UDP does not get "
	  "through, macrdp Viewer uses TCP by itself.",
	  offsetof(mrdp_config, viewerUDP), 1,
	  CHOICES({ 1, "udp", "UDP Where It Works" }, { 0, "tcp", "TCP Only" }) },
};

const int mrdp_settings_count = (int)(sizeof(mrdp_settings) / sizeof(mrdp_settings[0]));

int *mrdp_setting_field(mrdp_config *config, const mrdp_setting *setting)
{
	return (int *)((char *)config + setting->offset);
}

const mrdp_choice *mrdp_setting_choice(const mrdp_setting *setting, int value)
{
	for (int i = 0; i < setting->count; i++)
		if (setting->choices[i].value == value)
			return &setting->choices[i];
	return NULL;
}

bool mrdp_setting_valid(const mrdp_setting *setting, int value)
{
	return mrdp_setting_choice(setting, value) != NULL;
}

void mrdp_settings_defaults(mrdp_config *config)
{
	for (int i = 0; i < mrdp_settings_count; i++)
		*mrdp_setting_field(config, &mrdp_settings[i]) = mrdp_settings[i].defaultValue;
}

bool mrdp_settings_parse(mrdp_config *config, const char *assignment)
{
	const char *eq = strchr(assignment, '=');
	if (!eq)
		return false;
	const size_t keyLen = (size_t)(eq - assignment);
	const char *value = eq + 1;
	for (int i = 0; i < mrdp_settings_count; i++)
	{
		const mrdp_setting *s = &mrdp_settings[i];
		if (strlen(s->key) != keyLen || strncmp(s->key, assignment, keyLen) != 0)
			continue;
		for (int c = 0; c < s->count; c++)
		{
			if (strcmp(s->choices[c].name, value) == 0)
			{
				*mrdp_setting_field(config, s) = s->choices[c].value;
				return true;
			}
		}
		return false;
	}
	return false;
}

void mrdp_settings_describe(const mrdp_config *config, char *buf, size_t size)
{
	size_t used = 0;
	buf[0] = '\0';
	for (int i = 0; i < mrdp_settings_count && used < size; i++)
	{
		const mrdp_setting *s = &mrdp_settings[i];
		const int value = *mrdp_setting_field((mrdp_config *)config, s);
		const mrdp_choice *c = mrdp_setting_choice(s, value);
		int n;
		if (c)
			n = snprintf(buf + used, size - used, "%s%s=%s", i ? " " : "", s->key, c->name);
		else
			n = snprintf(buf + used, size - used, "%s%s=%d", i ? " " : "", s->key, value);
		if (n < 0)
			break;
		used += (size_t)n;
	}
}

void mrdp_settings_usage(void)
{
	fprintf(stderr, "Settings for --set KEY=VALUE (the first value is the default):\n");
	for (int i = 0; i < mrdp_settings_count; i++)
	{
		const mrdp_setting *s = &mrdp_settings[i];
		fprintf(stderr, "  %-15s", s->key);
		const mrdp_choice *def = mrdp_setting_choice(s, s->defaultValue);
		if (def)
			fprintf(stderr, " %s", def->name);
		for (int c = 0; c < s->count; c++)
			if (&s->choices[c] != def)
				fprintf(stderr, " %s", s->choices[c].name);
		fprintf(stderr, "\n");
	}
}
