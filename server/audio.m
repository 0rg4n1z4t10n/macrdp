// macrdp: sound. See audio.h.

#import "audio.h"

#include <os/lock.h>

#include <freerdp/codec/audio.h>
#include <freerdp/codec/dsp.h>
#include <freerdp/server/rdpsnd.h>
#include <winpr/synch.h>

#include "log.h"

#define MRDP_AUDIO_BLOCK_MS 20
#define MRDP_AUDIO_BLOCK_FRAMES (MRDP_AUDIO_RATE * MRDP_AUDIO_BLOCK_MS / 1000)
#define MRDP_AUDIO_KEEP_FRAMES (MRDP_AUDIO_RATE / 5) // 200 ms
#define MRDP_AUDIO_RING_FRAMES (MRDP_AUDIO_RATE / 2)
#define MRDP_AUDIO_FRAME_BYTES (MRDP_AUDIO_CHANNELS * 2)

// What the samples handed to rdpsnd are: 16-bit PCM. rdpsnd keeps a pointer
// to it, so it lives as long as the process.
static AUDIO_FORMAT g_sourceFormat = { WAVE_FORMAT_PCM,
	                                   MRDP_AUDIO_CHANNELS,
	                                   MRDP_AUDIO_RATE,
	                                   MRDP_AUDIO_RATE * MRDP_AUDIO_FRAME_BYTES,
	                                   MRDP_AUDIO_FRAME_BYTES,
	                                   16,
	                                   0,
	                                   NULL };

@implementation MRDPAudio
{
	HANDLE _vcm;
	rdpContext* _context;
	HANDLE _wake;
	RdpsndServerContext* _rdpsnd;
	BOOL _open;

	// Ring of 16-bit stereo frames, under _lock.
	os_unfair_lock _lock;
	int16_t* _ring;
	size_t _head; // next frame to read
	size_t _count;
	uint64_t _dropped;
	uint64_t _blocksSent; // peer thread only
	uint64_t _pushed;     // under _lock
}

- (instancetype)initWithChannelManager:(HANDLE)vcm context:(rdpContext*)context wake:(HANDLE)wake
{
	self = [super init];
	if (!self)
		return nil;
	_vcm = vcm;
	_context = context;
	_wake = wake;
	_lock = OS_UNFAIR_LOCK_INIT;
	_ring = calloc(MRDP_AUDIO_RING_FRAMES, MRDP_AUDIO_FRAME_BYTES);
	if (!_ring)
		return nil;
	return self;
}

- (void)dealloc
{
	[self close];
	free(_ring);
}

- (BOOL)isOpen
{
	return _open;
}

- (HANDLE)eventHandle
{
	return _open ? rdpsnd_server_get_event_handle(_rdpsnd) : NULL;
}

static inline int16_t to_s16(float v)
{
	if (v >= 1.0f)
		return INT16_MAX;
	if (v <= -1.0f)
		return INT16_MIN + 1;
	return (int16_t)lrintf(v * 32767.0f);
}

- (void)pushSamples:(const float*)samples frames:(size_t)frames channels:(uint32_t)channels
{
	if (channels == 0 || frames == 0)
		return;
	os_unfair_lock_lock(&_lock);
	if (_open)
	{
		for (size_t f = 0; f < frames; f++)
		{
			const float l = samples[f * channels];
			const float r = channels > 1 ? samples[f * channels + 1] : l;
			if (_count == MRDP_AUDIO_RING_FRAMES)
			{
				_head = (_head + 1) % MRDP_AUDIO_RING_FRAMES;
				_count--;
			}
			int16_t* dst = _ring + ((_head + _count) % MRDP_AUDIO_RING_FRAMES) * MRDP_AUDIO_CHANNELS;
			dst[0] = to_s16(l);
			dst[1] = to_s16(r);
			_count++;
			_pushed++;
		}
		if (_count > MRDP_AUDIO_KEEP_FRAMES)
		{
			const size_t drop = _count - MRDP_AUDIO_KEEP_FRAMES;
			_head = (_head + drop) % MRDP_AUDIO_RING_FRAMES;
			_count -= drop;
			_dropped += drop;
		}
	}
	const BOOL ready = _count >= MRDP_AUDIO_BLOCK_FRAMES;
	os_unfair_lock_unlock(&_lock);
	if (ready)
		(void)SetEvent(_wake);
}

// Takes up to one block from the ring.
- (size_t)takeBlock:(int16_t*)block
{
	os_unfair_lock_lock(&_lock);
	size_t n = 0;
	if (_count >= MRDP_AUDIO_BLOCK_FRAMES)
	{
		n = MRDP_AUDIO_BLOCK_FRAMES;
		for (size_t i = 0; i < n; i++)
		{
			const int16_t* src = _ring + ((_head + i) % MRDP_AUDIO_RING_FRAMES) * MRDP_AUDIO_CHANNELS;
			block[i * 2] = src[0];
			block[i * 2 + 1] = src[1];
		}
		_head = (_head + n) % MRDP_AUDIO_RING_FRAMES;
		_count -= n;
	}
	os_unfair_lock_unlock(&_lock);
	return n;
}

- (void)discardQueued
{
	os_unfair_lock_lock(&_lock);
	_head = 0;
	_count = 0;
	os_unfair_lock_unlock(&_lock);
}

// Called by rdpsnd once it has the client's formats: pick the first of ours
// (Opus before PCM) that the client also has.
static void on_activated(RdpsndServerContext* context)
{
	for (size_t j = 0; j < context->num_server_formats; j++)
	{
		for (UINT16 i = 0; i < context->num_client_formats; i++)
		{
			if (audio_format_compatible(&context->server_formats[j], &context->client_formats[i]))
			{
				if (context->SelectFormat(context, i) == CHANNEL_RC_OK)
					MRDP_INFO("sound: %s, %u Hz, %u channels",
					          audio_format_get_tag_string(context->client_formats[i].wFormatTag),
					          context->client_formats[i].nSamplesPerSec,
					          context->client_formats[i].nChannels);
				return;
			}
		}
	}
	MRDP_ERR("sound: the client takes none of our audio formats");
}

- (BOOL)open
{
	if (_open)
		return YES;
	_rdpsnd = rdpsnd_server_context_new(_vcm);
	if (!_rdpsnd)
		return NO;

	static const AUDIO_FORMAT offered[] = {
		{ WAVE_FORMAT_OPUS, MRDP_AUDIO_CHANNELS, MRDP_AUDIO_RATE, 16000, 1, 16, 0, NULL },
		{ WAVE_FORMAT_PCM, MRDP_AUDIO_CHANNELS, MRDP_AUDIO_RATE,
		  MRDP_AUDIO_RATE * MRDP_AUDIO_FRAME_BYTES, MRDP_AUDIO_FRAME_BYTES, 16, 0, NULL },
	};
	// rdpsnd frees the list with free().
	AUDIO_FORMAT* formats = calloc(ARRAYSIZE(offered), sizeof(AUDIO_FORMAT));
	if (!formats)
		return NO;
	size_t n = 0;
	for (size_t i = 0; i < ARRAYSIZE(offered); i++)
	{
		if (offered[i].wFormatTag == WAVE_FORMAT_PCM || freerdp_dsp_supports_format(&offered[i], TRUE))
			formats[n++] = offered[i];
	}
	_rdpsnd->server_formats = formats;
	_rdpsnd->num_server_formats = n;
	_rdpsnd->src_format = &g_sourceFormat;
	_rdpsnd->latency = MRDP_AUDIO_BLOCK_MS;
	_rdpsnd->rdpcontext = _context;
	_rdpsnd->data = (__bridge void*)self;
	_rdpsnd->Activated = on_activated;

	// FALSE: no channel thread; messages are handled in check.
	if (_rdpsnd->Initialize(_rdpsnd, FALSE) != CHANNEL_RC_OK)
	{
		MRDP_ERR("could not open the sound channel");
		rdpsnd_server_context_free(_rdpsnd);
		_rdpsnd = NULL;
		return NO;
	}
	os_unfair_lock_lock(&_lock);
	_open = YES;
	os_unfair_lock_unlock(&_lock);
	return YES;
}

- (BOOL)check
{
	if (!_open)
		return YES;
	HANDLE event = rdpsnd_server_get_event_handle(_rdpsnd);
	if (event && WaitForSingleObject(event, 0) == WAIT_OBJECT_0)
	{
		const UINT rc = rdpsnd_server_handle_messages(_rdpsnd);
		if (rc != CHANNEL_RC_OK && rc != ERROR_NO_DATA)
		{
			MRDP_ERR("sound channel error %u", rc);
			return NO;
		}
	}

	if (_rdpsnd->selected_client_format >= _rdpsnd->num_client_formats)
	{
		// No format agreed yet: what is queued would only be late.
		[self discardQueued];
		return YES;
	}

	int16_t block[MRDP_AUDIO_BLOCK_FRAMES * MRDP_AUDIO_CHANNELS];
	size_t frames;
	while ((frames = [self takeBlock:block]) > 0)
	{
		const UINT16 timestamp = (UINT16)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ull);
		const UINT rc = _rdpsnd->SendSamples(_rdpsnd, block, frames, timestamp);
		if (rc != CHANNEL_RC_OK)
		{
			MRDP_ERR("sound: sending samples failed (%u)", rc);
			return NO;
		}
		_blocksSent++;
	}
	return YES;
}

- (void)close
{
	os_unfair_lock_lock(&_lock);
	const BOOL wasOpen = _open;
	_open = NO;
	const uint64_t pushed = _pushed;
	const uint64_t dropped = _dropped;
	os_unfair_lock_unlock(&_lock);
	if (wasOpen)
		MRDP_INFO("sound: captured %.1f s, sent %llu blocks of %d ms, dropped %.1f s",
		          (double)pushed / MRDP_AUDIO_RATE, (unsigned long long)_blocksSent,
		          MRDP_AUDIO_BLOCK_MS, (double)dropped / MRDP_AUDIO_RATE);
	if (_rdpsnd)
	{
		_rdpsnd->Stop(_rdpsnd);
		rdpsnd_server_context_free(_rdpsnd);
		_rdpsnd = NULL;
	}
}

@end
