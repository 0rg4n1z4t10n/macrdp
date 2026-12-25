// macrdp: screen capture with ScreenCaptureKit.

#import "capture.h"

#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <dlfcn.h>
#include <mach/mach_time.h>
#import <IOSurface/IOSurface.h>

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

// ScreenCaptureKit draws into a pool of only queueDepth surfaces. While the
// encoder keeps frames (a backlog during an animation, the last picture kept
// for a refresh), it can run out; it then skips pictures, and when the
// screen goes still right after, the last picture never comes: the client
// keeps whatever it was shown before (the magnified Dock, a half-open menu).
// Every frame is copied into a buffer of our own, and the surface goes back
// to ScreenCaptureKit at once. The copy costs well under a millisecond.
// Capture queue only.
typedef struct
{
	CVPixelBufferPoolRef pool;
	OSType format;
	size_t width, height;
} mrdp_frame_pool;

static void free_frame_pool(mrdp_frame_pool *fp)
{
	if (fp->pool)
		CVPixelBufferPoolRelease(fp->pool);
	fp->pool = NULL;
}

static CVPixelBufferRef copy_frame(mrdp_frame_pool *fp, CVPixelBufferRef src) CF_RETURNS_RETAINED;
static CVPixelBufferRef copy_frame(mrdp_frame_pool *fp, CVPixelBufferRef src)
{
	const OSType format = CVPixelBufferGetPixelFormatType(src);
	const size_t width = CVPixelBufferGetWidth(src);
	const size_t height = CVPixelBufferGetHeight(src);
	if (!fp->pool || format != fp->format || width != fp->width || height != fp->height)
	{
		free_frame_pool(fp);
		NSDictionary *attrs = @{
			(id)kCVPixelBufferPixelFormatTypeKey : @(format),
			(id)kCVPixelBufferWidthKey : @(width),
			(id)kCVPixelBufferHeightKey : @(height),
			(id)kCVPixelBufferIOSurfacePropertiesKey : @{},
		};
		if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs,
		                            &fp->pool) != kCVReturnSuccess)
		{
			fp->pool = NULL;
			return NULL;
		}
		fp->format = format;
		fp->width = width;
		fp->height = height;
	}
	CVPixelBufferRef dst = NULL;
	if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, fp->pool, &dst) != kCVReturnSuccess)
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
	mrdp_frame_pool _pool;
	SCStreamConfiguration *_cfg;
	BOOL _pointer;
}
@end

@implementation MRDPCapture

- (void)dealloc
{
	free(_audioBuffer);
	free_frame_pool(&_pool);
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
	_queueDepth = 6;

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
	cfg.queueDepth = _queueDepth >= 3 ? _queueDepth : 6;
	cfg.showsCursor = _pointer;
	cfg.scalesToFit = YES;
	// A screen of another shape than the frame is centred, with black bars
	// (the session maps the pointer around them), never stretched.
	cfg.preservesAspectRatio = YES;
	if (@available(macOS 14.0, *))
	{
		cfg.captureResolution = _nominalResolution ? SCCaptureResolutionNominal : SCCaptureResolutionBest;
	}
	if (_capturesAudio)
	{
		cfg.capturesAudio = YES;
		cfg.sampleRate = 48000;
		cfg.channelCount = 2;
		cfg.excludesCurrentProcessAudio = YES;
	}

	_cfg = cfg;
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
	MRDP_INFO("capturing display %u at %dx%d, up to %d fps, with ScreenCaptureKit (%s, %d buffers)",
	          _displayID, _width, _height, _fps, _nominalResolution ? "nominal" : "best",
	          (int)cfg.queueDepth);
	return YES;
}

- (void)showPointer:(BOOL)show
{
	if (show == _pointer)
		return;
	_pointer = show;
	_cfg.showsCursor = show;
	[_stream updateConfiguration:_cfg
	           completionHandler:^(NSError *e) {
		           if (e)
			           MRDP_ERR("showing the pointer in the picture: %s", e.localizedDescription.UTF8String);
	           }];
}

- (void)leaveOut:(uint32_t)window
{
	__weak MRDPCapture *weak = self;
	[SCShareableContent
	    getShareableContentExcludingDesktopWindows:NO
	                           onScreenWindowsOnly:NO
	                             completionHandler:^(SCShareableContent *content, NSError *error) {
		                             MRDPCapture *me = weak;
		                             if (!me)
			                             return;
		                             NSMutableArray<SCWindow *> *out = [NSMutableArray array];
		                             for (SCWindow *w in content.windows)
		                             {
			                             if (window && w.windowID == window)
				                             [out addObject:w];
		                             }
		                             if (window && !out.count)
			                             MRDP_ERR("window %u can't be left out of the picture", window);
		                             dispatch_async(me->_queue, ^{
			                             if (!me->_stream)
				                             return;
			                             SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:me->_display
			                                                                               excludingWindows:out];
			                             [me->_stream updateContentFilter:filter
			                                            completionHandler:^(NSError *e) {
				                                            if (e)
					                                            MRDP_ERR("leaving a window out: %s",
					                                                     e.localizedDescription.UTF8String);
			                                            }];
		                             });
	                             }];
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
	CVPixelBufferRef copy = copy_frame(&_pool, frame);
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

// ---------------------------------------------------------------------------
// CGDisplayStream. Apple marks it deprecated and newer SDKs leave it out, so
// it is looked up at run time.

typedef CFTypeRef mrdp_cgds_ref;
typedef void (^mrdp_cgds_handler)(int32_t status, uint64_t displayTime, IOSurfaceRef surface,
                                  CFTypeRef update);
typedef mrdp_cgds_ref (*mrdp_cgds_create_fn)(CGDirectDisplayID display, size_t outputWidth,
                                             size_t outputHeight, int32_t pixelFormat,
                                             CFDictionaryRef properties, dispatch_queue_t queue,
                                             mrdp_cgds_handler handler);
typedef CGError (*mrdp_cgds_start_fn)(mrdp_cgds_ref stream);

enum
{
	kMRDPDisplayStreamFrameComplete = 0,
	kMRDPDisplayStreamStopped = 3,
};

static void *cg_symbol(const char *name)
{
	static void *cg;
	if (!cg)
		cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
	return cg ? dlsym(cg, name) : NULL;
}

static CFStringRef cg_key(const char *name)
{
	CFStringRef *key = cg_symbol(name);
	return key ? *key : NULL;
}

@implementation MRDPDisplayStream
{
	CGDirectDisplayID _display;
	int _fps;
	dispatch_queue_t _queue;
	mrdp_cgds_ref _stream;
	mrdp_frame_pool _pool;
	BOOL _stopping;
}

- (instancetype)initWithDisplay:(CGDirectDisplayID)display fps:(int)fps queue:(dispatch_queue_t)queue
{
	if (!(self = [super init]))
		return nil;
	if (!cg_symbol("CGDisplayStreamCreateWithDispatchQueue") || !cg_symbol("CGDisplayStreamStart") ||
	    !cg_symbol("CGDisplayStreamStop"))
	{
		MRDP_ERR("this macOS has no CGDisplayStream");
		return nil;
	}
	_display = display;
	_fps = fps;
	_queue = queue;
	_bounds = CGDisplayBounds(display);
	mrdp_capture_size(display, 0, &_width, &_height);
	return self;
}

- (void)dealloc
{
	if (_stream)
		CFRelease(_stream);
	free_frame_pool(&_pool);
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
	mrdp_cgds_create_fn create = cg_symbol("CGDisplayStreamCreateWithDispatchQueue");
	mrdp_cgds_start_fn start = cg_symbol("CGDisplayStreamStart");
	NSMutableDictionary *props = [NSMutableDictionary dictionary];
	CFStringRef key;
	if ((key = cg_key("kCGDisplayStreamMinimumFrameTime")))
		props[(__bridge NSString *)key] = @(1.0 / MAX(_fps, 1));
	if ((key = cg_key("kCGDisplayStreamShowCursor")))
		props[(__bridge NSString *)key] = @NO;
	if ((key = cg_key("kCGDisplayStreamPreserveAspectRatio")))
		props[(__bridge NSString *)key] = @YES;
	if ((key = cg_key("kCGDisplayStreamQueueDepth")))
		props[(__bridge NSString *)key] = @6;
	CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	if ((key = cg_key("kCGDisplayStreamColorSpace")) && srgb)
		props[(__bridge NSString *)key] = (__bridge id)srgb;
	if (!_capturesBGRA && (key = cg_key("kCGDisplayStreamYCbCrMatrix")))
	{
		CFStringRef bt709 = cg_key("kCGDisplayStreamYCbCrMatrix_ITU_R_709_2");
		if (bt709)
			props[(__bridge NSString *)key] = (__bridge NSString *)bt709;
	}
	const int32_t format = _capturesBGRA ? (int32_t)kCVPixelFormatType_32BGRA
	                                     : (int32_t)kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;

	__weak MRDPDisplayStream *weak = self;
	mrdp_cgds_handler handler = ^(int32_t status, uint64_t displayTime, IOSurfaceRef surface,
	                              CFTypeRef update) {
		MRDPDisplayStream *strong = weak;
		if (strong)
			[strong onStatus:status time:displayTime surface:surface];
	};
	_stream = create(_display, (size_t)_width, (size_t)_height, format,
	                 (__bridge CFDictionaryRef)props, _queue, handler);
	if (srgb)
		CGColorSpaceRelease(srgb);
	if (!_stream)
	{
		MRDP_ERR("CGDisplayStream: cannot capture display %u", _display);
		return NO;
	}
	const CGError err = start(_stream);
	if (err != kCGErrorSuccess)
	{
		MRDP_ERR("CGDisplayStream: cannot start (error %d)", err);
		CFRelease(_stream);
		_stream = NULL;
		return NO;
	}
	MRDP_INFO("capturing display %u at %dx%d, up to %d fps, with CGDisplayStream (no sound)",
	          _display, _width, _height, _fps);
	return YES;
}

- (void)stop
{
	mrdp_cgds_start_fn stop = cg_symbol("CGDisplayStreamStop");
	if (!_stream)
		return;
	_stopping = YES;
	self.onFrame = nil;
	stop(_stream);
}

// The capture queue.
- (void)onStatus:(int32_t)status time:(uint64_t)displayTime surface:(IOSurfaceRef)surface
{
	if (status == kMRDPDisplayStreamStopped)
	{
		if (!_stopping)
		{
			void (^onStopped)(NSError *) = self.onStopped;
			if (onStopped)
				onStopped([NSError errorWithDomain:@"macrdp" code:1 userInfo:@{
					NSLocalizedDescriptionKey : @"CGDisplayStream stopped"
				}]);
		}
		return;
	}
	if (status != kMRDPDisplayStreamFrameComplete || !surface)
		return;
	void (^onFrame)(CVPixelBufferRef, uint64_t) = self.onFrame;
	if (!onFrame)
		return;
	CVPixelBufferRef wrapped = NULL;
	if (CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, NULL, &wrapped) !=
	        kCVReturnSuccess ||
	    !wrapped)
		return;
	CVPixelBufferRef copy = copy_frame(&_pool, wrapped);
	CVPixelBufferRelease(wrapped);
	if (!copy)
		return;
	static mach_timebase_info_data_t tb;
	if (tb.denom == 0)
		mach_timebase_info(&tb);
	onFrame(copy, displayTime * tb.numer / tb.denom);
	CVPixelBufferRelease(copy);
}

@end
