// macrdp: RemoteFX encoding on the CPU, as RDPGFX CAPROGRESSIVE (the default)
// or CAVIDEO.

#import "rfx.h"

#include <stdatomic.h>

#include <freerdp/codec/color.h>
#include <freerdp/codec/region.h>
#include <freerdp/codec/rfx.h>
#include <winpr/stream.h>

#include "log.h"

// More rectangles than this are merged into their bounding box: each costs
// a little on the wire and in the tile search.
#define MRDP_RFX_MAX_RECTS 32

@interface MRDPRemoteFXEncoder ()
{
	RFX_CONTEXT *_rfx;
	dispatch_queue_t _queue;
	wStream *_stream;
	// What the client's surface shows: every tile sent is copied here
	// first and encoded from here. Changes are found against it, not
	// against the last captured buffer, which ScreenCaptureKit may reuse
	// for a newer picture while we still hold it (and then nothing would
	// look changed, leaving old pictures on the client).
	uint8_t *_shadow;
	size_t _shadowStride;
	BOOL _haveShadow;
	BOOL _invalid;
}
@end

// Quantization (MS-RDPRFX 2.2.2.1.5): how many low bits of each band are
// dropped, 6 dropping none. FreeRDP's default (6,6,6,6,7,7,8,8,8,9) drops
// 2 to 3 bits of the finest detail, which smears text; we drop none, which
// is near lossless and about twice the size, fine on a local network.
static const UINT32 kSharpQuant[10] = { 6, 6, 6, 6, 6, 6, 6, 6, 6, 6 };

// Progressive frames carry a frame index (MS-RDPEGFX 2.2.4.2.1.2). FreeRDP
// numbers them per RFX context and starts again at 0 whenever the context is
// reset or made anew (a resize). Microsoft's decoder (Windows App) keeps the
// index and does not apply a frame numbered at or below one it has already
// seen, so tiles froze with old content after a reset. Every progressive
// message gets the next number of one counter that never goes back, for as
// long as macrdp runs.
static _Atomic uint32_t g_progressiveFrameIndex;

static BOOL stamp_progressive_frame(wStream *stream)
{
	// SYNC (12 bytes) and CONTEXT (10 bytes) come first, then FRAME_BEGIN:
	// blockType (2), blockLen (4), frameIndex (4).
	enum { kFrameBegin = 22, kFrameBeginType = 0xCCC1 };
	if (Stream_GetPosition(stream) < kFrameBegin + 12)
		return FALSE;
	BYTE *frame = Stream_Buffer(stream) + kFrameBegin;
	if ((UINT16)(frame[0] | (frame[1] << 8)) != kFrameBeginType)
		return FALSE;
	const uint32_t index = atomic_fetch_add(&g_progressiveFrameIndex, 1) + 1;
	frame[6] = (BYTE)index;
	frame[7] = (BYTE)(index >> 8);
	frame[8] = (BYTE)(index >> 16);
	frame[9] = (BYTE)(index >> 24);
	return TRUE;
}

@implementation MRDPRemoteFXEncoder

- (instancetype)initWithWidth:(int)width height:(int)height
{
	return [self initWithWidth:width height:height progressive:YES];
}

- (instancetype)initWithWidth:(int)width height:(int)height progressive:(BOOL)progressive
{
	if (!(self = [super init]))
		return nil;
	if (width <= 0 || height <= 0 || width > UINT16_MAX || height > UINT16_MAX)
		return nil;
	_width = width;
	_height = height;
	_progressive = progressive;
	// Both forms share the RemoteFX tile encoding; the graphics pipeline's
	// RemoteFX uses RLGR1 (MS-RDPEGFX 2.2.4.1). The progressive form writes
	// every message with its own sync and context blocks and whole
	// ("simple") tiles, so the client needs no state but the surface's.
	_rfx = rfx_context_new_ex(TRUE, 0);
	if (!_rfx)
		return nil;
	if (!rfx_context_set_mode(_rfx, RLGR1) || !rfx_context_reset(_rfx, (UINT32)width, (UINT32)height))
		return nil;
	rfx_context_set_pixel_format(_rfx, PIXEL_FORMAT_BGRX32);
	_shadowStride = (size_t)width * 4;
	_shadow = calloc((size_t)height, _shadowStride);
	_stream = Stream_New(NULL, 256 * 1024);
	if (!_shadow || !_stream)
		return nil;
	[self sharpen];
	_queue = dispatch_queue_create("macrdp.rfx", DISPATCH_QUEUE_SERIAL);
	return self;
}

// FreeRDP has no setter for the quantization: the context makes its table
// on the first message, and each message points at it. Encode a throwaway
// tile, then change the table it points at. Every later message is
// quantized and labelled with the new values.
- (void)sharpen
{
	RFX_RECT r = { 0, 0, (UINT16)MIN(64, _width), (UINT16)MIN(64, _height) };
	RFX_MESSAGE *m = rfx_encode_message(_rfx, &r, 1, _shadow, (UINT32)_width, (UINT32)_height,
	                                    (UINT32)_shadowStride);
	if (!m)
		return;
	UINT16 n = 0;
	UINT32 *quants = (UINT32 *)rfx_message_get_quants(m, &n);
	if (quants && n >= 1)
		memcpy(quants, kSharpQuant, sizeof(kSharpQuant));
	rfx_message_free(_rfx, m);
	(void)rfx_context_reset(_rfx, (UINT32)_width, (UINT32)_height);

	m = rfx_encode_message(_rfx, &r, 1, _shadow, (UINT32)_width, (UINT32)_height,
	                       (UINT32)_shadowStride);
	if (!m)
		return;
	const UINT32 *now = rfx_message_get_quants(m, &n);
	const BOOL sharp = now && n >= 1 && memcmp(now, kSharpQuant, sizeof(kSharpQuant)) == 0;
	rfx_message_free(_rfx, m);
	(void)rfx_context_reset(_rfx, (UINT32)_width, (UINT32)_height);
	MRDP_INFO("RemoteFX: %s detail", sharp ? "full" : "standard");
}

- (void)dealloc
{
	if (_rfx)
		rfx_context_free(_rfx);
	if (_stream)
		Stream_Free(_stream, TRUE);
	free(_shadow);
}

- (BOOL)usingHardware
{
	return NO;
}

- (const char *)codecName
{
	return _progressive ? "RemoteFX Progressive" : "RemoteFX";
}

- (BOOL)encode:(CVPixelBufferRef)pixelBuffer captureNs:(uint64_t)captureNs keyframe:(BOOL)forceKeyframe
{
	if (_invalid || !pixelBuffer)
		return NO;
	if (CVPixelBufferGetPixelFormatType(pixelBuffer) != kCVPixelFormatType_32BGRA ||
	    (int)CVPixelBufferGetWidth(pixelBuffer) != _width ||
	    (int)CVPixelBufferGetHeight(pixelBuffer) != _height)
	{
		MRDP_ERR("RemoteFX: unexpected frame %zux%zu (want %dx%d BGRA)",
		         CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer), _width,
		         _height);
		return NO;
	}

	CVPixelBufferRetain(pixelBuffer);
	const uint64_t submitNs = mrdp_now_ns();
	dispatch_async(_queue, ^{
		MRDPEncodedFrame *out = nil;
		if (!self->_invalid)
			out = [self encodeNow:pixelBuffer keyframe:forceKeyframe];
		if (out)
		{
			out.captureNs = captureNs;
			out.submitNs = submitNs;
			out.encodedNs = mrdp_now_ns();
			void (^cb)(MRDPEncodedFrame *) = self.onEncoded;
			if (cb)
				cb(out);
		}
		else
		{
			void (^cb)(void) = self.onDropped;
			if (cb)
				cb();
		}
		CVPixelBufferRelease(pixelBuffer);
	});
	return YES;
}

static inline BOOL tile_changed(const uint8_t *cur, size_t curStride, const uint8_t *prev,
                                size_t prevStride, int x, int y, int w, int h)
{
	const size_t bytes = (size_t)w * 4;
	for (int row = 0; row < h; row++)
	{
		if (memcmp(cur + (size_t)(y + row) * curStride + (size_t)x * 4,
		           prev + (size_t)(y + row) * prevStride + (size_t)x * 4, bytes) != 0)
			return YES;
	}
	return NO;
}

size_t mrdp_changed_tiles(const uint8_t *cur, size_t curStride, const uint8_t *prev,
                          size_t prevStride, int width, int height, int *rects, size_t max)
{
	size_t n = 0;
	BOOL overflow = NO;
	int minX = width, minY = height, maxX = 0, maxY = 0;
	for (int ty = 0; ty < height; ty += 64)
	{
		const int th = MIN(64, height - ty);
		int runStart = -1;
		for (int tx = 0; tx <= width; tx += 64)
		{
			const BOOL changed =
			    tx < width && tile_changed(cur, curStride, prev, prevStride, tx, ty, MIN(64, width - tx), th);
			if (changed && runStart < 0)
				runStart = tx;
			if (!changed && runStart >= 0)
			{
				const int runEnd = MIN(tx, width);
				minX = MIN(minX, runStart);
				minY = MIN(minY, ty);
				maxX = MAX(maxX, runEnd);
				maxY = MAX(maxY, ty + th);
				if (n < max)
				{
					rects[n * 4 + 0] = runStart;
					rects[n * 4 + 1] = ty;
					rects[n * 4 + 2] = runEnd - runStart;
					rects[n * 4 + 3] = th;
					n++;
				}
				else
					overflow = YES;
				runStart = -1;
			}
		}
	}
	if (overflow && max > 0)
	{
		rects[0] = minX;
		rects[1] = minY;
		rects[2] = maxX - minX;
		rects[3] = maxY - minY;
		return 1;
	}
	return n;
}

static void copy_rect(uint8_t *dst, size_t dstStride, const uint8_t *src, size_t srcStride,
                      const RFX_RECT *r)
{
	const size_t bytes = (size_t)r->width * 4;
	for (int row = 0; row < r->height; row++)
		memcpy(dst + (size_t)(r->y + row) * dstStride + (size_t)r->x * 4,
		       src + (size_t)(r->y + row) * srcStride + (size_t)r->x * 4, bytes);
}

// Encoder queue only.
- (MRDPEncodedFrame *)encodeNow:(CVPixelBufferRef)pixelBuffer keyframe:(BOOL)keyframe
{
	if (CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
		return nil;
	const uint8_t *base = CVPixelBufferGetBaseAddress(pixelBuffer);
	const size_t stride = CVPixelBufferGetBytesPerRow(pixelBuffer);

	RFX_RECT rects[MRDP_RFX_MAX_RECTS];
	size_t count = 0;
	const BOOL full = keyframe || !_haveShadow;
	if (!full)
	{
		int r[MRDP_RFX_MAX_RECTS * 4];
		count = mrdp_changed_tiles(base, stride, _shadow, _shadowStride, _width, _height, r,
		                           MRDP_RFX_MAX_RECTS);
		for (size_t i = 0; i < count; i++)
			rects[i] = (RFX_RECT){ (UINT16)r[i * 4], (UINT16)r[i * 4 + 1], (UINT16)r[i * 4 + 2],
				                   (UINT16)r[i * 4 + 3] };
	}
	else
	{
		rects[0] = (RFX_RECT){ 0, 0, (UINT16)_width, (UINT16)_height };
		count = 1;
		// A full picture also carries the stream headers again, in case the
		// client made a new surface (and a new decoder) since the last ones.
		// Progressive messages carry them every time, and a reset would take
		// the frame index back to 0 (see stamp_progressive_frame).
		if (!_progressive)
			(void)rfx_context_reset(_rfx, (UINT32)_width, (UINT32)_height);
	}
	// Exactly what is sent goes into the shadow, read once from the capture.
	for (size_t i = 0; i < count; i++)
		copy_rect(_shadow, _shadowStride, base, stride, &rects[i]);
	CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
	_haveShadow = YES;

	if (count == 0)
	{
		// Nothing changed. Send the first tile anyway: the client acknowledges
		// every frame, and the flow control counts on that.
		rects[0] = (RFX_RECT){ 0, 0, (UINT16)MIN(64, _width), (UINT16)MIN(64, _height) };
		count = 1;
	}

	Stream_ResetPosition(_stream);
	BOOL ok = NO;
	if (_progressive)
	{
		RFX_MESSAGE *message = rfx_encode_message(_rfx, rects, count, _shadow, (UINT32)_width,
		                                          (UINT32)_height, (UINT32)_shadowStride);
		if (message)
		{
			ok = rfx_write_message_progressive_simple(_rfx, _stream, message) &&
			     stamp_progressive_frame(_stream);
			rfx_message_free(_rfx, message);
		}
	}
	else
		ok = rfx_compose_message(_rfx, _stream, rects, count, _shadow, (UINT32)_width,
		                         (UINT32)_height, (UINT32)_shadowStride);
	if (!ok || Stream_GetPosition(_stream) == 0)
	{
		MRDP_ERR("%s encoding failed", self.codecName);
		_haveShadow = NO; // the client may lack those tiles: send all next time
		return nil;
	}
	MRDPEncodedFrame *out = [MRDPEncodedFrame new];
	out.annexB = [NSData dataWithBytes:Stream_Buffer(_stream) length:Stream_GetPosition(_stream)];
	out.keyframe = full;
	out.remoteFX = YES;
	out.progressive = _progressive;
	return out;
}

- (void)invalidate
{
	_invalid = YES;
	self.onEncoded = nil;
	self.onDropped = nil;
}

@end
