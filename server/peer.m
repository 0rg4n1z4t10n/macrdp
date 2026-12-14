// macrdp: one RDP client connection.
//
// Threads:
//  - the peer thread runs the FreeRDP connection and is the only thread that
//    writes to the client;
//  - the encode queue (a serial dispatch queue) receives captured frames and
//    decides which ones get encoded;
//  - VideoToolbox returns encoded frames on its own thread; they are queued
//    and the peer thread is woken to send them.
//
// Flow control: at most `maxInflight` frames are encoded or on their way to
// the client without a frame acknowledgement. While the limit is reached only
// the newest captured frame is kept, and it is encoded as soon as an
// acknowledgement arrives. Frames are never dropped after encoding, because
// later frames reference them.

#import "peer.h"

#import <Foundation/Foundation.h>
#include <os/lock.h>
#include <math.h>
#include <time.h>
#include <stdatomic.h>

#include <freerdp/channels/cliprdr.h>
#include <freerdp/channels/rdpsnd.h>
#include <freerdp/channels/drdynvc.h>
#include <freerdp/channels/wtsvc.h>
#include <freerdp/codec/color.h>
#include <freerdp/crypto/certificate.h>
#include <freerdp/crypto/privatekey.h>
#include <freerdp/freerdp.h>
#include <freerdp/server/disp.h>
#include <freerdp/server/rdpgfx.h>
#include <freerdp/settings.h>
#include <winpr/synch.h>

#import "audio.h"
#import "capture.h"
#import "clipboard.h"
#import "cursor.h"
#import "avc444.h"
#import "encoder.h"
#import "rfx.h"
#import "vdisplay.h"
#include "input.h"
#include "log.h"

#define MRDP_SURFACE_ID 1
#define MRDP_STATS_INTERVAL_NS (5ull * 1000000000ull)
#define MRDP_SENT_RING 256
// The largest pointer a client must accept (MS-RDPBCGR 2.2.9.1.1.4.4).
#define MRDP_POINTER_MAX 96
// Server-side pointer moves are not sent while the client moves the mouse.
#define MRDP_POINTER_QUIET_NS (500ull * 1000000ull)
// A client resized by hand sends a layout every few hundred milliseconds;
// each one followed restarts capture and encoding, so they are spaced out.
#define MRDP_RESIZE_GAP_NS (300ull * 1000000ull)
#define MRDP_MIN_SIDE 200
// The largest picture H.264 decoders take: mstsc and most hardware decoders
// refuse a side over 4096 x 2304 (level 5.1).
#define MRDP_PROGRESSIVE_CONTEXT_ID 1
#define MRDP_H264_MAX_WIDTH 4096
#define MRDP_H264_MAX_HEIGHT 2304

// Frame timing, kept from send until acknowledgement.
typedef struct
{
	UINT32 frameId;
	uint64_t captureNs;
	uint64_t encodedNs;
	uint64_t sentNs;
} mrdp_sent_frame;

@interface MRDPSession : NSObject
{
  @public
	// Set before the connection starts, read-only afterwards.
	mrdp_config config;
	freerdp_peer* peer;
	dispatch_queue_t encodeQueue;
	HANDLE frameEvent;

	// Peer thread only (the encode queue reads display while the peer
	// thread waits for it).
	CGDirectDisplayID display; // the display shared
	UINT32 desktopWidth;       // the client's desktop: the capture size
	UINT32 desktopHeight;
	MRDPVirtualDisplay* vdisplay; // with --virtual-display
	DispServerContext* disp;
	BOOL dispTried;
	NSString* nlaUser; // who signed in with NLA, or nil
	uint64_t lastResizeNs;

	// A monitor layout from the client waiting to be followed, under layoutLock.
	os_unfair_lock layoutLock;
	BOOL layoutPending;
	UINT32 layoutWidth;
	UINT32 layoutHeight;
	UINT32 layoutScale; // percent

	// Peer thread only.
	HANDLE vcm;
	RdpgfxServerContext* gfx;
	BOOL gfxOpened;
	BOOL gfxConfirmed;
	BOOL avc444; // the client takes AVC444v2 and --avc444 asks for it
	BOOL remoteFX; // the client takes no H.264: send RemoteFX instead
	BOOL activated;
	BOOL surfaceCreated;
	BOOL graphicsStarted;
	UINT32 nextFrameId;
	mrdp_sent_frame sent[MRDP_SENT_RING];
	mrdp_input* input;
	FILE* statsFile;
	MRDPCursor* cursor;
	MRDPClipboard* clipboard;
	BOOL clipboardTried;
	MRDPAudio* audio; // set before the pipeline starts, if the client takes sound
	BOOL audioTried;
	uint64_t cursorShapeSerial;
	uint64_t cursorPositionSerial;
	uint64_t lastClientMouseNs;
	uint32_t pointerX; // where the client's pointer is, as far as we know
	uint32_t pointerY;

	// Statistics, peer thread only.
	uint64_t statsStartNs;
	uint32_t statsFrames;
	uint32_t statsKeyframes;
	uint64_t statsBytes;
	uint64_t statsEncodeNs; // capture -> encoded
	uint64_t statsConvertNs; // AVC444 colour conversion
	uint64_t statsSendNs;   // capture -> written to the connection
	uint32_t statsAcked;
	uint64_t statsAckNs; // capture -> acknowledged by the client

	// Encode queue only.
	id<MRDPFrameSource> source;
	id<MRDPVideoEncoder> encoder;
	int outstanding;            // encoded or sent, not acknowledged
	BOOL flowControl;           // FALSE once the client suspends acknowledgements
	BOOL paused;                // the client asked us to suppress output
	BOOL needKeyframe;
	CVPixelBufferRef pending;   // newest frame waiting for the in-flight limit
	uint64_t pendingNs;
	CVPixelBufferRef lastFrame; // last frame encoded, to resend as a keyframe
	uint64_t captured;          // frames received from the source
	uint64_t skipped;           // frames replaced by a newer one while waiting

	// Encoded frames waiting for the peer thread, under queueLock. generation
	// changes with every pipeline, so a late frame of an old one is dropped.
	os_unfair_lock queueLock;
	NSMutableArray<MRDPEncodedFrame*>* encoded;
	BOOL sourceStopped;
	uint32_t generation;
}
@end

@implementation MRDPSession

- (void)dealloc
{
	if (pending)
		CVPixelBufferRelease(pending);
	if (lastFrame)
		CVPixelBufferRelease(lastFrame);
}

@end

typedef struct
{
	rdpContext base;
	void* session; // MRDPSession, retained
} mrdpContext;

static MRDPSession* session_of(rdpContext* context)
{
	return (__bridge MRDPSession*)((mrdpContext*)context)->session;
}

// ---------------------------------------------------------------------------
// Encode queue

// Encode queue only.
static void submit_frame(MRDPSession* s, CVPixelBufferRef frame, uint64_t captureNs)
{
	const BOOL keyframe = s->needKeyframe;
	s->needKeyframe = NO;
	s->outstanding++;
	if (frame != s->lastFrame)
	{
		CVPixelBufferRetain(frame);
		if (s->lastFrame)
			CVPixelBufferRelease(s->lastFrame);
		s->lastFrame = frame;
	}
	if (![s->encoder encode:frame captureNs:captureNs keyframe:keyframe])
	{
		s->outstanding--;
		s->needKeyframe = YES;
	}
}

// Encode queue only: encodes the pending frame if the in-flight limit allows.
static void pump(MRDPSession* s)
{
	if (s->paused || !s->encoder)
		return;
	if (s->flowControl && s->outstanding >= s->config.maxInflight)
		return;
	if (s->pending)
	{
		CVPixelBufferRef frame = s->pending;
		s->pending = NULL;
		submit_frame(s, frame, s->pendingNs);
		CVPixelBufferRelease(frame);
	}
	else if (s->needKeyframe && s->lastFrame)
	{
		// Nothing changed on screen, but the client needs a full picture.
		submit_frame(s, s->lastFrame, mrdp_now_ns());
	}
}

// Encode queue only.
static void on_captured(MRDPSession* s, CVPixelBufferRef frame, uint64_t displayNs)
{
	s->captured++;
	if (s->pending)
	{
		CVPixelBufferRelease(s->pending);
		s->skipped++;
	}
	s->pending = CVPixelBufferRetain(frame);
	// Time from arrival: ScreenCaptureKit's display time can lie in the
	// future (the next refresh), which would make the latencies negative.
	(void)displayNs;
	s->pendingNs = mrdp_now_ns();
	pump(s);
}

static void wake_peer(MRDPSession* s)
{
	(void)SetEvent(s->frameEvent);
}

// Encode queue only.
static BOOL start_pipeline(MRDPSession* s)
{
	if (s->source)
		return YES;

	MRDPCapture* capture = [[MRDPCapture alloc] initWithDisplay:s->display
	                                                   maxWidth:s->vdisplay ? 0 : s->config.maxWidth
	                                                        fps:s->config.fps
	                                                      queue:s->encodeQueue];
	if (!capture)
		return NO;
	// Capture at exactly the size of the client's surface (the virtual
	// display's, or the Mac's screen scaled to fit the client).
	[capture setOutputWidth:(int)s->desktopWidth height:(int)s->desktopHeight];
	capture.capturesBGRA = s->avc444 || s->remoteFX;

	int bitrate = s->config.bitrateKbps;
	if (bitrate <= 0)
	{
		// About 0.12 bits per pixel per frame: 15 Mbit/s for 1080p at 60 fps.
		const double bits = 0.12 * capture.width * capture.height * s->config.fps;
		bitrate = (int)MAX(4000.0, bits / 1000.0);
	}

	id<MRDPVideoEncoder> encoder = nil;
	if (s->remoteFX)
	{
		encoder = [[MRDPRemoteFXEncoder alloc] initWithWidth:capture.width height:capture.height];
		if (!encoder)
			return NO;
	}
	else if (s->avc444)
	{
		encoder = [[MRDPAVC444Encoder alloc] initWithWidth:capture.width
		                                            height:capture.height
		                                               fps:s->config.fps
		                                       bitrateKbps:bitrate];
		if (!encoder)
		{
			MRDP_ERR("AVC444 unavailable, sending AVC420");
			s->avc444 = NO;
			capture.capturesBGRA = NO;
		}
	}
	if (!encoder)
		encoder = [[MRDPEncoder alloc] initWithWidth:capture.width
		                                      height:capture.height
		                                         fps:s->config.fps
		                                 bitrateKbps:bitrate];
	if (!encoder)
		return NO;

	__weak MRDPSession* weak = s;
	os_unfair_lock_lock(&s->queueLock);
	const uint32_t generation = ++s->generation;
	s->sourceStopped = NO;
	os_unfair_lock_unlock(&s->queueLock);
	encoder.onEncoded = ^(MRDPEncodedFrame* frame) {
		MRDPSession* strong = weak;
		if (!strong)
			return;
		os_unfair_lock_lock(&strong->queueLock);
		const BOOL current = strong->generation == generation;
		if (current)
			[strong->encoded addObject:frame];
		os_unfair_lock_unlock(&strong->queueLock);
		if (current)
			wake_peer(strong);
	};
	encoder.onDropped = ^{
		MRDPSession* strong = weak;
		if (!strong)
			return;
		dispatch_async(strong->encodeQueue, ^{
			if (strong->generation != generation)
				return;
			if (strong->outstanding > 0)
				strong->outstanding--;
			strong->needKeyframe = YES;
			pump(strong);
		});
	};

	capture.onFrame = ^(CVPixelBufferRef frame, uint64_t displayNs) {
		MRDPSession* strong = weak;
		if (strong)
			on_captured(strong, frame, displayNs);
	};
	MRDPAudio* audio = s->audio;
	if (audio)
	{
		capture.capturesAudio = YES;
		capture.onAudio = ^(const float* samples, size_t frames, uint32_t channels) {
			[audio pushSamples:samples frames:frames channels:channels];
		};
	}
	capture.onStopped = ^(NSError* error) {
		MRDPSession* strong = weak;
		MRDP_ERR("capture stopped: %s", error.localizedDescription.UTF8String ?: "unknown");
		if (!strong)
			return;
		os_unfair_lock_lock(&strong->queueLock);
		if (strong->generation == generation)
			strong->sourceStopped = YES;
		os_unfair_lock_unlock(&strong->queueLock);
		wake_peer(strong);
	};

	s->encoder = encoder;
	s->source = capture;
	s->outstanding = 0;
	s->needKeyframe = YES;

	if (![capture start])
	{
		[encoder invalidate];
		s->encoder = nil;
		s->source = nil;
		return NO;
	}

	if (s->remoteFX)
		MRDP_INFO("streaming %dx%d at up to %d fps, %s, %s encoder", capture.width,
		          capture.height, s->config.fps, encoder.codecName,
		          encoder.usingHardware ? "hardware" : "software");
	else
		MRDP_INFO("streaming %dx%d at %d fps, %d kbit/s, %s, %s encoder", capture.width,
		          capture.height, s->config.fps, bitrate, encoder.codecName,
		          encoder.usingHardware ? "hardware" : "software");
	return YES;
}

// Encode queue only.
static void stop_pipeline(MRDPSession* s)
{
	os_unfair_lock_lock(&s->queueLock);
	s->generation++;
	[s->encoded removeAllObjects];
	os_unfair_lock_unlock(&s->queueLock);
	s->source.onStopped = nil;
	[s->source stop];
	s->source.onFrame = nil;
	s->source = nil;
	[s->encoder invalidate];
	s->encoder = nil;
	s->outstanding = 0;
	if (s->pending)
	{
		CVPixelBufferRelease(s->pending);
		s->pending = NULL;
	}
	if (s->lastFrame)
	{
		CVPixelBufferRelease(s->lastFrame);
		s->lastFrame = NULL;
	}
}

// ---------------------------------------------------------------------------
// Peer thread: graphics pipeline

static BOOL create_surface(MRDPSession* s)
{
	rdpSettings* settings = s->peer->context->settings;
	const UINT32 width = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);
	const UINT32 height = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);
	RdpgfxServerContext* gfx = s->gfx;

	if (s->surfaceCreated)
	{
		const RDPGFX_DELETE_SURFACE_PDU del = { .surfaceId = MRDP_SURFACE_ID };
		if (gfx->DeleteSurface(gfx, &del) != CHANNEL_RC_OK)
			return NO;
		s->surfaceCreated = NO;
	}

	MONITOR_DEF monitor = { 0 };
	monitor.left = 0;
	monitor.top = 0;
	monitor.right = (INT32)width - 1;
	monitor.bottom = (INT32)height - 1;
	monitor.flags = MONITOR_PRIMARY;

	const RDPGFX_RESET_GRAPHICS_PDU reset = {
		.width = width, .height = height, .monitorCount = 1, .monitorDefArray = &monitor
	};
	if (gfx->ResetGraphics(gfx, &reset) != CHANNEL_RC_OK)
		return NO;

	const RDPGFX_CREATE_SURFACE_PDU create = { .surfaceId = MRDP_SURFACE_ID,
		                                       .width = (UINT16)width,
		                                       .height = (UINT16)height,
		                                       .pixelFormat = GFX_PIXEL_FORMAT_XRGB_8888 };
	if (gfx->CreateSurface(gfx, &create) != CHANNEL_RC_OK)
		return NO;
	s->surfaceCreated = YES;

	const RDPGFX_MAP_SURFACE_TO_OUTPUT_PDU map = { .surfaceId = MRDP_SURFACE_ID,
		                                           .outputOriginX = 0,
		                                           .outputOriginY = 0 };
	if (gfx->MapSurfaceToOutput(gfx, &map) != CHANNEL_RC_OK)
		return NO;

	MRDP_INFO("graphics surface %ux%u ready", width, height);
	return YES;
}

// The StartFrame timestamp is a packed time of day (MS-RDPEGFX 2.2.2.11):
// milliseconds in bits 0-9, seconds 10-15, minutes 16-21, hours 22-31.
static UINT32 gfx_timestamp(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_REALTIME, &ts);
	struct tm t;
	localtime_r(&ts.tv_sec, &t);
	return ((UINT32)t.tm_hour << 22) | ((UINT32)t.tm_min << 16) | ((UINT32)t.tm_sec << 10) |
	       (UINT32)(ts.tv_nsec / 1000000);
}

static void request_keyframe(MRDPSession* s)
{
	dispatch_async(s->encodeQueue, ^{
		s->needKeyframe = YES;
		pump(s);
	});
}

// Peer thread: starts streaming once the client is active and the graphics
// pipeline is confirmed.
static BOOL start_graphics(MRDPSession* s)
{
	if (!s->activated || !s->gfxConfirmed)
		return YES;

	if (!create_surface(s))
	{
		MRDP_ERR("could not set up the graphics surface");
		return NO;
	}

	if (s->graphicsStarted)
	{
		request_keyframe(s);
		return YES;
	}

	// Open the sound channel first, so the capture knows to record sound.
	if (!s->audioTried && !s->config.noAudio &&
	    WTSVirtualChannelManagerIsChannelJoined(s->vcm, RDPSND_CHANNEL_NAME))
	{
		s->audioTried = YES;
		MRDPAudio* audio = [[MRDPAudio alloc] initWithChannelManager:s->vcm
		                                                     context:s->peer->context
		                                                        wake:s->frameEvent];
		if ([audio open])
			s->audio = audio;
	}

	__block BOOL started = NO;
	dispatch_sync(s->encodeQueue, ^{
		started = start_pipeline(s);
	});
	if (!started)
	{
		MRDP_ERR("could not start screen capture (is Screen Recording allowed for macrdp?)");
		return NO;
	}
	s->graphicsStarted = YES;
	s->statsStartNs = mrdp_now_ns();
	return YES;
}

static void log_stats(MRDPSession* s, uint64_t now)
{
	const double seconds = (double)(now - s->statsStartNs) / 1e9;
	if (s->statsFrames > 0)
	{
		const double n = s->statsFrames;
		MRDP_INFO("sent %.1f fps (%u key), %.1f Mbit/s, avg %.0f KB/frame; capture->encoded "
		          "%.1f ms, ->sent %.1f ms, ->acked %.1f ms",
		          n / seconds, s->statsKeyframes, (double)s->statsBytes * 8.0 / seconds / 1e6,
		          (double)s->statsBytes / n / 1024.0, (double)s->statsEncodeNs / n / 1e6,
		          (double)s->statsSendNs / n / 1e6,
		          s->statsAcked ? (double)s->statsAckNs / s->statsAcked / 1e6 : 0.0);
		if (s->avc444)
			MRDP_INFO("AVC444 colour conversion %.2f ms per frame",
			          (double)s->statsConvertNs / n / 1e6);
	}
	s->statsStartNs = now;
	s->statsFrames = 0;
	s->statsKeyframes = 0;
	s->statsBytes = 0;
	s->statsEncodeNs = 0;
	s->statsConvertNs = 0;
	s->statsSendNs = 0;
	s->statsAcked = 0;
	s->statsAckNs = 0;
}

static BOOL send_frame(MRDPSession* s, MRDPEncodedFrame* frame)
{
	if (!s->surfaceCreated)
		return YES;

	rdpSettings* settings = s->peer->context->settings;
	const UINT32 width = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);
	const UINT32 height = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);

	RECTANGLE_16 region = { 0, 0, (UINT16)width, (UINT16)height };
	RDPGFX_H264_QUANT_QUALITY quality = { 0 };
	quality.qp = 22;
	quality.qualityVal = 100 - 22;
	quality.p = 0;

	RDPGFX_AVC420_BITMAP_STREAM avc420 = { 0 };
	avc420.meta.numRegionRects = 1;
	avc420.meta.regionRects = &region;
	avc420.meta.quantQualityVals = &quality;
	avc420.data = (BYTE*)frame.annexB.bytes;
	avc420.length = (UINT32)frame.annexB.length;

	const UINT32 frameId = ++s->nextFrameId;
	RDPGFX_SURFACE_COMMAND cmd = { 0 };
	cmd.surfaceId = MRDP_SURFACE_ID;
	cmd.codecId = RDPGFX_CODECID_AVC420;
	cmd.format = PIXEL_FORMAT_BGRX32;
	cmd.left = 0;
	cmd.top = 0;
	cmd.right = width;
	cmd.bottom = height;
	cmd.width = width;
	cmd.height = height;
	cmd.length = avc420.length;
	cmd.data = avc420.data;
	cmd.extra = &avc420;

	if (frame.remoteFX)
	{
		// The tiles' own positions say where they go on the surface.
		// Progressive goes in a WireToSurface2 PDU, with this context id.
		cmd.codecId = frame.progressive ? RDPGFX_CODECID_CAPROGRESSIVE : RDPGFX_CODECID_CAVIDEO;
		cmd.contextId = MRDP_PROGRESSIVE_CONTEXT_ID;
		cmd.data = (BYTE*)frame.annexB.bytes;
		cmd.length = (UINT32)frame.annexB.length;
		cmd.extra = NULL;
	}

	// AVC444v2: the same picture as two 4:2:0 streams, the second carrying
	// the colour detail. Both cover the whole surface.
	RDPGFX_AVC444_BITMAP_STREAM avc444 = { 0 };
	if (frame.auxAnnexB)
	{
		avc444.LC = 0; // both streams follow
		avc444.bitstream[0] = avc420;
		avc444.bitstream[1] = avc420;
		avc444.bitstream[1].data = (BYTE*)frame.auxAnnexB.bytes;
		avc444.bitstream[1].length = (UINT32)frame.auxAnnexB.length;
		// The first stream's size with its metablock: numRegionRects,
		// 8 bytes per rectangle and 2 per quality value.
		const UINT32 meta1 = 4 + 10 * avc420.meta.numRegionRects;
		avc444.cbAvc420EncodedBitstream1 = meta1 + avc420.length;
		cmd.codecId = RDPGFX_CODECID_AVC444v2;
		// FreeRDP sizes its buffer from length for this codec.
		cmd.length = 4 + 2 * meta1 + avc420.length + avc444.bitstream[1].length;
		cmd.extra = &avc444;
	}

	const RDPGFX_START_FRAME_PDU start = { .timestamp = gfx_timestamp(),
		                                   .frameId = frameId };
	const RDPGFX_END_FRAME_PDU end = { .frameId = frameId };

	RdpgfxServerContext* gfx = s->gfx;
	const UINT rc = gfx->SurfaceFrameCommand(gfx, &cmd, &start, &end);
	if (rc != CHANNEL_RC_OK)
	{
		MRDP_ERR("sending frame %u failed: %u", frameId, rc);
		return NO;
	}

	const uint64_t now = mrdp_now_ns();
	mrdp_sent_frame* entry = &s->sent[frameId % MRDP_SENT_RING];
	entry->frameId = frameId;
	entry->captureNs = frame.captureNs;
	entry->encodedNs = frame.encodedNs;
	entry->sentNs = now;

	s->statsFrames++;
	s->statsKeyframes += frame.keyframe ? 1 : 0;
	s->statsBytes += frame.annexB.length + frame.auxAnnexB.length;
	s->statsConvertNs += frame.convertNs;
	s->statsEncodeNs += frame.encodedNs > frame.captureNs ? frame.encodedNs - frame.captureNs : 0;
	s->statsSendNs += now > frame.captureNs ? now - frame.captureNs : 0;
	return YES;
}

static BOOL send_encoded_frames(MRDPSession* s)
{
	os_unfair_lock_lock(&s->queueLock);
	NSArray<MRDPEncodedFrame*>* frames = [s->encoded copy];
	[s->encoded removeAllObjects];
	const BOOL stopped = s->sourceStopped;
	os_unfair_lock_unlock(&s->queueLock);

	for (MRDPEncodedFrame* frame in frames)
	{
		if (!send_frame(s, frame))
			return NO;
	}
	return !stopped;
}

// Peer thread only. Converts a pointer image to a 32 bpp pointer: rows bottom
// up, alpha in the colour data and an AND mask of zeros (MS-RDPBCGR 2.2.9.1.1.4.4).
static BOOL send_pointer_shape(MRDPSession* s, MRDPCursorShape* shape)
{
	rdpPointerUpdate* pointer = s->peer->context->update->pointer;
	const uint32_t w = shape.width;
	const uint32_t h = shape.height;
	const size_t xorStep = (size_t)w * 4; // always even
	size_t andStep = (w + 7) / 8;
	andStep += andStep % 2;

	NSMutableData* xorMask = [NSMutableData dataWithLength:xorStep * h];
	NSMutableData* andMask = [NSMutableData dataWithLength:andStep * h];
	const uint8_t* src = shape.pixels.bytes;
	uint8_t* dst = xorMask.mutableBytes;
	for (uint32_t y = 0; y < h; y++)
		memcpy(dst + (size_t)(h - 1 - y) * xorStep, src + (size_t)y * w * 4, (size_t)w * 4);

	POINTER_NEW_UPDATE update = { 0 };
	update.xorBpp = 32;
	POINTER_COLOR_UPDATE* color = &update.colorPtrAttr;
	color->cacheIndex = 0;
	color->hotSpotX = (UINT16)shape.xHot;
	color->hotSpotY = (UINT16)shape.yHot;
	color->width = (UINT16)w;
	color->height = (UINT16)h;
	color->lengthXorMask = (UINT16)xorMask.length;
	color->lengthAndMask = (UINT16)andMask.length;
	color->xorMaskData = xorMask.mutableBytes;
	color->andMaskData = andMask.mutableBytes;
	if (!pointer->PointerNew(s->peer->context, &update))
		return NO;
	const POINTER_CACHED_UPDATE cached = { .cacheIndex = 0 };
	return pointer->PointerCached(s->peer->context, &cached);
}

// Peer thread only. Sends pointer shape changes, and pointer moves made on
// the Mac itself (by its own mouse or by an app) while the client's user is
// not moving theirs.
static BOOL send_cursor(MRDPSession* s)
{
	if (!s->cursor || !s->activated)
		return YES;

	MRDPCursorShape* shape = [s->cursor shapeNewerThan:&s->cursorShapeSerial];
	if (shape)
	{
		if (!send_pointer_shape(s, shape))
			return NO;
		MRDP_DBG("pointer %ux%u, hot spot %u,%u", shape.width, shape.height, shape.xHot,
		           shape.yHot);
	}

	uint32_t x = 0, y = 0;
	if ([s->cursor positionNewerThan:&s->cursorPositionSerial x:&x y:&y])
	{
		const uint64_t now = mrdp_now_ns();
		const BOOL quiet = now - s->lastClientMouseNs > MRDP_POINTER_QUIET_NS;
		// One pixel of difference is rounding between points and pixels.
		const BOOL moved = abs((int)x - (int)s->pointerX) > 1 || abs((int)y - (int)s->pointerY) > 1;
		if (quiet && moved)
		{
			const POINTER_POSITION_UPDATE position = { .xPos = x, .yPos = y };
			if (!s->peer->context->update->pointer->PointerPosition(s->peer->context, &position))
				return NO;
		}
		if (quiet)
		{
			s->pointerX = x;
			s->pointerY = y;
		}
	}
	return YES;
}

static UINT confirm_caps(MRDPSession* s, const RDPGFX_CAPSET* caps)
{
	RdpgfxServerContext* gfx = s->gfx;
	// Confirm the client's own flags: clients such as FreeRDP drop the
	// channel if flags they set (small cache, thin client) are not echoed back.
	RDPGFX_CAPSET confirmed = { .version = caps->version,
		                        .length = caps->length,
		                        .flags = caps->flags };
	const RDPGFX_CAPS_CONFIRM_PDU confirm = { .capsSet = &confirmed };
	MRDP_INFO("graphics pipeline: version 0x%08x, flags 0x%08x, %s", confirmed.version,
	          confirmed.flags, s->remoteFX ? "RemoteFX Progressive" : "H.264");
	const UINT rc = gfx->CapsConfirm(gfx, &confirm);
	if (rc != CHANNEL_RC_OK)
		return rc;
	s->gfxConfirmed = YES;
	return start_graphics(s) ? CHANNEL_RC_OK : ERROR_INTERNAL_ERROR;
}

static UINT on_caps_advertise(RdpgfxServerContext* gfx, const RDPGFX_CAPS_ADVERTISE_PDU* advertise)
{
	MRDPSession* s = (__bridge MRDPSession*)gfx->custom;

	for (UINT16 i = 0; i < advertise->capsSetCount; i++)
		MRDP_INFO("the client offers graphics version 0x%08x, flags 0x%08x",
		          advertise->capsSets[i].version, advertise->capsSets[i].flags);

	// Newest first. Every version from 10 on can do AVC420 unless the client
	// says AVC is disabled; 8.1 needs the AVC420 flag. 8.0 has no H.264.
	// 10.1 is left out: its capability data is 16 reserved bytes with no
	// flags, which FreeRDP's server cannot confirm, and which cannot say
	// that AVC is disabled.
	static const UINT32 versions[] = { RDPGFX_CAPVERSION_107, RDPGFX_CAPVERSION_106,
		                               RDPGFX_CAPVERSION_106_ERR, RDPGFX_CAPVERSION_105,
		                               RDPGFX_CAPVERSION_104, RDPGFX_CAPVERSION_103,
		                               RDPGFX_CAPVERSION_102, RDPGFX_CAPVERSION_10,
		                               RDPGFX_CAPVERSION_81,  RDPGFX_CAPVERSION_8 };

	// A client that disables AVC in any version means it for all of them.
	BOOL avcDisabled = NO;
	for (UINT16 i = 0; i < advertise->capsSetCount; i++)
	{
		const RDPGFX_CAPSET* caps = &advertise->capsSets[i];
		if (caps->version >= RDPGFX_CAPVERSION_10 && caps->version != RDPGFX_CAPVERSION_101 &&
		    (caps->flags & RDPGFX_CAPS_FLAG_AVC_DISABLED))
			avcDisabled = YES;
	}

	for (size_t v = 0; !avcDisabled && v < ARRAYSIZE(versions); v++)
	{
		for (UINT16 i = 0; i < advertise->capsSetCount; i++)
		{
			const RDPGFX_CAPSET* caps = &advertise->capsSets[i];
			if (caps->version != versions[v] || caps->version == RDPGFX_CAPVERSION_8)
				continue;

			const UINT32 flags = caps->flags;
			if (caps->version == RDPGFX_CAPVERSION_81)
			{
				if (!(flags & RDPGFX_CAPS_FLAG_AVC420_ENABLED))
					continue;
			}
			else if (flags & RDPGFX_CAPS_FLAG_AVC_DISABLED)
				continue;

			// AVC444v2 is part of every version from 10 on (unless AVC is
			// disabled, checked above). The mode is set when streaming starts.
			if (!s->graphicsStarted)
			{
				s->remoteFX = NO;
				s->avc444 = s->config.avc444 && caps->version != RDPGFX_CAPVERSION_81;
				if (s->config.avc444 && !s->avc444)
					MRDP_INFO("the client cannot take AVC444; sending AVC420");
			}
			return confirm_caps(s, caps);
		}
	}

	// No H.264 (Windows App on iPhone, iPad and Android, for one): RemoteFX,
	// which every version of the graphics pipeline has, with the newest
	// version the client offers.
	for (size_t v = 0; v < ARRAYSIZE(versions); v++)
	{
		for (UINT16 i = 0; i < advertise->capsSetCount; i++)
		{
			const RDPGFX_CAPSET* caps = &advertise->capsSets[i];
			if (caps->version != versions[v])
				continue;
			if (!s->graphicsStarted)
			{
				s->remoteFX = YES;
				s->avc444 = NO;
				MRDP_INFO("the client takes no H.264; sending RemoteFX Progressive");
			}
			return confirm_caps(s, caps);
		}
	}

	MRDP_ERR("the client offers no graphics pipeline version macrdp knows");
	return ERROR_NOT_SUPPORTED;
}

static UINT on_frame_ack(RdpgfxServerContext* gfx, const RDPGFX_FRAME_ACKNOWLEDGE_PDU* ack)
{
	MRDPSession* s = (__bridge MRDPSession*)gfx->custom;
	const uint64_t now = mrdp_now_ns();

	const mrdp_sent_frame* entry = &s->sent[ack->frameId % MRDP_SENT_RING];
	if (entry->frameId == ack->frameId && entry->captureNs && now > entry->captureNs &&
	    entry->encodedNs >= entry->captureNs)
	{
		s->statsAcked++;
		s->statsAckNs += now - entry->captureNs;
		if (s->statsFile)
			fprintf(s->statsFile, "%u,%.3f,%.3f,%.3f\n", ack->frameId,
			        (double)(entry->encodedNs - entry->captureNs) / 1e6,
			        (double)(entry->sentNs - entry->captureNs) / 1e6,
			        (double)(now - entry->captureNs) / 1e6);
	}

	const BOOL suspend = (ack->queueDepth == SUSPEND_FRAME_ACKNOWLEDGEMENT);
	dispatch_async(s->encodeQueue, ^{
		if (suspend)
		{
			if (s->flowControl)
				MRDP_INFO("the client suspended frame acknowledgements");
			s->flowControl = NO;
		}
		else
		{
			s->flowControl = YES;
			if (s->outstanding > 0)
				s->outstanding--;
		}
		pump(s);
	});
	return CHANNEL_RC_OK;
}

static BOOL open_gfx(MRDPSession* s)
{
	RdpgfxServerContext* gfx = s->gfx;
	gfx->CapsAdvertise = on_caps_advertise;
	gfx->FrameAcknowledge = on_frame_ack;
	if (!gfx->Open(gfx))
	{
		MRDP_ERR("could not open the graphics pipeline channel");
		return NO;
	}
	s->gfxOpened = YES;
	return YES;
}

// ---------------------------------------------------------------------------
// Virtual display and resizing

// All virtual display work happens on one queue: each call may wait for
// macOS to apply a change.
static dispatch_queue_t display_queue(void)
{
	// The main thread: a virtual display made from another thread never came
	// up (CoreGraphics showed it with no mode for 8 s), while the same calls
	// on the main thread bring it up in about a second.
	return dispatch_get_main_queue();
}

// Only one session at a time can have the Mac's screens mirror its display.
static atomic_bool g_vdisplayInUse;

// A client size, made something a display can show: even, within limits.
static void fit_size(UINT32* width, UINT32* height)
{
	// Keep within what H.264 decoders take, at the same shape.
	const double w = *width, h = *height;
	const double scale = MIN(1.0, MIN(MRDP_H264_MAX_WIDTH / MAX(w, 1.0), MRDP_H264_MAX_HEIGHT / MAX(h, 1.0)));
	if (scale < 1.0)
	{
		*width = (UINT32)floor(w * scale);
		*height = (UINT32)floor(h * scale);
	}
	*width = MIN(MAX(*width, MRDP_MIN_SIDE), MRDP_VDISPLAY_MAX_SIDE) & ~1u;
	*height = MIN(MAX(*height, MRDP_MIN_SIDE), MRDP_VDISPLAY_MAX_SIDE) & ~1u;
}

// HiDPI (macOS draws at twice the scale) when the client's own scale is
// 150% or more.
// Set once this Mac has turned down a HiDPI mode, so later resizes don't wait
// for it again.
static atomic_bool g_noHiDPI;

static BOOL wants_hidpi(UINT32 scale)
{
	return scale >= 150 && !atomic_load(&g_noHiDPI);
}

// Peer thread: gives the session a virtual display of the client's size.
// Without one, the session shares the Mac's display at its own size.
static void create_virtual_display(MRDPSession* s, UINT32 width, UINT32 height, UINT32 scale)
{
	bool expected = false;
	if (!atomic_compare_exchange_strong(&g_vdisplayInUse, &expected, true))
	{
		MRDP_INFO("another client has the virtual display; sharing the Mac's screen");
		return;
	}
	fit_size(&width, &height);
	const BOOL hidpi = wants_hidpi(scale);
	__block MRDPVirtualDisplay* vd = nil;
	dispatch_sync(display_queue(), ^{
		vd = [[MRDPVirtualDisplay alloc] initWithWidth:(int)width
		                                        height:(int)height
		                                         hiDPI:hidpi
		                                   refreshRate:s->config.fps];
		if (!vd && hidpi)
		{
			atomic_store(&g_noHiDPI, true);
			vd = [[MRDPVirtualDisplay alloc] initWithWidth:(int)width
			                                        height:(int)height
			                                         hiDPI:NO
			                                   refreshRate:s->config.fps];
		}
		if (vd && ![vd mirrorOtherDisplays])
		{
			[vd invalidate];
			vd = nil;
		}
	});
	if (!vd)
	{
		atomic_store(&g_vdisplayInUse, false);
		MRDP_ERR("no virtual display; sharing the Mac's screen at its own size");
		return;
	}
	s->vdisplay = vd;
	s->display = vd.displayID;
	s->desktopWidth = (UINT32)vd.pixelWidth;
	s->desktopHeight = (UINT32)vd.pixelHeight;
}

// Peer thread.
static void remove_virtual_display(MRDPSession* s)
{
	MRDPVirtualDisplay* vd = s->vdisplay;
	if (!vd)
		return;
	s->vdisplay = nil;
	dispatch_sync(display_queue(), ^{
		[vd invalidate];
	});
	atomic_store(&g_vdisplayInUse, false);
}

// Display control channel thread: the client's window changed size.
static UINT on_disp_layout(DispServerContext* context, const DISPLAY_CONTROL_MONITOR_LAYOUT_PDU* pdu)
{
	MRDPSession* s = (__bridge MRDPSession*)context->custom;
	if (!pdu->NumMonitors)
		return CHANNEL_RC_OK;
	// One display: follow the primary monitor.
	const DISPLAY_CONTROL_MONITOR_LAYOUT* monitor = &pdu->Monitors[0];
	for (UINT32 i = 0; i < pdu->NumMonitors; i++)
	{
		if (pdu->Monitors[i].Flags & DISPLAY_CONTROL_MONITOR_PRIMARY)
		{
			monitor = &pdu->Monitors[i];
			break;
		}
	}
	MRDP_DBG("the client asks for %ux%u at %u%%", monitor->Width, monitor->Height,
	         monitor->DesktopScaleFactor);
	os_unfair_lock_lock(&s->layoutLock);
	s->layoutPending = YES;
	s->layoutWidth = monitor->Width;
	s->layoutHeight = monitor->Height;
	s->layoutScale = monitor->DesktopScaleFactor;
	os_unfair_lock_unlock(&s->layoutLock);
	wake_peer(s);
	return CHANNEL_RC_OK;
}

// Peer thread: lets the client ask for other sizes. Only offered with a
// virtual display, so a client never asks for a size that cannot follow.
static void open_disp(MRDPSession* s)
{
	s->dispTried = YES;
	DispServerContext* disp = disp_server_context_new(s->vcm);
	if (!disp)
		return;
	disp->custom = (__bridge void*)s;
	disp->rdpcontext = s->peer->context;
	disp->MaxNumMonitors = 16;
	disp->MaxMonitorAreaFactorA = MRDP_VDISPLAY_MAX_SIDE;
	disp->MaxMonitorAreaFactorB = MRDP_VDISPLAY_MAX_SIDE;
	disp->DispMonitorLayout = on_disp_layout;
	if (disp->Open(disp) != CHANNEL_RC_OK)
	{
		MRDP_ERR("could not open the display control channel; the client cannot resize");
		disp_server_context_free(disp);
		return;
	}
	s->disp = disp;
}

// Peer thread: tells the input and pointer code where the display is now.
static void update_geometry(MRDPSession* s)
{
	const CGRect bounds = CGDisplayBounds(s->display);
	if (s->input)
		mrdp_input_set_geometry(s->input, bounds, s->desktopWidth, s->desktopHeight);
	if (s->cursor)
		[s->cursor setDisplayBounds:bounds desktopWidth:s->desktopWidth desktopHeight:s->desktopHeight];
}

// Peer thread: follows the newest layout the client asked for, if any.
static BOOL follow_layout(MRDPSession* s)
{
	if (!s->vdisplay || !s->graphicsStarted)
		return YES;
	const uint64_t start = mrdp_now_ns();
	if (start - s->lastResizeNs < MRDP_RESIZE_GAP_NS)
		return YES;
	os_unfair_lock_lock(&s->layoutLock);
	const BOOL pending = s->layoutPending;
	UINT32 width = s->layoutWidth;
	UINT32 height = s->layoutHeight;
	const UINT32 scale = s->layoutScale;
	s->layoutPending = NO;
	os_unfair_lock_unlock(&s->layoutLock);
	if (!pending)
		return YES;

	fit_size(&width, &height);
	const BOOL hidpi = wants_hidpi(scale);
	MRDPVirtualDisplay* vd = s->vdisplay;
	if (width == s->desktopWidth && height == s->desktopHeight && hidpi == vd.hiDPI)
		return YES;

	dispatch_sync(s->encodeQueue, ^{
		stop_pipeline(s);
	});
	__block BOOL resized = NO;
	dispatch_sync(display_queue(), ^{
		resized = [vd resizeToWidth:(int)width height:(int)height hiDPI:hidpi];
		if (!resized && hidpi)
		{
			// Some Macs (virtual machines among them) offer no HiDPI mode at
			// this size; sharp text is not worth a failed resize.
			MRDP_INFO("no HiDPI mode at %ux%u; using it at 1x", width, height);
			atomic_store(&g_noHiDPI, true);
			resized = [vd resizeToWidth:(int)width height:(int)height hiDPI:NO];
		}
	});
	if (vd.pixelWidth >= MRDP_MIN_SIDE && vd.pixelHeight >= MRDP_MIN_SIDE)
	{
		s->desktopWidth = (UINT32)vd.pixelWidth & ~1u;
		s->desktopHeight = (UINT32)vd.pixelHeight & ~1u;
	}
	rdpSettings* settings = s->peer->context->settings;
	if (!freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, s->desktopWidth) ||
	    !freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, s->desktopHeight))
		return NO;
	if (!create_surface(s))
		return NO;
	update_geometry(s);

	__block BOOL started = NO;
	dispatch_sync(s->encodeQueue, ^{
		started = start_pipeline(s);
	});
	s->lastResizeNs = mrdp_now_ns();
	MRDP_INFO("%s %ux%u%s for the client in %.0f ms", resized ? "resized to" : "kept",
	          s->desktopWidth, s->desktopHeight, vd.hiDPI ? " (HiDPI)" : "",
	          (double)(s->lastResizeNs - start) / 1e6);
	if (!started)
		MRDP_ERR("could not restart screen capture after resizing");
	return started;
}

// ---------------------------------------------------------------------------
// Peer thread: connection callbacks

static BOOL context_new(freerdp_peer* client, rdpContext* context)
{
	(void)client;
	(void)context;
	return TRUE;
}

static void context_free(freerdp_peer* client, rdpContext* context)
{
	(void)client;
	mrdpContext* ctx = (mrdpContext*)context;
	if (ctx->session)
	{
		CFBridgingRelease(ctx->session);
		ctx->session = NULL;
	}
}

// Peer thread, during negotiation. "automatic" is TRUE when the client signed
// in with NLA, whose NTLM exchange has already checked the password against
// the user list (FreeRDP calls this only after it succeeded).
static BOOL on_logon(freerdp_peer* client, const SEC_WINNT_AUTH_IDENTITY* identity, BOOL automatic)
{
	MRDPSession* s = session_of(client->context);
	if (automatic)
	{
		s->nlaUser = @"";
		if (identity && identity->User && identity->UserLength)
		{
			if (identity->Flags & SEC_WINNT_AUTH_IDENTITY_ANSI)
				s->nlaUser = [[NSString alloc] initWithBytes:identity->User
				                                      length:identity->UserLength
				                                    encoding:NSUTF8StringEncoding] ?: @"";
			else
				s->nlaUser = [[NSString alloc] initWithCharacters:(const unichar*)identity->User
				                                           length:identity->UserLength];
		}
		return TRUE;
	}
	if (s->config.samFile)
	{
		MRDP_ERR("%s did not use NLA, which this server requires", client->hostname);
		return FALSE;
	}
	return TRUE;
}

// Peer thread, before activation: scales the Mac's screen down (never up),
// keeping its shape, to fit inside the client's size and H.264's limits.
static void fit_to_client(MRDPSession* s, UINT32 clientWidth, UINT32 clientHeight)
{
	const double mw = s->desktopWidth, mh = s->desktopHeight;
	if (mw < 1 || mh < 1)
		return;
	double boxW = clientWidth, boxH = clientHeight;
	// A client held the other way round (a phone in portrait) still shows a
	// landscape Mac best at its long side.
	if (boxW > 0 && boxH > 0 && ((mw >= mh) != (boxW >= boxH)))
	{
		const double t = boxW;
		boxW = boxH;
		boxH = t;
	}
	double scale = 1.0;
	if (boxW >= MRDP_MIN_SIDE && boxH >= MRDP_MIN_SIDE)
		scale = MIN(scale, MIN(boxW / mw, boxH / mh));
	scale = MIN(scale, MIN(MRDP_H264_MAX_WIDTH / mw, MRDP_H264_MAX_HEIGHT / mh));
	if (scale >= 1.0)
		return;
	const UINT32 w = (UINT32)MAX(MRDP_MIN_SIDE, floor(mw * scale + 1e-6)) & ~1u;
	const UINT32 h = (UINT32)MAX(MRDP_MIN_SIDE, floor(mh * scale + 1e-6)) & ~1u;
	MRDP_INFO("the client asked for %ux%u; sending the Mac's %.0fx%.0f screen at %ux%u",
	          clientWidth, clientHeight, mw, mh, w, h);
	s->desktopWidth = w;
	s->desktopHeight = h;
}

static BOOL on_post_connect(freerdp_peer* client)
{
	MRDPSession* s = session_of(client->context);
	rdpSettings* settings = client->context->settings;

	const char* user = freerdp_settings_get_string(settings, FreeRDP_Username);
	const char* domain = freerdp_settings_get_string(settings, FreeRDP_Domain);
	const char* password = freerdp_settings_get_string(settings, FreeRDP_Password);

	if (s->config.samFile)
	{
		if (!s->nlaUser)
		{
			MRDP_ERR("%s did not sign in with NLA", client->hostname);
			return FALSE;
		}
		// The name NLA checked; if FreeRDP passed none, the one the client
		// sent in its logon info, which NLA's delegated credentials carry.
		if (s->nlaUser.length)
			user = s->nlaUser.UTF8String;
	}
	else if (s->config.auth != MRDP_AUTH_NONE && (!user || !*user))
	{
		MRDP_ERR("%s sent no user name: enter %s as the user name in the client", client->hostname,
		         NSUserName().UTF8String);
		return FALSE;
	}
	else if (!mrdp_authenticate(s->config.auth, user, domain, password))
	{
		MRDP_ERR("authentication failed for user '%s' from %s", user ? user : "", client->hostname);
		return FALSE;
	}
	MRDP_INFO("user '%s' logged in from %s", user ? user : "", client->hostname);

	if (!freerdp_settings_get_bool(settings, FreeRDP_SupportGraphicsPipeline))
	{
		MRDP_ERR("the client does not support the graphics pipeline (RDP 8 or newer)");
		return FALSE;
	}

	// Without a virtual display, the Mac's screen scaled down to fit the
	// size the client asked for, so a phone isn't sent a 4K picture.
	if (!s->config.virtualDisplay)
		fit_to_client(s, freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth),
		              freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight));

	// With a virtual display the client gets the size it asked for.
	if (s->config.virtualDisplay && !s->vdisplay)
		create_virtual_display(s, freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth),
		                       freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight),
		                       freerdp_settings_get_uint32(settings, FreeRDP_DesktopScaleFactor));
	return TRUE;
}

static BOOL on_activate(freerdp_peer* client)
{
	MRDPSession* s = session_of(client->context);
	rdpSettings* settings = client->context->settings;

	__block CGRect bounds = CGRectZero;
	dispatch_sync(s->encodeQueue, ^{
		bounds = s->source ? s->source.bounds : CGRectZero;
	});
	if (CGRectIsEmpty(bounds))
		bounds = CGDisplayBounds(s->display);

	// The client may have asked for another size: make it take ours.
	const UINT32 mrdp_desktop_width = s->desktopWidth;
	const UINT32 mrdp_desktop_height = s->desktopHeight;
	if (freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth) != mrdp_desktop_width ||
	    freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight) != mrdp_desktop_height)
	{
		if (!freerdp_settings_get_bool(settings, FreeRDP_DesktopResize))
		{
			MRDP_ERR("the client cannot resize its desktop to %ux%u", mrdp_desktop_width,
			         mrdp_desktop_height);
			return FALSE;
		}
		if (!freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, mrdp_desktop_width) ||
		    !freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, mrdp_desktop_height))
			return FALSE;
		MRDP_INFO("resizing the client to %ux%u", mrdp_desktop_width, mrdp_desktop_height);
		return client->context->update->DesktopResize(client->context);
	}

	if (!s->input)
		s->input = mrdp_input_new(bounds, mrdp_desktop_width, mrdp_desktop_height);
	else
		mrdp_input_set_geometry(s->input, bounds, mrdp_desktop_width, mrdp_desktop_height);

	if (freerdp_settings_get_uint32(settings, FreeRDP_PointerCacheSize) > 0)
	{
		if (!s->cursor)
		{
			HANDLE wake = s->frameEvent;
			s->cursor = [[MRDPCursor alloc] initWithDisplayBounds:bounds
			                                         desktopWidth:mrdp_desktop_width
			                                        desktopHeight:mrdp_desktop_height
			                                              maxSize:MRDP_POINTER_MAX
			                                             onChange:^{
				                                             (void)SetEvent(wake);
			                                             }];
		}
		else
			[s->cursor setDisplayBounds:bounds
			               desktopWidth:mrdp_desktop_width
			              desktopHeight:mrdp_desktop_height];
		// A new activation resets the client's pointer cache.
		s->cursorShapeSerial = 0;
		s->cursorPositionSerial = 0;
	}

	s->activated = TRUE;
	return start_graphics(s);
}

static BOOL on_synchronize(rdpInput* input, UINT32 flags)
{
	MRDPSession* s = session_of(input->context);
	if (s->input)
		mrdp_input_synchronize(s->input, flags);
	return TRUE;
}

static BOOL on_keyboard(rdpInput* input, UINT16 flags, UINT8 code)
{
	MRDPSession* s = session_of(input->context);
	if (s->input)
		mrdp_input_keyboard(s->input, flags, code);
	return TRUE;
}

static BOOL on_unicode(rdpInput* input, UINT16 flags, UINT16 code)
{
	MRDPSession* s = session_of(input->context);
	if (s->input)
		mrdp_input_unicode(s->input, flags, code);
	return TRUE;
}

static BOOL on_mouse(rdpInput* input, UINT16 flags, UINT16 x, UINT16 y)
{
	MRDPSession* s = session_of(input->context);
	s->lastClientMouseNs = mrdp_now_ns();
	s->pointerX = x;
	s->pointerY = y;
	if (s->input)
		mrdp_input_mouse(s->input, flags, x, y);
	return TRUE;
}

static BOOL on_extended_mouse(rdpInput* input, UINT16 flags, UINT16 x, UINT16 y)
{
	MRDPSession* s = session_of(input->context);
	s->lastClientMouseNs = mrdp_now_ns();
	s->pointerX = x;
	s->pointerY = y;
	if (s->input)
		mrdp_input_extended_mouse(s->input, flags, x, y);
	return TRUE;
}

static BOOL on_refresh_rect(rdpContext* context, BYTE count, const RECTANGLE_16* areas)
{
	(void)count;
	(void)areas;
	MRDPSession* s = session_of(context);
	if (s->graphicsStarted)
		request_keyframe(s);
	return TRUE;
}

static BOOL on_suppress_output(rdpContext* context, BYTE allow, const RECTANGLE_16* area)
{
	(void)area;
	MRDPSession* s = session_of(context);
	MRDP_INFO("client %s output", allow ? "resumed" : "suppressed");
	dispatch_async(s->encodeQueue, ^{
		s->paused = !allow;
		if (allow)
		{
			s->needKeyframe = YES;
			pump(s);
		}
	});
	return TRUE;
}

// ---------------------------------------------------------------------------

static BOOL configure(freerdp_peer* client, MRDPSession* s)
{
	rdpSettings* settings = client->context->settings;

	rdpPrivateKey* key = freerdp_key_new_from_file_enc(s->config.keyFile, NULL);
	if (!key)
	{
		MRDP_ERR("could not load the private key %s", s->config.keyFile);
		return FALSE;
	}
	if (!freerdp_settings_set_pointer_len(settings, FreeRDP_RdpServerRsaKey, key, 1))
		return FALSE;

	rdpCertificate* cert = freerdp_certificate_new_from_file(s->config.certFile);
	if (!cert)
	{
		MRDP_ERR("could not load the certificate %s", s->config.certFile);
		return FALSE;
	}
	if (!freerdp_settings_set_pointer_len(settings, FreeRDP_RdpServerCertificate, cert, 1))
		return FALSE;

	const struct
	{
		FreeRDP_Settings_Keys_Bool key;
		BOOL value;
	} bools[] = {
		{ FreeRDP_RdpSecurity, FALSE },
		// With NLA, clients that offer only TLS are turned away.
		{ FreeRDP_TlsSecurity, s->config.samFile == NULL },
		{ FreeRDP_NlaSecurity, s->config.samFile != NULL },
		{ FreeRDP_ExtSecurity, FALSE },
		{ FreeRDP_SupportGraphicsPipeline, TRUE },
		{ FreeRDP_GfxH264, TRUE },
		{ FreeRDP_GfxAVC444, FALSE },
		{ FreeRDP_GfxAVC444v2, FALSE },
		{ FreeRDP_GfxProgressive, FALSE },
		{ FreeRDP_GfxProgressiveV2, FALSE },
		{ FreeRDP_RemoteFxCodec, FALSE },
		{ FreeRDP_NSCodec, FALSE },
		{ FreeRDP_SuppressOutput, TRUE },
		{ FreeRDP_RefreshRect, TRUE },
		{ FreeRDP_HasExtendedMouseEvent, TRUE },
		{ FreeRDP_HasHorizontalWheel, TRUE },
		{ FreeRDP_UnicodeInput, TRUE },
		{ FreeRDP_SupportDynamicChannels, TRUE },
	};
	for (size_t i = 0; i < ARRAYSIZE(bools); i++)
	{
		if (!freerdp_settings_set_bool(settings, bools[i].key, bools[i].value))
			return FALSE;
	}

	if (!freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32) ||
	    !freerdp_settings_set_uint32(settings, FreeRDP_MultifragMaxRequestSize, 0xFFFFFF) ||
	    !freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, s->desktopWidth) ||
	    !freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, s->desktopHeight))
		return FALSE;

	if (s->config.samFile &&
	    !freerdp_settings_set_string(settings, FreeRDP_NtlmSamFile, s->config.samFile))
		return FALSE;

	client->Logon = on_logon;
	client->PostConnect = on_post_connect;
	client->Activate = on_activate;

	rdpInput* input = client->context->input;
	input->SynchronizeEvent = on_synchronize;
	input->KeyboardEvent = on_keyboard;
	input->UnicodeKeyboardEvent = on_unicode;
	input->MouseEvent = on_mouse;
	input->ExtendedMouseEvent = on_extended_mouse;

	rdpUpdate* update = client->context->update;
	update->RefreshRect = on_refresh_rect;
	update->SuppressOutput = on_suppress_output;
	return TRUE;
}

void mrdp_peer_run(freerdp_peer* client, const mrdp_config* config)
{
	@autoreleasepool
	{
		MRDPSession* s = [MRDPSession new];
		s->config = *config;
		s->peer = client;
		s->encodeQueue = dispatch_queue_create("macrdp.encode", DISPATCH_QUEUE_SERIAL);
		s->frameEvent = CreateEventA(NULL, FALSE, FALSE, NULL);
		s->queueLock = OS_UNFAIR_LOCK_INIT;
		s->encoded = [NSMutableArray new];
		s->flowControl = YES;
		s->layoutLock = OS_UNFAIR_LOCK_INIT;
		s->display = config->display;
		// The Mac's display size now (it may have changed since macrdp started).
		int width = 0, height = 0;
		mrdp_capture_size(s->display, config->maxWidth, &width, &height);
		s->desktopWidth = (UINT32)(width > 0 ? width : config->desktopWidth);
		s->desktopHeight = (UINT32)(height > 0 ? height : config->desktopHeight);
		if (config->statsFile)
		{
			s->statsFile = fopen(config->statsFile, "a");
			if (s->statsFile)
				setvbuf(s->statsFile, NULL, _IOLBF, 0);
		}

		client->ContextSize = sizeof(mrdpContext);
		client->ContextNew = context_new;
		client->ContextFree = context_free;
		if (!freerdp_peer_context_new(client))
		{
			MRDP_ERR("could not create the connection context");
			freerdp_peer_free(client);
			return;
		}
		((mrdpContext*)client->context)->session = (void*)CFBridgingRetain(s);

		s->vcm = WTSOpenServerA((LPSTR)client->context);
		BOOL ok = s->vcm && s->vcm != INVALID_HANDLE_VALUE;
		ok = ok && configure(client, s) && client->Initialize(client);
		if (ok)
		{
			s->gfx = rdpgfx_server_context_new(s->vcm);
			ok = s->gfx != NULL;
		}
		if (ok)
		{
			s->gfx->rdpcontext = client->context;
			s->gfx->custom = (__bridge void*)s;
			ok = s->gfx->Initialize(s->gfx, TRUE);
		}

		MRDP_INFO("connection from %s", client->hostname);
		uint64_t blockedSince = 0;

		while (ok)
		{
			HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
			DWORD count = client->GetEventHandles(client, handles, 32);
			if (count == 0)
			{
				MRDP_ERR("could not get the connection's event handles");
				break;
			}
			handles[count++] = WTSVirtualChannelManagerGetEventHandle(s->vcm);
			handles[count++] = s->frameEvent;
			HANDLE gfxEvent = s->gfxOpened ? rdpgfx_server_get_event_handle(s->gfx) : NULL;
			if (gfxEvent)
				handles[count++] = gfxEvent;
			HANDLE clipEvent = s->clipboard ? [s->clipboard eventHandle] : NULL;
			if (clipEvent)
				handles[count++] = clipEvent;
			HANDLE audioEvent = s->audio ? [s->audio eventHandle] : NULL;
			if (audioEvent)
				handles[count++] = audioEvent;

			// Poll quickly while output is backed up: the socket becoming
			// writable is not one of the events.
			const DWORD timeout = blockedSince ? 5 : (s->graphicsStarted ? 1000 : 100);
			const DWORD status = WaitForMultipleObjects(count, handles, FALSE, timeout);
			if (status == WAIT_FAILED)
			{
				MRDP_ERR("waiting for connection events failed");
				break;
			}

			if (!client->CheckFileDescriptor(client))
				break;

			if (!WTSVirtualChannelManagerCheckFileDescriptorEx(s->vcm, s->activated))
			{
				MRDP_ERR("virtual channel error");
				break;
			}

			if (s->activated && !s->gfxOpened &&
			    WTSVirtualChannelManagerIsChannelJoined(s->vcm, DRDYNVC_SVC_CHANNEL_NAME) &&
			    WTSVirtualChannelManagerGetDrdynvcState(s->vcm) == DRDYNVC_STATE_READY)
			{
				if (!open_gfx(s))
					break;
			}

			if (s->activated && s->vdisplay && !s->dispTried &&
			    WTSVirtualChannelManagerIsChannelJoined(s->vcm, DRDYNVC_SVC_CHANNEL_NAME) &&
			    WTSVirtualChannelManagerGetDrdynvcState(s->vcm) == DRDYNVC_STATE_READY)
				open_disp(s);

			if (s->activated && !s->clipboardTried && !s->config.noClipboard &&
			    WTSVirtualChannelManagerIsChannelJoined(s->vcm, CLIPRDR_SVC_CHANNEL_NAME))
			{
				s->clipboardTried = YES;
				s->clipboard = [[MRDPClipboard alloc] initWithChannelManager:s->vcm
				                                                     context:client->context
				                                                        wake:s->frameEvent];
				if (![s->clipboard open])
					s->clipboard = nil;
			}
			if (s->clipboard && ![s->clipboard check])
			{
				// A broken clipboard is no reason to drop the connection.
				[s->clipboard close];
				s->clipboard = nil;
			}

			if (s->audio && ![s->audio check])
			{
				// Losing sound is no reason to drop the connection.
				[s->audio close];
			}

			if (gfxEvent && WaitForSingleObject(gfxEvent, 0) == WAIT_OBJECT_0)
			{
				if (rdpgfx_server_handle_messages(s->gfx) != CHANNEL_RC_OK)
				{
					MRDP_ERR("graphics pipeline error");
					break;
				}
			}

			// Send what the encoder produced. If the socket is full, let the
			// frames wait: the in-flight limit stops new ones meanwhile.
			if (client->IsWriteBlocked(client))
			{
				const int drained = client->DrainOutputBuffer(client);
				const uint64_t now = mrdp_now_ns();
				if (drained < 0)
					break;
				if (drained > 0)
				{
					if (!blockedSince)
						blockedSince = now;
					else if (now - blockedSince > 15ull * 1000000000ull)
					{
						MRDP_ERR("the client has not read anything for 15 seconds");
						break;
					}
					continue;
				}
			}
			blockedSince = 0;

			if (!follow_layout(s))
				break;
			if (!send_encoded_frames(s))
				break;
			if (!send_cursor(s))
				break;

			const uint64_t now = mrdp_now_ns();
			if (s->graphicsStarted && now - s->statsStartNs >= MRDP_STATS_INTERVAL_NS)
				log_stats(s, now);
		}

		MRDP_INFO("client %s disconnected", client->hostname);

		dispatch_sync(s->encodeQueue, ^{
			stop_pipeline(s);
		});
		if (s->disp)
		{
			(void)s->disp->Close(s->disp);
			disp_server_context_free(s->disp);
			s->disp = NULL;
		}
		remove_virtual_display(s);
		// Stop the pointer watch before its wake event is closed.
		[s->cursor stop];
		s->cursor = nil;
		[s->clipboard close];
		s->clipboard = nil;
		[s->audio close];
		s->audio = nil;
		if (s->input)
		{
			mrdp_input_release_all(s->input);
			mrdp_input_free(s->input);
			s->input = NULL;
		}

		if (s->gfx)
		{
			if (s->gfxOpened)
				(void)s->gfx->Close(s->gfx);
			rdpgfx_server_context_free(s->gfx);
			s->gfx = NULL;
		}
		if (s->vcm && s->vcm != INVALID_HANDLE_VALUE)
			WTSCloseServer(s->vcm);
		if (s->statsFile)
			fclose(s->statsFile);
		(void)CloseHandle(s->frameEvent);

		client->Disconnect(client);
		freerdp_peer_context_free(client);
		freerdp_peer_free(client);
	}
}
