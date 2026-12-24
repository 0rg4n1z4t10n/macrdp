// macrdp: the low-latency video encoder of the macrdp viewer's protocol.

#import "viewerencoder.h"

#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>

#include "encoder.h"
#include "log.h"

const char* mrdp_codec_name(int codec)
{
	switch (codec)
	{
		case CODEC_HEVC444:
			return "HEVC 4:4:4";
		case CODEC_HEVC:
			return "HEVC 4:2:0";
		case CODEC_H264:
			return "H.264 4:2:0";
		default:
			return "auto";
	}
}

@implementation MRDPViewerPicture
@end

@implementation MRDPViewerEncoder
{
	VTCompressionSessionRef _session;
	VTPixelTransferSessionRef _transfer;
	CVPixelBufferPoolRef _pool;
	OSType _inputFormat;
	int _kbps, _current;
}

- (instancetype)initWithCodec:(int)codec
                        width:(int)width
                       height:(int)height
                          fps:(int)fps
                  bitrateKbps:(int)kbps
{
	if (!(self = [super init]))
		return nil;
	_codec = codec;
	_width = width;
	_height = height;
	_kbps = _current = kbps;
	const CMVideoCodecType type = codec == CODEC_H264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC;
	_inputFormat = codec == CODEC_HEVC444 ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
	                                      : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
	_wantsBGRA = codec == CODEC_HEVC444;

	NSDictionary* spec = @{
		(__bridge NSString*)kVTVideoEncoderSpecification_EnableLowLatencyRateControl : @YES,
		(__bridge NSString*)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES,
	};
	NSDictionary* source = @{
		(__bridge NSString*)kCVPixelBufferPixelFormatTypeKey : @(_inputFormat),
		(__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey : @{},
	};
	OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault, width, height, type,
	                                         (__bridge CFDictionaryRef)spec,
	                                         (__bridge CFDictionaryRef)source, kCFAllocatorDefault,
	                                         NULL, NULL, &_session);
	if (st != noErr)
	{
		MRDP_INFO("viewer: no low-latency hardware %s encoder for %dx%d (%d)", mrdp_codec_name(codec),
		          width, height, (int)st);
		_session = NULL;
		return nil;
	}

#define SET(key, value) VTSessionSetProperty(_session, key, (__bridge CFTypeRef)(value))
	SET(kVTCompressionPropertyKey_RealTime, @YES);
	SET(kVTCompressionPropertyKey_AllowFrameReordering, @NO);
	SET(kVTCompressionPropertyKey_MaxKeyFrameInterval, @(fps * 600));
	SET(kVTCompressionPropertyKey_ExpectedFrameRate, @(fps));
	SET(kVTCompressionPropertyKey_AverageBitRate, @(kbps * 1000));
	SET(kVTCompressionPropertyKey_DataRateLimits, (@[ @(kbps * 1000 / 8 * 4), @1 ]));
	SET(kVTCompressionPropertyKey_ColorPrimaries,
	    (__bridge NSString*)kCVImageBufferColorPrimaries_ITU_R_709_2);
	SET(kVTCompressionPropertyKey_TransferFunction,
	    (__bridge NSString*)kCVImageBufferTransferFunction_ITU_R_709_2);
	SET(kVTCompressionPropertyKey_YCbCrMatrix,
	    (__bridge NSString*)kCVImageBufferYCbCrMatrix_ITU_R_709_2);
	SET(CFSTR("PrioritizeEncodingSpeedOverQuality"), @YES);
	SET(CFSTR("MaximizePowerEfficiency"), @NO);
	OSStatus profile = noErr;
	if (codec == CODEC_H264)
		profile = SET(kVTCompressionPropertyKey_ProfileLevel,
		              (__bridge NSString*)kVTProfileLevel_H264_High_AutoLevel);
	else if (codec == CODEC_HEVC444)
		profile = SET(kVTCompressionPropertyKey_ProfileLevel, @"HEVC_Main444_AutoLevel");
	else
		profile = SET(kVTCompressionPropertyKey_ProfileLevel,
		              (__bridge NSString*)kVTProfileLevel_HEVC_Main_AutoLevel);
#undef SET
	if (profile != noErr && codec == CODEC_HEVC444)
	{
		MRDP_INFO("viewer: the encoder has no HEVC 4:4:4 profile (%d)", (int)profile);
		[self invalidate];
		return nil;
	}

	CFBooleanRef hw = NULL;
	_usingHardware = YES;
	if (VTSessionCopyProperty(_session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
	                          kCFAllocatorDefault, &hw) == noErr &&
	    hw)
	{
		_usingHardware = CFBooleanGetValue(hw);
		CFRelease(hw);
	}
	VTCompressionSessionPrepareToEncodeFrames(_session);
	return self;
}

- (void)limitKbps:(int)limit
{
	const int kbps = limit > 0 ? MAX(MIN(limit, _kbps), 1000) : _kbps;
	// Small changes are not worth unsettling the encoder's rate control.
	if (!_session || (abs(kbps - _current) < _current / 8 && kbps != _kbps) || kbps == _current)
		return;
	_current = kbps;
	VTSessionSetProperty(_session, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef) @(kbps * 1000));
	VTSessionSetProperty(_session, kVTCompressionPropertyKey_DataRateLimits,
	                     (__bridge CFTypeRef)(@[ @(kbps * 1000 / 8 * 4), @1 ]));
}

- (void)dealloc
{
	[self invalidate];
}

- (void)invalidate
{
	if (_session)
	{
		VTCompressionSessionCompleteFrames(_session, kCMTimeInvalid);
		VTCompressionSessionInvalidate(_session);
		CFRelease(_session);
		_session = NULL;
	}
	if (_transfer)
	{
		VTPixelTransferSessionInvalidate(_transfer);
		CFRelease(_transfer);
		_transfer = NULL;
	}
	if (_pool)
	{
		CVPixelBufferPoolRelease(_pool);
		_pool = NULL;
	}
}

// BGRA to the encoder's YCbCr (4:4:4 here), full range, BT.709.
- (CVPixelBufferRef)convert:(CVPixelBufferRef)bgra CF_RETURNS_RETAINED
{
	if (!_transfer)
	{
		if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &_transfer) != noErr)
		{
			_transfer = NULL;
			return NULL;
		}
		VTSessionSetProperty(_transfer, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
		                     kCVImageBufferYCbCrMatrix_ITU_R_709_2);
		NSDictionary* attrs = @{
			(id)kCVPixelBufferPixelFormatTypeKey : @(_inputFormat),
			(id)kCVPixelBufferWidthKey : @(_width),
			(id)kCVPixelBufferHeightKey : @(_height),
			(id)kCVPixelBufferIOSurfacePropertiesKey : @{},
		};
		if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs,
		                            &_pool) != kCVReturnSuccess)
			_pool = NULL;
	}
	CVPixelBufferRef out = NULL;
	if (!_pool || CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &out) != kCVReturnSuccess)
		return NULL;
	CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
	                      kCVAttachmentMode_ShouldPropagate);
	if (VTPixelTransferSessionTransferImage(_transfer, bgra, out) != noErr)
	{
		CVPixelBufferRelease(out);
		return NULL;
	}
	return out;
}

static NSArray<NSData*>* parameter_sets(CMFormatDescriptionRef fmt, BOOL hevc)
{
	NSMutableArray* sets = [NSMutableArray array];
	size_t count = 0;
	OSStatus st = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, NULL, NULL, &count, NULL)
	                   : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, &count, NULL);
	if (st != noErr)
		return nil;
	for (size_t i = 0; i < count; i++)
	{
		const uint8_t* p = NULL;
		size_t n = 0;
		st = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &p, &n, NULL, NULL)
		          : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &p, &n, NULL, NULL);
		if (st != noErr || !p)
			return nil;
		[sets addObject:[NSData dataWithBytes:p length:n]];
	}
	return sets;
}

- (BOOL)encode:(CVPixelBufferRef)frame
       picture:(MRDPViewerPicture*)picture
      keyframe:(BOOL)keyframe
    completion:(void (^)(MRDPViewerPicture* done))completion
{
	if (!_session)
		return NO;
	CVPixelBufferRef converted = NULL;
	if (CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA)
	{
		converted = [self convert:frame];
		if (!converted)
			return NO;
		frame = converted;
	}
	picture.submitNs = mrdp_now_ns();
	const CMTime pts = CMTimeMake((int64_t)(picture.submitNs / 1000), 1000000);
	NSDictionary* props =
	    keyframe ? @{(__bridge NSString*)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
	const BOOL hevc = _codec != CODEC_H264;
	OSStatus st = VTCompressionSessionEncodeFrameWithOutputHandler(
	    _session, frame, pts, kCMTimeInvalid, (__bridge CFDictionaryRef)props, NULL,
	    ^(OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
		    if (status != noErr || !sample || (flags & kVTEncodeInfo_FrameDropped))
		    {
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
		    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
		    const size_t total = block ? CMBlockBufferGetDataLength(block) : 0;
		    NSMutableData* data = [NSMutableData dataWithLength:total];
		    if (!total || CMBlockBufferCopyDataBytes(block, 0, total, data.mutableBytes) != kCMBlockBufferNoErr)
		    {
			    completion(nil);
			    return;
		    }
		    picture.data = data;
		    picture.keyframe = key;
		    if (key)
			    picture.parameterSets = parameter_sets(CMSampleBufferGetFormatDescription(sample), hevc);
		    picture.encodedNs = mrdp_now_ns();
		    completion((key && !picture.parameterSets) ? nil : picture);
	    });
	if (converted)
		CVPixelBufferRelease(converted);
	return st == noErr;
}

@end
