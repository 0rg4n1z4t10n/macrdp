// macrdp: RemoteFX encoding on the CPU, as RDPGFX CAPROGRESSIVE (the default)
// or CAVIDEO.

#import "rfx.h"

#include <stdatomic.h>

#include <freerdp/codec/color.h>
#include <freerdp/codec/region.h>
#include <freerdp/codec/rfx.h>
#include <winpr/stream.h>

#include "config.h"
#include "log.h"
#include "planar.h"

// More rectangles than this are merged into their bounding box: each costs
// a little on the wire and in the tile search.
#define MRDP_RFX_MAX_RECTS 128

// Changes of more tiles than this go at standard detail (see rfx.h). 64
// tiles is a 512x512 square, or about a sixth of a phone's picture.
#define MRDP_RFX_FINE_TILES 64

// How often a still screen gets the whole picture again at full detail, or
// losslessly.
#define MRDP_RFX_HEAL_NS (10ull * NSEC_PER_SEC)
#define MRDP_RFX_LOSSLESS_HEAL_NS (30ull * NSEC_PER_SEC)

typedef enum
{
	MRDPPassChanges, // the tiles that changed
	MRDPPassWhole,   // the whole picture (a keyframe)
	MRDPPassStill,   // the screen is still: improve what went at standard detail
	MRDPPassLossless, // the screen is still: the exact pixels of what RemoteFX sent
} MRDPPass;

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
	// The context's quantization table, changed before each message.
	UINT32 *_quants;
	int _tilesX, _tilesY;
	uint8_t *_marks;    // encoder queue: tiles in the message being made
	uint8_t *_standard; // encoder queue: tiles the client has at standard detail
	_Atomic int _standardCount;
	uint8_t *_lossy; // encoder queue: tiles the client has from RemoteFX, not exact
	_Atomic int _lossyCount;
	mrdp_planar *_planar;
	_Atomic uint64_t _lastWholeFineNs;
	_Atomic uint64_t _standardFrames, _fineFrames, _encodeNs, _losslessFrames, _losslessBytes;
}
@end

// Quantization (MS-RDPRFX 2.2.2.1.5): how many low bits of each band are
// dropped, 6 dropping none. The standard table (FreeRDP's and Windows'
// default, 6,6,6,6,7,7,8,8,8,9) drops 2 to 3 bits of the finest detail,
// which smears text; full detail drops none, which is near lossless and
// about twice the size, fine on a local network for what stays on screen.
static const UINT32 kSharpQuant[10] = { 6, 6, 6, 6, 6, 6, 6, 6, 6, 6 };
static const UINT32 kStandardQuant[10] = { 6, 6, 6, 6, 7, 7, 8, 8, 8, 9 };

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
	_tilesX = (width + 63) / 64;
	_tilesY = (height + 63) / 64;
	_marks = calloc((size_t)_tilesX * _tilesY, 1);
	_standard = calloc((size_t)_tilesX * _tilesY, 1);
	_lossy = calloc((size_t)_tilesX * _tilesY, 1);
	_planar = mrdp_planar_new();
	if (!_shadow || !_stream || !_marks || !_standard || !_lossy || !_planar)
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
	if (sharp)
		_quants = (UINT32 *)now; // the context's own table, which outlives the message
	rfx_message_free(_rfx, m);
	(void)rfx_context_reset(_rfx, (UINT32)_width, (UINT32)_height);
	MRDP_INFO("RemoteFX: %s detail", sharp ? "full" : "standard");
	if (sharp)
		MRDP_INFO("RemoteFX: changes over %d tiles go at standard detail until the screen is still",
		          MRDP_RFX_FINE_TILES);
}

- (void)dealloc
{
	if (_rfx)
		rfx_context_free(_rfx);
	if (_stream)
		Stream_Free(_stream, TRUE);
	free(_shadow);
	free(_marks);
	free(_standard);
	free(_lossy);
	mrdp_planar_free(_planar);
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
	return [self submit:pixelBuffer captureNs:captureNs
	               pass:forceKeyframe ? MRDPPassWhole : MRDPPassChanges];
}

- (BOOL)encodeStill:(CVPixelBufferRef)pixelBuffer captureNs:(uint64_t)captureNs
{
	if (_stillPicture == MRDP_STILL_NONE)
		return NO;
	return [self submit:pixelBuffer
	          captureNs:captureNs
	               pass:_stillPicture == MRDP_STILL_LOSSLESS ? MRDPPassLossless : MRDPPassStill];
}

- (BOOL)wantsStillPass
{
	if (_stillPicture == MRDP_STILL_NONE)
		return NO;
	if (_stillPicture == MRDP_STILL_LOSSLESS)
		return atomic_load(&_lossyCount) > 0 ||
		       mrdp_now_ns() - atomic_load(&_lastWholeFineNs) >= MRDP_RFX_LOSSLESS_HEAL_NS;
	if (atomic_load(&_standardCount) > 0)
		return YES;
	return mrdp_now_ns() - atomic_load(&_lastWholeFineNs) >= MRDP_RFX_HEAL_NS;
}

- (uint64_t)losslessFrames
{
	return atomic_load(&_losslessFrames);
}

- (uint64_t)losslessBytes
{
	return atomic_load(&_losslessBytes);
}

- (uint64_t)standardFrames
{
	return atomic_load(&_standardFrames);
}

- (uint64_t)fineFrames
{
	return atomic_load(&_fineFrames);
}

- (uint64_t)encodeNs
{
	return atomic_load(&_encodeNs);
}

- (BOOL)submit:(CVPixelBufferRef)pixelBuffer captureNs:(uint64_t)captureNs pass:(MRDPPass)pass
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
			out = [self encodeNow:pixelBuffer pass:pass];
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

// Rectangles for the marked tiles: one per run of marked tiles in a tile
// row, at most max; with more, the bounding box of them all, whose tiles are
// then all marked. Returns the count.
static size_t rects_from_marks(uint8_t *marks, int tilesX, int tilesY, int width, int height,
                               int *rects, size_t max)
{
	size_t n = 0;
	BOOL overflow = NO;
	int minTX = tilesX, minTY = tilesY, maxTX = -1, maxTY = -1;
	for (int ty = 0; ty < tilesY; ty++)
	{
		int runStart = -1;
		for (int tx = 0; tx <= tilesX; tx++)
		{
			const BOOL marked = tx < tilesX && marks[ty * tilesX + tx];
			if (marked && runStart < 0)
				runStart = tx;
			if (!marked && runStart >= 0)
			{
				minTX = MIN(minTX, runStart);
				maxTX = MAX(maxTX, tx - 1);
				minTY = MIN(minTY, ty);
				maxTY = MAX(maxTY, ty);
				if (n < max)
				{
					const int x = runStart * 64, y = ty * 64;
					rects[n * 4 + 0] = x;
					rects[n * 4 + 1] = y;
					rects[n * 4 + 2] = MIN(tx * 64, width) - x;
					rects[n * 4 + 3] = MIN(y + 64, height) - y;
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
		for (int ty = minTY; ty <= maxTY; ty++)
			memset(marks + ty * tilesX + minTX, 1, (size_t)(maxTX - minTX + 1));
		rects[0] = minTX * 64;
		rects[1] = minTY * 64;
		rects[2] = MIN((maxTX + 1) * 64, width) - rects[0];
		rects[3] = MIN((maxTY + 1) * 64, height) - rects[1];
		return 1;
	}
	return n;
}

size_t mrdp_changed_tiles(const uint8_t *cur, size_t curStride, const uint8_t *prev,
                          size_t prevStride, int width, int height, int *rects, size_t max)
{
	const int tilesX = (width + 63) / 64, tilesY = (height + 63) / 64;
	uint8_t *marks = calloc((size_t)tilesX * tilesY, 1);
	if (!marks)
		return 0;
	for (int ty = 0; ty < tilesY; ty++)
		for (int tx = 0; tx < tilesX; tx++)
			marks[ty * tilesX + tx] =
			    tile_changed(cur, curStride, prev, prevStride, tx * 64, ty * 64,
			                 MIN(64, width - tx * 64), MIN(64, height - ty * 64));
	const size_t n = rects_from_marks(marks, tilesX, tilesY, width, height, rects, max);
	free(marks);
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
- (MRDPEncodedFrame *)encodeNow:(CVPixelBufferRef)pixelBuffer pass:(MRDPPass)pass
{
	if (CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
		return nil;
	const uint64_t startNs = mrdp_now_ns();
	const uint8_t *base = CVPixelBufferGetBaseAddress(pixelBuffer);
	const size_t stride = CVPixelBufferGetBytesPerRow(pixelBuffer);
	const int tiles = _tilesX * _tilesY;

	if (pass == MRDPPassLossless && _haveShadow)
	{
		MRDPEncodedFrame *out = [self losslessNow:base stride:stride startNs:startNs];
		CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
		return out;
	}
	if (pass == MRDPPassLossless)
		pass = MRDPPassWhole;
	BOOL whole = pass == MRDPPassWhole || !_haveShadow;
	if (pass == MRDPPassStill && startNs - atomic_load(&_lastWholeFineNs) >= MRDP_RFX_HEAL_NS)
		whole = YES;
	int marked = 0;
	if (whole)
	{
		memset(_marks, 1, (size_t)tiles);
		marked = tiles;
	}
	else
	{
		for (int ty = 0; ty < _tilesY; ty++)
			for (int tx = 0; tx < _tilesX; tx++)
			{
				const int i = ty * _tilesX + tx;
				const BOOL m = (pass == MRDPPassStill && _standard[i]) ||
				               tile_changed(base, stride, _shadow, _shadowStride, tx * 64, ty * 64,
				                            MIN(64, _width - tx * 64), MIN(64, _height - ty * 64));
				_marks[i] = m;
				marked += m;
			}
	}
	if (marked == 0)
	{
		// Nothing changed. Send the first tile anyway: the client acknowledges
		// every frame, and the flow control counts on that.
		_marks[0] = 1;
		marked = 1;
	}

	int r[MRDP_RFX_MAX_RECTS * 4];
	const size_t count =
	    rects_from_marks(_marks, _tilesX, _tilesY, _width, _height, r, MRDP_RFX_MAX_RECTS);
	RFX_RECT rects[MRDP_RFX_MAX_RECTS];
	for (size_t i = 0; i < count; i++)
		rects[i] = (RFX_RECT){ (UINT16)r[i * 4], (UINT16)r[i * 4 + 1], (UINT16)r[i * 4 + 2],
			                   (UINT16)r[i * 4 + 3] };
	// Exactly what is sent goes into the shadow, read once from the capture.
	for (size_t i = 0; i < count; i++)
		copy_rect(_shadow, _shadowStride, base, stride, &rects[i]);
	CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
	_haveShadow = YES;

	// A full picture also carries the stream headers again, in case the
	// client made a new surface (and a new decoder) since the last ones.
	// Progressive messages carry them every time, and a reset would take the
	// frame index back to 0 (see stamp_progressive_frame).
	if (whole && !_progressive)
		(void)rfx_context_reset(_rfx, (UINT32)_width, (UINT32)_height);

	BOOL fine = !_quants || pass == MRDPPassStill || marked <= MRDP_RFX_FINE_TILES;
	if (_quants && pass != MRDPPassStill && _motionDetail == MRDP_MOTION_FULL)
		fine = YES;
	else if (_quants && pass != MRDPPassStill && _motionDetail == MRDP_MOTION_STANDARD)
		fine = NO;
	if (_quants)
		memcpy(_quants, fine ? kSharpQuant : kStandardQuant, sizeof(kSharpQuant));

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

	// What detail each tile now has on the client.
	int standard = 0, lossy = 0;
	for (int i = 0; i < tiles; i++)
	{
		if (_marks[i])
		{
			_standard[i] = !fine;
			_lossy[i] = 1;
		}
		standard += _standard[i];
		lossy += _lossy[i];
	}
	atomic_store(&_standardCount, standard);
	atomic_store(&_lossyCount, lossy);
	if (whole && fine)
		atomic_store(&_lastWholeFineNs, mrdp_now_ns());
	atomic_fetch_add(fine ? &_fineFrames : &_standardFrames, 1);
	atomic_fetch_add(&_encodeNs, mrdp_now_ns() - startNs);

	MRDPEncodedFrame *out = [MRDPEncodedFrame new];
	out.annexB = [NSData dataWithBytes:Stream_Buffer(_stream) length:Stream_GetPosition(_stream)];
	out.keyframe = whole;
	out.remoteFX = YES;
	out.progressive = _progressive;
	return out;
}

// Encoder queue only, with the picture locked: the exact pixels of every
// tile the client has from RemoteFX, and of those changed since, as Planar
// (or of all of them, every so often).
- (MRDPEncodedFrame *)losslessNow:(const uint8_t *)base stride:(size_t)stride startNs:(uint64_t)startNs
{
	const int tiles = _tilesX * _tilesY;
	const BOOL whole = startNs - atomic_load(&_lastWholeFineNs) >= MRDP_RFX_LOSSLESS_HEAL_NS;
	int marked = 0;
	for (int ty = 0; ty < _tilesY; ty++)
		for (int tx = 0; tx < _tilesX; tx++)
		{
			const int i = ty * _tilesX + tx;
			RFX_RECT r = { (UINT16)(tx * 64), (UINT16)(ty * 64), (UINT16)MIN(64, _width - tx * 64),
				           (UINT16)MIN(64, _height - ty * 64) };
			const BOOL changed =
			    tile_changed(base, stride, _shadow, _shadowStride, r.x, r.y, r.width, r.height);
			if (changed)
				copy_rect(_shadow, _shadowStride, base, stride, &r);
			_marks[i] = whole || changed || _lossy[i];
			marked += _marks[i];
		}
	if (marked == 0)
	{
		_marks[0] = 1; // the client acknowledges every frame: send something
		marked = 1;
	}
	MRDPEncodedFrame *out = [MRDPEncodedFrame new];
	const long bytes =
	    mrdp_planar_encode_tiles(_planar, _shadow, _shadowStride, _width, _height, _marks, out);
	if (bytes < 0)
		return nil;
	for (int i = 0; i < tiles; i++)
	{
		if (_marks[i])
		{
			_lossy[i] = 0;
			_standard[i] = 0;
		}
	}
	atomic_store(&_lossyCount, 0);
	atomic_store(&_standardCount, 0);
	if (whole)
		atomic_store(&_lastWholeFineNs, mrdp_now_ns());
	atomic_fetch_add(&_losslessFrames, 1);
	atomic_fetch_add(&_losslessBytes, (uint64_t)bytes);
	atomic_fetch_add(&_encodeNs, mrdp_now_ns() - startNs);
	out.keyframe = whole;
	return out;
}

- (void)invalidate
{
	_invalid = YES;
	self.onEncoded = nil;
	self.onDropped = nil;
}

@end
