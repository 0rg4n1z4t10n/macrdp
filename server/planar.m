// macrdp: lossless pictures with the Planar codec (see planar.h).

#import "planar.h"

#include <freerdp/codec/color.h>
#include <freerdp/codec/planar.h>

#include "log.h"

struct mrdp_planar
{
	BITMAP_PLANAR_CONTEXT *context;
};

mrdp_planar *mrdp_planar_new(void)
{
	mrdp_planar *p = calloc(1, sizeof(*p));
	if (!p)
		return NULL;
	// Run-length encoded planes, no alpha plane: what Windows servers send.
	p->context =
	    freerdp_bitmap_planar_context_new(PLANAR_FORMAT_HEADER_RLE | PLANAR_FORMAT_HEADER_NA, 64, 64);
	if (!p->context)
	{
		free(p);
		return NULL;
	}
	freerdp_planar_topdown_image(p->context, TRUE);
	return p;
}

void mrdp_planar_free(mrdp_planar *p)
{
	if (!p)
		return;
	freerdp_bitmap_planar_context_free(p->context);
	free(p);
}

static NSData *encode_band(mrdp_planar *p, const uint8_t *base, size_t stride, int x, int y, int w,
                           int h)
{
	if (!freerdp_bitmap_planar_context_reset(p->context, (UINT32)w, (UINT32)h))
		return nil;
	UINT32 size = 0;
	BYTE *data = freerdp_bitmap_compress_planar(p->context, base + (size_t)y * stride + (size_t)x * 4,
	                                            PIXEL_FORMAT_BGRX32, (UINT32)w, (UINT32)h,
	                                            (UINT32)stride, NULL, &size);
	if (!data || size == 0)
	{
		free(data);
		return nil;
	}
	return [NSData dataWithBytesNoCopy:data length:size freeWhenDone:YES];
}

long mrdp_planar_encode_tiles(mrdp_planar *p, const uint8_t *base, size_t stride, int width,
                              int height, const uint8_t *marks, MRDPEncodedFrame *out)
{
	const int tilesX = (width + 63) / 64, tilesY = (height + 63) / 64;
	NSMutableArray<NSData *> *bands = [NSMutableArray array];
	NSMutableData *rects = [NSMutableData data];
	long bytes = 0;
	for (int ty = 0; ty < tilesY; ty++)
	{
		int runStart = -1;
		for (int tx = 0; tx <= tilesX; tx++)
		{
			const BOOL marked = tx < tilesX && marks[ty * tilesX + tx];
			if (marked && runStart < 0)
				runStart = tx;
			if (marked || runStart < 0)
				continue;
			const int x = runStart * 64, y = ty * 64;
			const int w = MIN(tx * 64, width) - x, h = MIN(y + 64, height) - y;
			runStart = -1;
			NSData *band = encode_band(p, base, stride, x, y, w, h);
			if (!band)
			{
				MRDP_ERR("Planar encoding of %dx%d at %d,%d failed", w, h, x, y);
				return -1;
			}
			[bands addObject:band];
			const uint16_t r[4] = { (uint16_t)x, (uint16_t)y, (uint16_t)(x + w), (uint16_t)(y + h) };
			[rects appendBytes:r length:sizeof(r)];
			bytes += (long)band.length;
		}
	}
	out.planarBands = bands;
	out.planarRects = rects;
	out.annexB = [NSData data];
	return bytes;
}

@implementation MRDPPlanarEncoder
{
	dispatch_queue_t _queue;
	mrdp_planar *_planar;
}

- (instancetype)init
{
	if (!(self = [super init]))
		return nil;
	_planar = mrdp_planar_new();
	if (!_planar)
		return nil;
	_queue = dispatch_queue_create("macrdp.planar", DISPATCH_QUEUE_SERIAL);
	return self;
}

- (void)dealloc
{
	mrdp_planar_free(_planar);
}

- (void)encode:(CVPixelBufferRef)pixelBuffer
     captureNs:(uint64_t)captureNs
    completion:(void (^)(MRDPEncodedFrame *frame))completion
{
	CVPixelBufferRetain(pixelBuffer);
	const uint64_t submitNs = mrdp_now_ns();
	dispatch_async(_queue, ^{
		MRDPEncodedFrame *out = nil;
		if (CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA &&
		    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess)
		{
			const int width = (int)CVPixelBufferGetWidth(pixelBuffer);
			const int height = (int)CVPixelBufferGetHeight(pixelBuffer);
			const int tiles = ((width + 63) / 64) * ((height + 63) / 64);
			uint8_t *marks = malloc((size_t)tiles);
			if (marks)
			{
				memset(marks, 1, (size_t)tiles);
				out = [MRDPEncodedFrame new];
				if (mrdp_planar_encode_tiles(self->_planar, CVPixelBufferGetBaseAddress(pixelBuffer),
				                             CVPixelBufferGetBytesPerRow(pixelBuffer), width, height,
				                             marks, out) < 0)
					out = nil;
				free(marks);
			}
			CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
		}
		if (out)
		{
			out.keyframe = YES;
			out.captureNs = captureNs;
			out.submitNs = submitNs;
			out.encodedNs = mrdp_now_ns();
		}
		CVPixelBufferRelease(pixelBuffer);
		completion(out);
	});
}

@end
