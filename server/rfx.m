// macrdp: RemoteFX encoding on the CPU, as RDPGFX CAPROGRESSIVE (the default)
// or CAVIDEO.

#import "rfx.h"

#include <freerdp/codec/color.h>
#include <freerdp/codec/progressive.h>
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
	PROGRESSIVE_CONTEXT *_progressiveCtx;
	dispatch_queue_t _queue;
	CVPixelBufferRef _prev; // the last frame encoded, encoder queue only
	BOOL _invalid;
}
@end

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
	if (progressive)
	{
		// Every message carries its own sync and context blocks and whole
		// ("simple") tiles, so the client needs no earlier state but the
		// surface's tiles.
		_progressiveCtx = progressive_context_new(TRUE);
		if (!_progressiveCtx)
			return nil;
		_queue = dispatch_queue_create("macrdp.rfx", DISPATCH_QUEUE_SERIAL);
		return self;
	}
	_rfx = rfx_context_new_ex(TRUE, 0);
	if (!_rfx)
		return nil;
	// The graphics pipeline's RemoteFX uses RLGR1 (MS-RDPEGFX 2.2.4.1).
	if (!rfx_context_set_mode(_rfx, RLGR1) || !rfx_context_reset(_rfx, (UINT32)width, (UINT32)height))
	{
		rfx_context_free(_rfx);
		_rfx = NULL;
		return nil;
	}
	rfx_context_set_pixel_format(_rfx, PIXEL_FORMAT_BGRX32);
	_queue = dispatch_queue_create("macrdp.rfx", DISPATCH_QUEUE_SERIAL);
	return self;
}

- (void)dealloc
{
	if (_rfx)
		rfx_context_free(_rfx);
	if (_progressiveCtx)
		progressive_context_free(_progressiveCtx);
	if (_prev)
		CVPixelBufferRelease(_prev);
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

// Encoder queue only.
- (MRDPEncodedFrame *)encodeNow:(CVPixelBufferRef)pixelBuffer keyframe:(BOOL)keyframe
{
	if (CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
		return nil;
	const BYTE *base = CVPixelBufferGetBaseAddress(pixelBuffer);
	const size_t stride = CVPixelBufferGetBytesPerRow(pixelBuffer);

	RFX_RECT rects[MRDP_RFX_MAX_RECTS];
	size_t count = 0;
	if (!keyframe && _prev && CVPixelBufferLockBaseAddress(_prev, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess)
	{
		int r[MRDP_RFX_MAX_RECTS * 4];
		count = mrdp_changed_tiles(base, stride, CVPixelBufferGetBaseAddress(_prev),
		                           CVPixelBufferGetBytesPerRow(_prev), _width, _height, r,
		                           MRDP_RFX_MAX_RECTS);
		for (size_t i = 0; i < count; i++)
			rects[i] = (RFX_RECT){ (UINT16)r[i * 4], (UINT16)r[i * 4 + 1], (UINT16)r[i * 4 + 2],
				                   (UINT16)r[i * 4 + 3] };
		CVPixelBufferUnlockBaseAddress(_prev, kCVPixelBufferLock_ReadOnly);
	}
	else
	{
		rects[0] = (RFX_RECT){ 0, 0, (UINT16)_width, (UINT16)_height };
		count = 1;
		// A full picture also carries the stream headers again, in case the
		// client made a new surface (and a new decoder) since the last ones.
		if (_rfx)
			(void)rfx_context_reset(_rfx, (UINT32)_width, (UINT32)_height);
	}

	if (count == 0)
	{
		// Nothing changed. Send the first tile anyway: the client acknowledges
		// every frame, and the flow control counts on that.
		rects[0] = (RFX_RECT){ 0, 0, (UINT16)MIN(64, _width), (UINT16)MIN(64, _height) };
		count = 1;
	}

	MRDPEncodedFrame *out = nil;
	if (_progressiveCtx)
	{
		REGION16 region;
		region16_init(&region);
		BOOL ok = YES;
		for (size_t i = 0; i < count && ok; i++)
		{
			const RECTANGLE_16 r = { rects[i].x, rects[i].y, (UINT16)(rects[i].x + rects[i].width),
				                     (UINT16)(rects[i].y + rects[i].height) };
			ok = region16_union_rect(&region, &region, &r);
		}
		BYTE *data = NULL;
		UINT32 length = 0;
		const int rc = ok ? progressive_compress(_progressiveCtx, base, (UINT32)(stride * (size_t)_height),
		                                         PIXEL_FORMAT_BGRX32, (UINT32)_width, (UINT32)_height,
		                                         (UINT32)stride, &region, &data, &length)
		                  : -1;
		region16_uninit(&region);
		if (rc > 0 && data && length)
		{
			out = [MRDPEncodedFrame new];
			out.annexB = [NSData dataWithBytes:data length:length];
			out.keyframe = keyframe;
			out.remoteFX = YES;
			out.progressive = YES;
		}
		else
			MRDP_ERR("RemoteFX Progressive encoding failed (%d)", rc);
		CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
		if (out)
		{
			CVPixelBufferRetain(pixelBuffer);
			if (_prev)
				CVPixelBufferRelease(_prev);
			_prev = pixelBuffer;
		}
		return out;
	}
	wStream *s = Stream_New(NULL, 64 * 1024);
	if (s && rfx_compose_message(_rfx, s, rects, count, base, (UINT32)_width, (UINT32)_height,
	                             (UINT32)stride))
	{
		out = [MRDPEncodedFrame new];
		out.annexB = [NSData dataWithBytes:Stream_Buffer(s) length:Stream_GetPosition(s)];
		out.keyframe = keyframe;
		out.remoteFX = YES;
	}
	else
		MRDP_ERR("RemoteFX encoding failed");
	if (s)
		Stream_Free(s, TRUE);
	CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

	if (out)
	{
		CVPixelBufferRetain(pixelBuffer);
		if (_prev)
			CVPixelBufferRelease(_prev);
		_prev = pixelBuffer;
	}
	return out;
}

- (void)invalidate
{
	_invalid = YES;
	self.onEncoded = nil;
	self.onDropped = nil;
}

@end
