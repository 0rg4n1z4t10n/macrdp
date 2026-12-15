// macrdp: screen capture with ScreenCaptureKit.

#import "capture.h"

#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <mach/mach_time.h>

#include "encoder.h"
#include "log.h"

static const int64_t kTimeoutNs = 10LL * NSEC_PER_SEC;

BOOL mrdp_capture_has_access(void)
{
	return CGPreflightScreenCaptureAccess();
}

void mrdp_capture_size(CGDirectDisplayID display, int maxWidth, int *width, int *height)
{
	const CGRect bounds = CGDisplayBounds(display);
	CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
	int pw = mode ? (int)CGDisplayModeGetPixelWidth(mode) : (int)bounds.size.width;
	int ph = mode ? (int)CGDisplayModeGetPixelHeight(mode) : (int)bounds.size.height;
	if (mode)
		CGDisplayModeRelease(mode);
	if ((maxWidth > 0) && (pw > maxWidth))
	{
		ph = (int)((double)ph * maxWidth / pw);
		pw = maxWidth;
	}
	// 4:2:0 needs even sizes
	*width = pw & ~1;
	*height = ph & ~1;
}

@interface MRDPCapture () <SCStreamOutput, SCStreamDelegate>
{
	int _maxWidth;
	int _fps;
	dispatch_queue_t _queue;
	SCStream *_stream;
	SCDisplay *_display;
	dispatch_queue_t _audioQueue;
	float *_audioBuffer;
	size_t _audioBufferFrames;
	// Our own copies of the captured frames (see copy_frame).
	CVPixelBufferPoolRef _pool;
	OSType _poolFormat;
	size_t _poolWidth, _poolHeight;
}
@end

@implementation MRDPCapture

- (void)dealloc
{
	free(_audioBuffer);
	if (_pool)
		CVPixelBufferPoolRelease(_pool);
}

// ScreenCaptureKit draws into a pool of only queueDepth surfaces. While the
// encoder keeps frames (a backlog during an animation, the last picture kept
// for a refresh), it can run out; it then skips pictures, and when the
// screen goes still right after, the last picture never comes: the client
// keeps whatever it was shown before (the magnified Dock, a half-open menu).
// Every frame is copied into a buffer of our own, and the surface goes back
// to ScreenCaptureKit at once. The copy costs well under a millisecond.
// Capture queue only.
- (CVPixelBufferRef)copyFrame:(CVPixelBufferRef)src CF_RETURNS_RETAINED
{
	const OSType format = CVPixelBufferGetPixelFormatType(src);
	const size_t width = CVPixelBufferGetWidth(src);
	const size_t height = CVPixelBufferGetHeight(src);
	if (!_pool || format != _poolFormat || width != _poolWidth || height != _poolHeight)
	{
		if (_pool)
			CVPixelBufferPoolRelease(_pool);
		_pool = NULL;
		NSDictionary *attrs = @{
			(id)kCVPixelBufferPixelFormatTypeKey : @(format),
			(id)kCVPixelBufferWidthKey : @(width),
			(id)kCVPixelBufferHeightKey : @(height),
			(id)kCVPixelBufferIOSurfacePropertiesKey : @{},
		};
		if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs,
		                            &_pool) != kCVReturnSuccess)
		{
			_pool = NULL;
			return NULL;
		}
		_poolFormat = format;
		_poolWidth = width;
		_poolHeight = height;
	}
	CVPixelBufferRef dst = NULL;
	if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &dst) != kCVReturnSuccess)
		return NULL;
	if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
	{
		CVPixelBufferRelease(dst);
		return NULL;
	}
	CVPixelBufferLockBaseAddress(dst, 0);
	const size_t planes = CVPixelBufferGetPlaneCount(src);
	for (size_t p = 0; p < (planes ? planes : 1); p++)
	{
		const uint8_t *from = planes ? CVPixelBufferGetBaseAddressOfPlane(src, p)
		                             : CVPixelBufferGetBaseAddress(src);
		uint8_t *to = planes ? CVPixelBufferGetBaseAddressOfPlane(dst, p)
		                     : CVPixelBufferGetBaseAddress(dst);
		const size_t fromStride = planes ? CVPixelBufferGetBytesPerRowOfPlane(src, p)
		                                 : CVPixelBufferGetBytesPerRow(src);
		const size_t toStride = planes ? CVPixelBufferGetBytesPerRowOfPlane(dst, p)
		                               : CVPixelBufferGetBytesPerRow(dst);
		const size_t rows = planes ? CVPixelBufferGetHeightOfPlane(src, p) : height;
		if (fromStride == toStride)
			memcpy(to, from, fromStride * rows);
		else
		{
			const size_t bytes = MIN(fromStride, toStride);
			for (size_t r = 0; r < rows; r++)
				memcpy(to + r * toStride, from + r * fromStride, bytes);
		}
	}
	CVPixelBufferUnlockBaseAddress(dst, 0);
	CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
	CVBufferPropagateAttachments(src, dst);
	return dst;
}

- (instancetype)initWithDisplay:(CGDirectDisplayID)display
                       maxWidth:(int)maxWidth
                            fps:(int)fps
                          queue:(dispatch_queue_t)queue
{
	if (!(self = [super init]))
		return nil;
	_displayID = display;
	_maxWidth = maxWidth;
	_fps = fps;
	_queue = queue;

	__block SCShareableContent *content = nil;
	__block NSError *error = nil;
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[SCShareableContent getShareableContentExcludingDesktopWindows:NO
	                                           onScreenWindowsOnly:YES
	                                             completionHandler:^(SCShareableContent *c, NSError *e) {
		                                             content = c;
		                                             error = e;
		                                             dispatch_semaphore_signal(done);
	                                             }];
	if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, kTimeoutNs)) != 0 || !content)
	{
		MRDP_ERR("cannot list displays: %s",
		         error ? error.localizedDescription.UTF8String : "timed out");
		return nil;
	}
	for (SCDisplay *d in content.displays)
	{
		if (d.displayID == display)
			_display = d;
	}
	if (!_display)
	{
		MRDP_ERR("display %u cannot be captured", display);
		return nil;
	}

	_bounds = CGDisplayBounds(display);
	mrdp_capture_size(display, maxWidth, &_width, &_height);
	return self;
}

- (void)setOutputWidth:(int)width height:(int)height
{
	if (width > 0 && height > 0)
	{
		_width = width & ~1;
		_height = height & ~1;
	}
}

- (BOOL)start
{
	SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:_display excludingWindows:@[]];
	SCStreamConfiguration *cfg = [SCStreamConfiguration new];
	cfg.width = (size_t)_width;
	cfg.height = (size_t)_height;
	if (_capturesBGRA)
		cfg.pixelFormat = kCVPixelFormatType_32BGRA;
	else
	{
		cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
		cfg.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
	}
	cfg.colorSpaceName = kCGColorSpaceSRGB;
	cfg.minimumFrameInterval = CMTimeMake(1, _fps);
	cfg.queueDepth = 6;
	cfg.showsCursor = NO;
	cfg.scalesToFit = YES;
	// A screen of another shape than the frame is centred, with black bars
	// (the session maps the pointer around them), never stretched.
	cfg.preservesAspectRatio = YES;
	if (@available(macOS 14.0, *))
	{
		cfg.captureResolution = SCCaptureResolutionBest;
	}
	if (_capturesAudio)
	{
		cfg.capturesAudio = YES;
		cfg.sampleRate = 48000;
		cfg.channelCount = 2;
		cfg.excludesCurrentProcessAudio = YES;
	}

	_stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
	NSError *err = nil;
	if (![_stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_queue error:&err])
	{
		MRDP_ERR("addStreamOutput: %s", err.localizedDescription.UTF8String);
		return NO;
	}
	if (_capturesAudio)
	{
		_audioQueue = dispatch_queue_create("macrdp.audio", DISPATCH_QUEUE_SERIAL);
		if (![_stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:_audioQueue error:&err])
		{
			// Sound is a nice-to-have: carry on without it.
			MRDP_ERR("cannot capture sound: %s", err.localizedDescription.UTF8String);
		}
	}

	__block NSError *startError = nil;
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[_stream startCaptureWithCompletionHandler:^(NSError *e) {
		startError = e;
		dispatch_semaphore_signal(done);
	}];
	if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, kTimeoutNs)) != 0 || startError)
	{
		MRDP_ERR("cannot start screen capture: %s",
		         startError ? startError.localizedDescription.UTF8String : "timed out");
		return NO;
	}
	MRDP_INFO("capturing display %u at %dx%d, up to %d fps", _displayID, _width, _height, _fps);
	return YES;
}

- (void)stop
{
	SCStream *stream = _stream;
	_stream = nil;
	if (!stream)
		return;
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[stream stopCaptureWithCompletionHandler:^(NSError *e) {
		dispatch_semaphore_signal(done);
	}];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, kTimeoutNs));
}

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
                   ofType:(SCStreamOutputType)type
{
	if (!CMSampleBufferIsValid(sampleBuffer))
		return;
	if (type == SCStreamOutputTypeAudio)
	{
		[self onAudioSample:sampleBuffer];
		return;
	}
	if (type != SCStreamOutputTypeScreen)
		return;

	CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
	if (!attachments || CFArrayGetCount(attachments) < 1)
		return;
	NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachments, 0);
	NSNumber *status = info[SCStreamFrameInfoStatus];
	// Idle frames carry no new picture
	if (!status || status.integerValue != SCFrameStatusComplete)
		return;

	CVPixelBufferRef frame = CMSampleBufferGetImageBuffer(sampleBuffer);
	if (!frame)
		return;

	// SCStreamFrameInfoDisplayTime is mach absolute time; convert to the
	// uptime clock used everywhere else.
	uint64_t displayNs = 0;
	NSNumber *displayTime = info[SCStreamFrameInfoDisplayTime];
	if (displayTime)
	{
		static mach_timebase_info_data_t tb;
		if (tb.denom == 0)
			mach_timebase_info(&tb);
		displayNs = displayTime.unsignedLongLongValue * tb.numer / tb.denom;
	}

	void (^onFrame)(CVPixelBufferRef, uint64_t) = self.onFrame;
	if (!onFrame)
		return;
	CVPixelBufferRef copy = [self copyFrame:frame];
	if (!copy)
	{
		MRDP_ERR("cannot copy a captured frame");
		return;
	}
	onFrame(copy, displayNs);
	CVPixelBufferRelease(copy);
}

// Audio queue. ScreenCaptureKit delivers 32-bit float PCM, usually one
// buffer per channel; this interleaves it.
- (void)onAudioSample:(CMSampleBufferRef)sampleBuffer
{
	void (^onAudio)(const float *, size_t, uint32_t) = self.onAudio;
	if (!onAudio)
		return;
	CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sampleBuffer);
	const AudioStreamBasicDescription *asbd =
	    format ? CMAudioFormatDescriptionGetStreamBasicDescription(format) : NULL;
	if (!asbd || asbd->mFormatID != kAudioFormatLinearPCM ||
	    !(asbd->mFormatFlags & kAudioFormatFlagIsFloat) || asbd->mBitsPerChannel != 32)
		return;
	const uint32_t channels = asbd->mChannelsPerFrame;
	const size_t frames = (size_t)CMSampleBufferGetNumSamples(sampleBuffer);
	if (channels == 0 || channels > 8 || frames == 0)
		return;

	size_t listSize = 0;
	if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sampleBuffer, &listSize, NULL, 0,
	                                                            NULL, NULL, 0, NULL) != noErr)
		return;
	AudioBufferList *list = calloc(1, listSize);
	if (!list)
		return;
	CMBlockBufferRef block = NULL;
	if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
	        sampleBuffer, NULL, list, listSize, NULL, NULL,
	        kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &block) != noErr)
	{
		free(list);
		return;
	}

	if (_audioBufferFrames < frames)
	{
		float *tmp = realloc(_audioBuffer, frames * channels * sizeof(float));
		if (!tmp)
			goto out;
		_audioBuffer = tmp;
		_audioBufferFrames = frames;
	}

	if (!(asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved))
	{
		if (list->mNumberBuffers < 1 ||
		    list->mBuffers[0].mDataByteSize < frames * channels * sizeof(float))
			goto out;
		memcpy(_audioBuffer, list->mBuffers[0].mData, frames * channels * sizeof(float));
	}
	else
	{
		if (list->mNumberBuffers < channels)
			goto out;
		for (uint32_t c = 0; c < channels; c++)
		{
			const float *src = list->mBuffers[c].mData;
			if (list->mBuffers[c].mDataByteSize < frames * sizeof(float))
				goto out;
			for (size_t f = 0; f < frames; f++)
				_audioBuffer[f * channels + c] = src[f];
		}
	}
	onAudio(_audioBuffer, frames, channels);

out:
	if (block)
		CFRelease(block);
	free(list);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error
{
	MRDP_ERR("screen capture stopped: %s", error.localizedDescription.UTF8String);
	void (^onStopped)(NSError *) = self.onStopped;
	if (onStopped)
		onStopped(error);
}

@end
