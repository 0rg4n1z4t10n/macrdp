// macrdp: AVC444v2, full colour detail with two H.264 streams.

#import "avc444.h"

#include <os/lock.h>

#include <freerdp/codec/color.h>
#include <freerdp/primitives.h>

#include "h264join.h"
#include "log.h"

// One picture's two halves on their way through the two encoders.
@interface MRDPAVC444Pair : NSObject
{
  @public
	uint64_t seq;
	int remaining; // encoders still to answer
	BOOL failed;
	MRDPEncodedFrame *main;
	MRDPEncodedFrame *aux;
	uint64_t convertNs;
}
@end

@implementation MRDPAVC444Pair
@end

@interface MRDPAVC444Encoder ()
{
	MRDPEncoder *_main;
	MRDPEncoder *_aux;
	CVPixelBufferPoolRef _pool;
	primitives_t *_prims;
	dispatch_queue_t _bands;
	int _bandCount;

	os_unfair_lock _lock;
	uint64_t _nextSeq;  // given to the next submission
	uint64_t _emitSeq;  // the next one to hand on
	NSMutableDictionary<NSNumber *, MRDPAVC444Pair *> *_done; // finished, waiting for order
	mrdp_h264_join *_join; // makes the two outputs one stream
	BOOL _avc420Only;       // the join failed: send the main pictures as AVC420
	BOOL _waitMainKey;      // ... from the next main keyframe on
}
@end

@implementation MRDPAVC444Encoder

@synthesize onEncoded = _onEncoded;
@synthesize onDropped = _onDropped;

- (instancetype)initWithWidth:(int)width
                       height:(int)height
                          fps:(int)fps
                  bitrateKbps:(int)bitrateKbps
{
	if (!(self = [super init]))
		return nil;

	_prims = primitives_get();
	if (!_prims || !_prims->RGBToAVC444YUVv2)
	{
		MRDP_ERR("FreeRDP has no AVC444v2 colour conversion");
		return nil;
	}

	// The second picture holds colour detail only, which is sparse on most
	// screens; half the bit rate is plenty.
	_main = [[MRDPEncoder alloc] initWithWidth:width height:height fps:fps bitrateKbps:bitrateKbps];
	_aux = [[MRDPEncoder alloc] initWithWidth:width
	                                   height:height
	                                      fps:fps
	                              bitrateKbps:MAX(1000, bitrateKbps / 2)];
	if (!_main || !_aux)
		return nil;

	NSDictionary *attrs = @{
		(__bridge NSString *)kCVPixelBufferPixelFormatTypeKey :
		    @(kCVPixelFormatType_420YpCbCr8PlanarFullRange),
		(__bridge NSString *)kCVPixelBufferWidthKey : @(width),
		(__bridge NSString *)kCVPixelBufferHeightKey : @(height),
		(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{},
	};
	if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs,
	                            &_pool) != kCVReturnSuccess)
	{
		MRDP_ERR("cannot create the AVC444 picture pool");
		return nil;
	}

	// The conversion runs in horizontal bands, one per core (up to 8).
	const NSUInteger cores = NSProcessInfo.processInfo.activeProcessorCount;
	_bandCount = (int)MIN(8, MAX(1, cores));
	_bands = dispatch_queue_create("macrdp.avc444", DISPATCH_QUEUE_CONCURRENT);

	_lock = OS_UNFAIR_LOCK_INIT;
	_done = [NSMutableDictionary new];
	_join = mrdp_h264_join_new();
	if (!_join)
		return nil;
	MRDP_INFO("AVC444v2: two %dx%d streams, colour conversion in %d bands", width, height,
	          _bandCount);
	return self;
}

- (void)dealloc
{
	[self invalidate];
	if (_pool)
		CVPixelBufferPoolRelease(_pool);
	mrdp_h264_join_free(_join);
}

- (int)width
{
	return _main.width;
}

- (int)height
{
	return _main.height;
}

- (BOOL)usingHardware
{
	return _main.usingHardware && _aux.usingHardware;
}

- (const char *)codecName
{
	return "AVC444v2";
}

- (void)invalidate
{
	[_main invalidate];
	[_aux invalidate];
}

// Hands finished pairs on in submission order. Called with _lock held.
- (void)emitReadyLocked
{
	for (;;)
	{
		MRDPAVC444Pair *pair = _done[@(_emitSeq)];
		if (!pair)
			return;
		[_done removeObjectForKey:@(_emitSeq)];
		_emitSeq++;

		if (pair->failed)
		{
			// Later pictures may refer to the ones not sent: start over at
			// the next pair of keyframes.
			mrdp_h264_join_reset(_join);
			_waitMainKey = YES;
			if (_onDropped)
				_onDropped();
			continue;
		}
		MRDPEncodedFrame *frame = pair->main;
		frame.encodedNs = MAX(pair->main.encodedNs, pair->aux.encodedNs);
		frame.convertNs = pair->convertNs;
		if (_avc420Only)
		{
			// The main stream alone is valid AVC420 from a keyframe on.
			if (_waitMainKey && !frame.keyframe)
			{
				if (_onDropped)
					_onDropped();
				continue;
			}
			_waitMainKey = NO;
			if (_onEncoded)
				_onEncoded(frame);
			continue;
		}

		uint8_t *mainOut = NULL, *auxOut = NULL;
		size_t mainLen = 0, auxLen = 0;
		bool key = false;
		const char *error = NULL;
		const mrdp_join_result r = mrdp_h264_join_pair(
		    _join, pair->main.annexB.bytes, pair->main.annexB.length, pair->aux.annexB.bytes,
		    pair->aux.annexB.length, &mainOut, &mainLen, &auxOut, &auxLen, &key, &error);
		if (r != MRDP_JOIN_OK)
		{
			if (r == MRDP_JOIN_ERROR)
			{
				MRDP_ERR("AVC444: cannot join the two streams (%s); sending AVC420",
				         error ? error : "unknown");
				_avc420Only = YES;
				_waitMainKey = YES;
			}
			if (_onDropped)
				_onDropped();
			continue;
		}
		frame.annexB = [NSData dataWithBytesNoCopy:mainOut length:mainLen freeWhenDone:YES];
		frame.auxAnnexB = [NSData dataWithBytesNoCopy:auxOut length:auxLen freeWhenDone:YES];
		frame.keyframe = key;
		if (_onEncoded)
			_onEncoded(frame);
	}
}

- (void)finish:(MRDPAVC444Pair *)pair isMain:(BOOL)isMain frame:(MRDPEncodedFrame *)frame
{
	os_unfair_lock_lock(&_lock);
	if (!frame)
		pair->failed = YES;
	else if (isMain)
		pair->main = frame;
	else
		pair->aux = frame;
	if (--pair->remaining == 0)
	{
		_done[@(pair->seq)] = pair;
		[self emitReadyLocked];
	}
	os_unfair_lock_unlock(&_lock);
}

// A planar picture's planes (arrays inside a struct, so blocks can copy them).
typedef struct
{
	BYTE *p[3];
	UINT32 s[3];
} mrdp_planes;

static BOOL lock_planes(CVPixelBufferRef pb, mrdp_planes *out)
{
	BYTE **planes = out->p;
	UINT32 *strides = out->s;
	if (CVPixelBufferLockBaseAddress(pb, 0) != kCVReturnSuccess)
		return NO;
	for (size_t i = 0; i < 3; i++)
	{
		planes[i] = CVPixelBufferGetBaseAddressOfPlane(pb, i);
		strides[i] = (UINT32)CVPixelBufferGetBytesPerRowOfPlane(pb, i);
		if (!planes[i])
		{
			CVPixelBufferUnlockBaseAddress(pb, 0);
			return NO;
		}
	}
	return YES;
}

// Fills the two pictures from a BGRA frame.
- (BOOL)convert:(CVPixelBufferRef)src main:(CVPixelBufferRef)mainPb aux:(CVPixelBufferRef)auxPb
{
	if (CVPixelBufferGetPixelFormatType(src) != kCVPixelFormatType_32BGRA)
	{
		MRDP_ERR("AVC444 needs BGRA frames");
		return NO;
	}
	const int width = _main.width;
	const int height = _main.height;
	if ((int)CVPixelBufferGetWidth(src) < width || (int)CVPixelBufferGetHeight(src) < height)
		return NO;

	if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
		return NO;
	mrdp_planes mp, ap;
	BOOL ok = NO;
	if (lock_planes(mainPb, &mp))
	{
		if (lock_planes(auxPb, &ap))
		{
			const BYTE *base = CVPixelBufferGetBaseAddress(src);
			const UINT32 srcStride = (UINT32)CVPixelBufferGetBytesPerRow(src);
			// Bands of whole row pairs, each spanning the full width: the
			// conversion places the right half of the second picture's
			// luma at width / 2 from the band's left edge.
			const int pairs = height / 2;
			const int bands = MIN(_bandCount, MAX(1, pairs));
			primitives_t *prims = _prims;
			__block BOOL failed = NO;
			dispatch_apply((size_t)bands, _bands, ^(size_t b) {
				const int top = (int)(pairs * (int)b / bands) * 2;
				const int bottom = (b + 1 == (size_t)bands) ? height : (int)(pairs * (int)(b + 1) / bands) * 2;
				if (bottom <= top)
					return;
				BYTE *m[3] = { mp.p[0] + (size_t)top * mp.s[0],
					           mp.p[1] + (size_t)(top / 2) * mp.s[1],
					           mp.p[2] + (size_t)(top / 2) * mp.s[2] };
				BYTE *a[3] = { ap.p[0] + (size_t)top * ap.s[0],
					           ap.p[1] + (size_t)(top / 2) * ap.s[1],
					           ap.p[2] + (size_t)(top / 2) * ap.s[2] };
				const prim_size_t roi = { .width = (UINT32)width, .height = (UINT32)(bottom - top) };
				if (prims->RGBToAVC444YUVv2(base + (size_t)top * srcStride, PIXEL_FORMAT_BGRA32,
				                            srcStride, m, mp.s, a, ap.s,
				                            &roi) != PRIMITIVES_SUCCESS)
					failed = YES;
			});
			ok = !failed;
			CVPixelBufferUnlockBaseAddress(auxPb, 0);
		}
		CVPixelBufferUnlockBaseAddress(mainPb, 0);
	}
	CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
	return ok;
}

- (BOOL)encode:(CVPixelBufferRef)pixelBuffer captureNs:(uint64_t)captureNs keyframe:(BOOL)forceKeyframe
{
	CVPixelBufferRef mainPb = NULL, auxPb = NULL;
	if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &mainPb) != kCVReturnSuccess ||
	    CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &auxPb) != kCVReturnSuccess)
	{
		if (mainPb)
			CVPixelBufferRelease(mainPb);
		MRDP_ERR("no free AVC444 picture");
		return NO;
	}

	const uint64_t start = mrdp_now_ns();
	BOOL ok = [self convert:pixelBuffer main:mainPb aux:auxPb];
	const uint64_t convertNs = mrdp_now_ns() - start;
	if (ok)
	{
		// Same colour tags as the 4:2:0 path; they only label the data.
		NSDictionary *tags = @{
			(__bridge NSString *)kCVImageBufferYCbCrMatrixKey :
			    (__bridge NSString *)kCVImageBufferYCbCrMatrix_ITU_R_709_2,
			(__bridge NSString *)kCVImageBufferColorPrimariesKey :
			    (__bridge NSString *)kCVImageBufferColorPrimaries_ITU_R_709_2,
			(__bridge NSString *)kCVImageBufferTransferFunctionKey :
			    (__bridge NSString *)kCVImageBufferTransferFunction_ITU_R_709_2,
		};
		CVBufferSetAttachments(mainPb, (__bridge CFDictionaryRef)tags, kCVAttachmentMode_ShouldPropagate);
		CVBufferSetAttachments(auxPb, (__bridge CFDictionaryRef)tags, kCVAttachmentMode_ShouldPropagate);

		MRDPAVC444Pair *pair = [MRDPAVC444Pair new];
		pair->remaining = 2;
		pair->convertNs = convertNs;
		os_unfair_lock_lock(&_lock);
		pair->seq = _nextSeq++;
		os_unfair_lock_unlock(&_lock);

		__weak MRDPAVC444Encoder *weak = self;
		ok = [_main encode:mainPb
		         captureNs:captureNs
		          keyframe:forceKeyframe
		        completion:^(MRDPEncodedFrame *frame) {
			        [weak finish:pair isMain:YES frame:frame];
		        }];
		if (!ok)
		{
			// Nothing was submitted: give the number back (encode: runs on one
			// queue, so it is still the newest).
			os_unfair_lock_lock(&_lock);
			_nextSeq--;
			os_unfair_lock_unlock(&_lock);
		}
		else if (![_aux encode:auxPb
		              captureNs:captureNs
		               keyframe:forceKeyframe
		             completion:^(MRDPEncodedFrame *frame) {
			             [weak finish:pair isMain:NO frame:frame];
		             }])
		{
			// The main picture is on its way; its answer reports the drop.
			[self finish:pair isMain:NO frame:nil];
		}
	}
	CVPixelBufferRelease(mainPb);
	CVPixelBufferRelease(auxPb);
	return ok;
}

@end
