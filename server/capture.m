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
}
@end

@implementation MRDPCapture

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

- (BOOL)start
{
	SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:_display excludingWindows:@[]];
	SCStreamConfiguration *cfg = [SCStreamConfiguration new];
	cfg.width = (size_t)_width;
	cfg.height = (size_t)_height;
	cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
	cfg.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
	cfg.colorSpaceName = kCGColorSpaceSRGB;
	cfg.minimumFrameInterval = CMTimeMake(1, _fps);
	cfg.queueDepth = 6;
	cfg.showsCursor = NO;
	cfg.scalesToFit = YES;
	if (@available(macOS 14.0, *))
	{
		cfg.captureResolution = SCCaptureResolutionBest;
	}

	_stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
	NSError *err = nil;
	if (![_stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_queue error:&err])
	{
		MRDP_ERR("addStreamOutput: %s", err.localizedDescription.UTF8String);
		return NO;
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
	if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sampleBuffer))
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
	if (onFrame)
		onFrame(frame, displayNs);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error
{
	MRDP_ERR("screen capture stopped: %s", error.localizedDescription.UTF8String);
	void (^onStopped)(NSError *) = self.onStopped;
	if (onStopped)
		onStopped(error);
}

@end
