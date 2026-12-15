// macrdp: hardware H.264 encoding with VideoToolbox.

#import "encoder.h"

#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>

#include "log.h"

uint64_t mrdp_now_ns(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

@implementation MRDPEncodedFrame
@end

@interface MRDPEncoder ()
{
	VTCompressionSessionRef _session;
	int _fps;
	// BGRA pictures (taken for exact still pictures) are converted to the
	// same 4:2:0 that ScreenCaptureKit makes: full range, BT.709.
	VTPixelTransferSessionRef _transfer;
	CVPixelBufferPoolRef _yuvPool;
}
@end

static void append_start_code(NSMutableData *out)
{
	static const uint8_t sc[4] = { 0, 0, 0, 1 };
	[out appendBytes:sc length:sizeof(sc)];
}

static NSData *to_annexb(CMSampleBufferRef sample, BOOL keyframe)
{
	CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sample);
	CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
	if (!fmt || !block)
		return nil;

	int nalHeaderLength = 4;
	size_t paramCount = 0;
	if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, &paramCount,
	                                                       &nalHeaderLength) != noErr)
		return nil;

	const size_t total = CMBlockBufferGetDataLength(block);
	NSMutableData *out = [NSMutableData dataWithCapacity:total + 256];

	if (keyframe)
	{
		for (size_t i = 0; i < paramCount; i++)
		{
			const uint8_t *ps = NULL;
			size_t psLen = 0;
			if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ps, &psLen, NULL,
			                                                       NULL) == noErr)
			{
				append_start_code(out);
				[out appendBytes:ps length:psLen];
			}
		}
	}

	char *base = NULL;
	size_t contiguous = 0;
	NSMutableData *copy = nil;
	if ((CMBlockBufferGetDataPointer(block, 0, &contiguous, NULL, &base) != kCMBlockBufferNoErr) ||
	    (contiguous < total))
	{
		copy = [NSMutableData dataWithLength:total];
		if (CMBlockBufferCopyDataBytes(block, 0, total, copy.mutableBytes) != kCMBlockBufferNoErr)
			return nil;
		base = copy.mutableBytes;
	}

	size_t offset = 0;
	while (offset + (size_t)nalHeaderLength <= total)
	{
		uint32_t nalLen = 0;
		for (int i = 0; i < nalHeaderLength; i++)
			nalLen = (nalLen << 8) | (uint8_t)base[offset + (size_t)i];
		offset += (size_t)nalHeaderLength;
		if (offset + nalLen > total)
			break;
		append_start_code(out);
		[out appendBytes:base + offset length:nalLen];
		offset += nalLen;
	}
	return out;
}

@implementation MRDPEncoder

- (instancetype)initWithWidth:(int)width
                       height:(int)height
                          fps:(int)fps
                  bitrateKbps:(int)bitrateKbps
{
	if (!(self = [super init]))
		return nil;
	_width = width;
	_height = height;
	_fps = fps;

	NSDictionary *spec = @{
		(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl : @YES,
		(__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder :
		    @YES,
	};
	NSDictionary *source = @{
		(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{},
	};

	OSStatus st = VTCompressionSessionCreate(
	    kCFAllocatorDefault, width, height, kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec,
	    (__bridge CFDictionaryRef)source, kCFAllocatorDefault, NULL, NULL, &_session);
	if (st != noErr)
	{
		MRDP_INFO("hardware encoder unavailable (%d), trying any encoder", (int)st);
		spec = @{
			(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl : @YES,
		};
		st = VTCompressionSessionCreate(kCFAllocatorDefault, width, height, kCMVideoCodecType_H264,
		                                (__bridge CFDictionaryRef)spec,
		                                (__bridge CFDictionaryRef)source, kCFAllocatorDefault,
		                                NULL, NULL, &_session);
	}
	if (st != noErr)
	{
		MRDP_ERR("VTCompressionSessionCreate failed: %d", (int)st);
		return nil;
	}

#define SET(key, value)                                                                        \
	do                                                                                         \
	{                                                                                          \
		OSStatus s_ = VTSessionSetProperty(_session, key, (__bridge CFTypeRef)(value));        \
		if (s_ != noErr)                                                                       \
			MRDP_INFO("encoder property %s not set (%d)",                                     \
			          [(__bridge NSString *)key UTF8String], (int)s_);                         \
	} while (0)

	SET(kVTCompressionPropertyKey_RealTime, @YES);
	SET(kVTCompressionPropertyKey_AllowFrameReordering, @NO);
	SET(kVTCompressionPropertyKey_ProfileLevel, (__bridge NSString *)kVTProfileLevel_H264_High_AutoLevel);
	SET(kVTCompressionPropertyKey_H264EntropyMode, (__bridge NSString *)kVTH264EntropyMode_CABAC);
	// Keyframes only when a client asks for one; a periodic one every 10
	// minutes keeps any decoder that lost track from staying broken.
	SET(kVTCompressionPropertyKey_MaxKeyFrameInterval, @(fps * 600));
	SET(kVTCompressionPropertyKey_ExpectedFrameRate, @(fps));
	SET(kVTCompressionPropertyKey_AverageBitRate, @(bitrateKbps * 1000));
	// Allow short bursts (a whole screen changing) up to 4x the average.
	SET(kVTCompressionPropertyKey_DataRateLimits,
	    (@[ @(bitrateKbps * 1000 / 8 * 4), @1 ]));
	SET(kVTCompressionPropertyKey_ColorPrimaries,
	    (__bridge NSString *)kCVImageBufferColorPrimaries_ITU_R_709_2);
	SET(kVTCompressionPropertyKey_TransferFunction,
	    (__bridge NSString *)kCVImageBufferTransferFunction_ITU_R_709_2);
	SET(kVTCompressionPropertyKey_YCbCrMatrix,
	    (__bridge NSString *)kCVImageBufferYCbCrMatrix_ITU_R_709_2);
#undef SET

	CFBooleanRef hw = NULL;
	if (VTSessionCopyProperty(_session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
	                          kCFAllocatorDefault, &hw) == noErr &&
	    hw)
	{
		_usingHardware = CFBooleanGetValue(hw);
		CFRelease(hw);
	}
	else
		_usingHardware = YES; // creation with RequireHardware succeeded, or unknown

	VTCompressionSessionPrepareToEncodeFrames(_session);
	MRDP_INFO("encoder ready: H.264 %dx%d @%d fps, %d kbps", width, height, fps, bitrateKbps);
	return self;
}

- (void)dealloc
{
	[self invalidate];
}

- (void)invalidate
{
	if (_transfer)
	{
		VTPixelTransferSessionInvalidate(_transfer);
		CFRelease(_transfer);
		_transfer = NULL;
	}
	if (_yuvPool)
	{
		CVPixelBufferPoolRelease(_yuvPool);
		_yuvPool = NULL;
	}
	if (_session)
	{
		VTCompressionSessionCompleteFrames(_session, kCMTimeInvalid);
		VTCompressionSessionInvalidate(_session);
		CFRelease(_session);
		_session = NULL;
	}
}

- (const char *)codecName
{
	return "AVC420";
}

- (BOOL)encode:(CVPixelBufferRef)pixelBuffer captureNs:(uint64_t)captureNs keyframe:(BOOL)forceKeyframe
{
	void (^onEncoded)(MRDPEncodedFrame *) = self.onEncoded;
	void (^onDropped)(void) = self.onDropped;
	return [self encode:pixelBuffer
	          captureNs:captureNs
	           keyframe:forceKeyframe
	         completion:^(MRDPEncodedFrame *frame) {
		         if (frame)
		         {
			         if (onEncoded)
				         onEncoded(frame);
		         }
		         else if (onDropped)
			         onDropped();
	         }];
}

- (BOOL)encode:(CVPixelBufferRef)pixelBuffer
     captureNs:(uint64_t)captureNs
      keyframe:(BOOL)forceKeyframe
    completion:(MRDPEncodeCompletion)completion
{
	if (!_session)
		return NO;

	CVPixelBufferRef converted = NULL;
	if (CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA)
	{
		converted = [self convert:pixelBuffer];
		if (!converted)
			return NO;
		pixelBuffer = converted;
	}

	const uint64_t submitNs = mrdp_now_ns();
	// Timestamps in microseconds of real time: the encoder's rate control
	// sees the true spacing between frames.
	const CMTime pts = CMTimeMake((int64_t)(captureNs / 1000), 1000000);
	NSDictionary *props = forceKeyframe
	                          ? @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES}
	                          : nil;

	OSStatus st = VTCompressionSessionEncodeFrameWithOutputHandler(
	    _session, pixelBuffer, pts, kCMTimeInvalid, (__bridge CFDictionaryRef)props, NULL,
	    ^(OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
		    if ((status != noErr) || !sample || (flags & kVTEncodeInfo_FrameDropped))
		    {
			    if (status != noErr)
				    MRDP_ERR("encode failed: %d", (int)status);
			    completion(nil);
			    return;
		    }

		    BOOL key = YES;
		    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sample, false);
		    if (atts && CFArrayGetCount(atts) > 0)
		    {
			    CFDictionaryRef a = CFArrayGetValueAtIndex(atts, 0);
			    CFBooleanRef notSync = CFDictionaryGetValue(a, kCMSampleAttachmentKey_NotSync);
			    key = !(notSync && CFBooleanGetValue(notSync));
		    }

		    MRDPEncodedFrame *frame = [MRDPEncodedFrame new];
		    frame.annexB = to_annexb(sample, key);
		    frame.keyframe = key;
		    frame.captureNs = captureNs;
		    frame.submitNs = submitNs;
		    frame.encodedNs = mrdp_now_ns();
		    completion(frame.annexB ? frame : nil);
	    });
	if (converted)
		CVPixelBufferRelease(converted);
	if (st != noErr)
	{
		MRDP_ERR("VTCompressionSessionEncodeFrame failed: %d", (int)st);
		return NO;
	}
	return YES;
}

- (CVPixelBufferRef)convert:(CVPixelBufferRef)bgra CF_RETURNS_RETAINED
{
	const size_t width = CVPixelBufferGetWidth(bgra), height = CVPixelBufferGetHeight(bgra);
	if (!_transfer)
	{
		if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &_transfer) != noErr)
		{
			_transfer = NULL;
			MRDP_ERR("cannot convert pictures for H.264");
			return NULL;
		}
		VTSessionSetProperty(_transfer, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
		                     kCVImageBufferYCbCrMatrix_ITU_R_709_2);
		NSDictionary *attrs = @{
			(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
			(id)kCVPixelBufferWidthKey : @(width),
			(id)kCVPixelBufferHeightKey : @(height),
			(id)kCVPixelBufferIOSurfacePropertiesKey : @{},
		};
		if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs,
		                            &_yuvPool) != kCVReturnSuccess)
		{
			_yuvPool = NULL;
			return NULL;
		}
	}
	CVPixelBufferRef out = NULL;
	if (!_yuvPool ||
	    CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _yuvPool, &out) != kCVReturnSuccess)
		return NULL;
	CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
	                      kCVAttachmentMode_ShouldPropagate);
	if (VTPixelTransferSessionTransferImage(_transfer, bgra, out) != noErr)
	{
		CVPixelBufferRelease(out);
		MRDP_ERR("converting a picture for H.264 failed");
		return NULL;
	}
	return out;
}

@end
