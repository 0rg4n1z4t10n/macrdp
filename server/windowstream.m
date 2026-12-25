// macrdp: one window, captured on its own and encoded. See windowstream.h.

#import "windowstream.h"

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <AppKit/AppKit.h>

#include <compression.h>
#include <dlfcn.h>
#include <math.h>
#include <objc/message.h>
#include <stdatomic.h>

#include "encoder.h"
#include "log.h"
#import "viewerencoder.h"
#include "wire.h"

enum
{
	MSG_WINDOW_FORMAT = 99,
	MSG_WINDOW_PICTURE = 100,
	MSG_WINDOW_MASK = 101,
	MSG_WINDOW_STILL = 106,
};

// The largest first picture sent as it is, pixels.
#define STILL_MAX 3000000

// The encoder's picture is a multiple of this on each side, and at least
// CANVAS_MIN: a window being resized then rarely needs a new encoder.
#define CANVAS_STEP 128
#define CANVAS_MIN 256
#define CANVAS_MAX 8192

void* mrdp_skylight(const char* symbol)
{
	static void* lib;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
	});
	return lib ? dlsym(lib, symbol) : NULL;
}

int mrdp_skylight_connection(void)
{
	static int (*connection)(void);
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		connection = mrdp_skylight("SLSMainConnectionID");
	});
	return connection ? connection() : 0;
}

void mrdp_stream_without_badge(SCStream* stream)
{
	// replayd leaves the buttons alone when the stream says it has no output.
	SEL outputs = NSSelectorFromString(@"setClientOutputType:");
	if ([stream respondsToSelector:outputs])
		((void (*)(id, SEL, NSUInteger))objc_msgSend)(stream, outputs, 0);
}

CGImageRef mrdp_window_image(uint32_t window)
{
	static CFArrayRef (*capture)(int, const uint32_t*, int, uint32_t);
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		capture = mrdp_skylight("SLSHWCaptureWindowList");
	});
	if (!capture)
		return NULL;
	const uint32_t ignoreClip = 1 << 11, bestResolution = 1 << 8;
	CFArrayRef images = capture(mrdp_skylight_connection(), &window, 1, ignoreClip | bestResolution);
	CGImageRef image = NULL;
	if (images && CFArrayGetCount(images) > 0)
		image = CGImageRetain((CGImageRef)CFArrayGetValueAtIndex(images, 0));
	if (images)
		CFRelease(images);
	return image;
}

static int canvas_side(int pixels)
{
	const int n = MAX(CANVAS_MIN, (pixels + CANVAS_STEP - 1) / CANVAS_STEP * CANVAS_STEP);
	return MIN(n, CANVAS_MAX);
}

// A canvas for a window of w x h, the one there is if it will do: a new one
// means a new encoder, which would show while a window is being resized.
static void choose_canvas(int w, int h, int* cw, int* ch)
{
	const int nw = canvas_side(w), nh = canvas_side(h);
	if (*cw <= 0 || *ch <= 0)
	{
		*cw = nw;
		*ch = nh;
		return;
	}
	const BOOL fits = w <= *cw && h <= *ch;
	if (fits && (double)*cw * *ch <= 2.5 * nw * nh)
		return;
	const int wide = w > *cw ? canvas_side(w + w / 6) : fits ? nw : *cw;
	const int high = h > *ch ? canvas_side(h + h / 6) : fits ? nh : *ch;
	*cw = wide;
	*ch = high;
}

// What one captured picture needs besides its encoded pixels.
@interface MRDPWindowShot : NSObject
@property(nonatomic) int width; // the window's part of the canvas, pixels
@property(nonatomic) int height;
@property(nonatomic) NSData* mask; // a mask message to send before it, or nil
@end
@implementation MRDPWindowShot
@end

@interface MRDPWindowStream () <SCStreamOutput, SCStreamDelegate>
@end

@implementation MRDPWindowStream
{
	void (^_send)(NSData*);
	dispatch_queue_t _queue;
	atomic_bool _stopped;
	int _codec, _fps, _maxInflight, _kbps, _limitKbps;

	SCStream* _stream;
	SCStream* _keeper;
	CGDirectDisplayID _keeperDisplay;
	BOOL _keep;
	int _covering;
	BOOL _starting;
	int _startsLeft;
	size_t _streamWidth, _streamHeight;
	int _width, _height; // the window, pixels
	double _scale;
	BOOL _live; // ScreenCaptureKit has delivered a picture
	BOOL _sentStill;
	BOOL _grabbing;
	uint64_t _resizes;

	MRDPViewerEncoder* _encoder;
	CVPixelBufferPoolRef _pool;
	int _poolWidth, _poolHeight;

	CVPixelBufferRef _pending, _last;
	MRDPWindowShot *_pendingShot, *_lastShot;
	uint64_t _pendingNs;
	int _outstanding;
	uint32_t _next;
	BOOL _needKeyframe, _refreshDue;
	BOOL _noEncoder; // a virtual machine may have none
	uint64_t _stillNs;
	BOOL _stillWaits;
	int _refreshesLeft;
	uint64_t _refreshGeneration, _lastAckNs;

	NSMutableData* _alpha; // the last mask sent, uncompressed
	int _alphaWidth, _alphaHeight;
	BOOL _opaque, _sentMask;
	uint64_t _alphaNs;
}

- (instancetype)initWithWindow:(uint32_t)window
                         codec:(int)codec
                           fps:(int)fps
                      inflight:(int)inflight
                       bitrate:(int)kbps
                          send:(void (^)(NSData* message))send
{
	if (!(self = [super init]))
		return nil;
	_window = window;
	_codec = codec;
	_fps = fps;
	_maxInflight = inflight;
	_kbps = kbps;
	_send = [send copy];
	_scale = 1;
	_startsLeft = 5;
	_needKeyframe = YES;
	_queue = dispatch_queue_create("macrdp.window", dispatch_queue_attr_make_with_qos_class(
	                                                    DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
	return self;
}

- (void)dealloc
{
	if (_pending)
		CVPixelBufferRelease(_pending);
	if (_last)
		CVPixelBufferRelease(_last);
	if (_pool)
		CVPixelBufferPoolRelease(_pool);
}

// ---- Capture ----

- (SCStreamConfiguration*)configuration
{
	SCStreamConfiguration* c = [SCStreamConfiguration new];
	c.width = _streamWidth;
	c.height = _streamHeight;
	c.scalesToFit = NO;
	c.showsCursor = _showsPointer;
	c.pixelFormat = kCVPixelFormatType_32BGRA;
	c.colorSpaceName = kCGColorSpaceSRGB;
	c.backgroundColor = NSColor.clearColor.CGColor;
	c.minimumFrameInterval = CMTimeMake(1, _fps);
	c.queueDepth = 4;
	// Not the best one, which can be twice the screen's.
	c.captureResolution = SCCaptureResolutionAutomatic;
	c.ignoreShadowsSingleWindow = YES;
	// A menu's or a sheet's picture would hold the window that it is on.
	if (@available(macOS 14.2, *))
		c.includeChildWindows = NO;
	return c;
}

- (void)setSize:(CGSize)size scale:(double)scale
{
	dispatch_async(_queue, ^{
		const int w = (int)lround(size.width * scale), h = (int)lround(size.height * scale);
		if (w < 1 || h < 1 || (w == self->_width && h == self->_height && scale == self->_scale))
			return;
		self->_width = w;
		self->_height = h;
		self->_scale = scale;
		// ScreenCaptureKit sometimes has no picture of a window that was
		// resized until it next draws.
		__weak MRDPWindowStream* weak = self;
		const uint64_t resize = ++self->_resizes;
		for (int ms = 60; self->_lastShot && ms <= 960; ms *= 4)
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * (int64_t)NSEC_PER_MSEC), self->_queue, ^{
				[weak catchUp:resize];
			});
		int cw = (int)self->_streamWidth, ch = (int)self->_streamHeight;
		choose_canvas(w, h, &cw, &ch);
		const size_t sw = (size_t)cw, sh = (size_t)ch;
		if (sw == self->_streamWidth && sh == self->_streamHeight)
			return;
		self->_streamWidth = sw;
		self->_streamHeight = sh;
		if (self->_stream && !self->_starting)
			[self->_stream updateConfiguration:[self configuration]
			                 completionHandler:^(NSError* e) {
				                 if (e)
					                 MRDP_INFO("window %u: its capture could not follow its size: %s", self->_window,
					                           e.localizedDescription.UTF8String);
			                 }];
	});
}

// Queue.
- (void)catchUp:(uint64_t)resize
{
	if (resize != _resizes)
		return;
	if (![self behind])
		return;
	const uint64_t from = mrdp_now_ns();
	const int w = _lastShot.width, h = _lastShot.height;
	[self grabIf:^{
		return (BOOL)(resize == self->_resizes && [self behind]);
	} then:^{
		MRDP_DBG("window %u: %dx%d now, its last picture %dx%d, a new one %dx%d after %.0f ms", self->_window, self->_width,
		         self->_height, w, h, self->_pendingShot ? self->_pendingShot.width : self->_lastShot.width,
		         self->_pendingShot ? self->_pendingShot.height : self->_lastShot.height, (double)(mrdp_now_ns() - from) / 1e6);
	}];
}

// Queue. Whether its last picture has another size than it has.
- (BOOL)behind
{
	MRDPWindowShot* shot = _pendingShot ?: _lastShot;
	return shot && (abs(shot.width - _width) > 1 || abs(shot.height - _height) > 1);
}

- (void)start
{
	dispatch_async(_queue, ^{
		[self firstPicture];
		[self startStream];
	});
}

// Queue. A picture at once, from WindowServer: a menu has to be there when
// it opens, and ScreenCaptureKit takes a while to start.
- (void)firstPicture
{
	if (!_live)
		[self grabIf:^{
			return (BOOL)!self->_live;
		} then:nil];
}

// Queue. WindowServer can take its time over it, so ScreenCaptureKit's
// pictures don't wait for it, and make it useless when they come first.
- (void)grabIf:(BOOL (^)(void))wanted then:(void (^)(void))done
{
	if (_grabbing || atomic_load(&_stopped))
		return;
	_grabbing = YES;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
		CGImageRef image = atomic_load(&self->_stopped) ? NULL : mrdp_window_image(self->_window);
		dispatch_async(self->_queue, ^{
			self->_grabbing = NO;
			if (!image)
				return;
			if (!atomic_load(&self->_stopped) && wanted())
			{
				[self show:image];
				if (done)
					done();
			}
			CGImageRelease(image);
		});
	});
}

// Queue.
- (void)show:(CGImageRef)image
{
	const int w = (int)CGImageGetWidth(image), h = (int)CGImageGetHeight(image);
	if (w > 1 && h > 1 && w <= CANVAS_MAX && h <= CANVAS_MAX)
	{
		CVPixelBufferRef canvas = [self canvasForWidth:w height:h];
		if (canvas)
		{
			CVPixelBufferLockBaseAddress(canvas, 0);
			uint8_t* base = CVPixelBufferGetBaseAddress(canvas);
			const size_t stride = CVPixelBufferGetBytesPerRow(canvas);
			for (int y = 0; y < h; y++)
				memset(base + (size_t)y * stride, 0, (size_t)w * 4);
			CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
			CGContextRef c = CGBitmapContextCreate(base, (size_t)w, (size_t)h, 8, stride, srgb,
			                                       kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
			CGColorSpaceRelease(srgb);
			if (c)
			{
				CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
				CGContextRelease(c);
				[self finish:canvas width:w height:h still:!_sentStill && w * h <= STILL_MAX];
			}
			else
				CVPixelBufferUnlockBaseAddress(canvas, 0);
			CVPixelBufferRelease(canvas);
		}
	}
}

// Queue.
- (void)startStream
{
	if (atomic_load(&_stopped) || _stream || _starting || _startsLeft-- <= 0)
		return;
	_starting = YES;
	[SCShareableContent
	    getShareableContentExcludingDesktopWindows:NO
	                           onScreenWindowsOnly:NO
	                             completionHandler:^(SCShareableContent* content, NSError* error) {
		                             dispatch_async(self->_queue, ^{
			                             self->_starting = NO;
			                             if (atomic_load(&self->_stopped))
				                             return;
			                             SCWindow* found = nil;
			                             for (SCWindow* w in content.windows)
				                             if (w.windowID == self->_window)
					                             found = w;
			                             if (found)
				                             [self startWith:found];
			                             else
				                             [self retry:error.localizedDescription ?: @"not listed"];
		                             });
	                             }];
}

// Queue.
- (void)retry:(NSString*)why
{
	MRDP_DBG("window %u: no capture yet: %s", _window, why.UTF8String);
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), _queue, ^{
		if (!self->_live)
			[self firstPicture];
		[self startStream];
	});
}

- (void)setShowsPointer:(BOOL)shows
{
	dispatch_async(_queue, ^{
		if (shows == self->_showsPointer)
			return;
		self->_showsPointer = shows;
		if (self->_stream && !self->_starting)
			[self->_stream updateConfiguration:[self configuration]
			                 completionHandler:^(NSError* e){
			                 }];
	});
}

- (void)setHidden:(BOOL)hidden
{
	if (hidden == _hidden)
		return;
	_hidden = hidden;
	MRDP_DBG("window %u is %s", _window, hidden ? "covered" : "in sight");
	dispatch_async(_queue, ^{
		self->_keep = hidden;
		if (hidden)
			[self keepDrawing];
	});
}

// Queue. A window that is captured as part of the screen is drawn whatever
// covers it: the least of such a capture, whose pictures go nowhere. Once
// there, it stays: windows go back and forth.
- (void)keepDrawing
{
	[SCShareableContent
	    getShareableContentExcludingDesktopWindows:NO
	                           onScreenWindowsOnly:NO
	                             completionHandler:^(SCShareableContent* content, NSError* error) {
		                             dispatch_async(self->_queue, ^{
			                             [self keepDrawing:content];
		                             });
	                             }];
}

// Queue.
- (void)keepDrawing:(SCShareableContent*)content
{
	if (atomic_load(&_stopped) || !_keep)
		return;
	SCWindow* found = nil;
	for (SCWindow* w in content.windows)
		if (w.windowID == _window)
			found = w;
	SCDisplay* on = content.displays.firstObject;
	const CGPoint middle = CGPointMake(CGRectGetMidX(found.frame), CGRectGetMidY(found.frame));
	for (SCDisplay* d in content.displays)
		if (CGRectContainsPoint(d.frame, middle))
			on = d;
	if (!found || !on)
		return [self keepLater:@"not listed"];
	SCContentFilter* filter = [[SCContentFilter alloc] initWithDisplay:on includingWindows:@[ found ]];
	[self wakeSoon:filter];
	if (_keeper && _keeperDisplay == on.displayID)
		return;
	_keeperDisplay = on.displayID;
	if (_keeper)
	{
		[_keeper updateContentFilter:filter
		           completionHandler:^(NSError* e){
		           }];
		return;
	}
	SCStream* keeper = [self keeperWith:filter];
	_keeper = keeper;
	[keeper startCaptureWithCompletionHandler:^(NSError* e) {
		if (e)
			[self stream:keeper didStopWithError:e];
	}];
}

- (SCStream*)keeperWith:(SCContentFilter*)filter
{
	SCStreamConfiguration* c = [SCStreamConfiguration new];
	c.width = 2;
	c.height = 2;
	c.showsCursor = NO;
	c.minimumFrameInterval = CMTimeMake(1, 60);
	SCStream* keeper = [[SCStream alloc] initWithFilter:filter configuration:c delegate:self];
	[keeper addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_queue error:NULL];
	mrdp_stream_without_badge(keeper);
	return keeper;
}

// Queue. On a busy Mac, a few in 100 covered windows stay stopped although
// their keeper runs. Another one that starts beside it wakes them, and can go
// then.
- (void)wakeSoon:(SCContentFilter*)filter
{
	const int covering = ++_covering;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_MSEC), _queue, ^{
		if (!self->_keep || self->_covering != covering || atomic_load(&self->_stopped))
			return;
		SCStream* other = [self keeperWith:filter];
		[other startCaptureWithCompletionHandler:^(NSError* e) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), self->_queue, ^{
				[other stopCaptureWithCompletionHandler:^(NSError* x){
				                                }];
			});
		}];
	});
}

// Queue.
- (void)keepLater:(NSString*)why
{
	MRDP_DBG("window %u may stop while it is covered: %s", _window, why.UTF8String);
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), _queue, ^{
		if (self->_keep && !self->_keeper)
			[self keepDrawing];
	});
}

// Queue.
- (void)startWith:(SCWindow*)window
{
	SCContentFilter* filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
	SCStream* stream = [[SCStream alloc] initWithFilter:filter configuration:[self configuration] delegate:self];
	NSError* error = nil;
	if (![stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_queue error:&error])
		return [self retry:error.localizedDescription];
	mrdp_stream_without_badge(stream);
	_stream = stream;
	const size_t w = _streamWidth, h = _streamHeight;
	const BOOL pointer = _showsPointer;
	_starting = YES;
	[stream startCaptureWithCompletionHandler:^(NSError* failed) {
		dispatch_async(self->_queue, ^{
			self->_starting = NO;
			if (failed)
			{
				self->_stream = nil;
				[self retry:failed.localizedDescription];
			}
			else if (self->_stream == stream && (w != self->_streamWidth || h != self->_streamHeight || pointer != self->_showsPointer))
				[stream updateConfiguration:[self configuration]
			                 completionHandler:^(NSError* e){
			                 }];
		});
	}];
}

- (void)stream:(SCStream*)stream didStopWithError:(NSError*)error
{
	dispatch_async(_queue, ^{
		if (atomic_load(&self->_stopped))
			return;
		if (self->_keeper == stream)
		{
			self->_keeper = nil;
			return [self keepLater:error.localizedDescription];
		}
		if (self->_stream != stream)
			return;
		self->_stream = nil;
		[self retry:error.localizedDescription];
	});
}

- (void)stream:(SCStream*)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sample
                   ofType:(SCStreamOutputType)type
{
	if (type != SCStreamOutputTypeScreen || atomic_load(&_stopped) || stream != _stream)
		return;
	CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
	if (!attachments || CFArrayGetCount(attachments) < 1)
		return;
	NSDictionary* info = (__bridge NSDictionary*)CFArrayGetValueAtIndex(attachments, 0);
	if ([info[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete)
		return;
	CVPixelBufferRef frame = CMSampleBufferGetImageBuffer(sample);
	if (!frame)
		return;
	CGRect rect = CGRectZero;
	if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[SCStreamFrameInfoContentRect], &rect))
		return;
	const double k = [info[SCStreamFrameInfoScaleFactor] doubleValue] ?: 1;
	const int fw = (int)CVPixelBufferGetWidth(frame), fh = (int)CVPixelBufferGetHeight(frame);
	const int x = MIN(MAX((int)lround(rect.origin.x * k), 0), fw), y = MIN(MAX((int)lround(rect.origin.y * k), 0), fh);
	const int w = MIN((int)lround(rect.size.width * k), fw - x), h = MIN((int)lround(rect.size.height * k), fh - y);
	if (w < 2 || h < 2)
		return;
	// A window larger than the stream was made for: wait for the stream to follow.
	if ((_width > fw && (size_t)fw < _streamWidth) || (_height > fh && (size_t)fh < _streamHeight))
		return;

	CVPixelBufferRef canvas = [self canvasForWidth:w height:h];
	if (!canvas)
		return;
	CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
	CVPixelBufferLockBaseAddress(canvas, 0);
	const uint8_t* from = CVPixelBufferGetBaseAddress(frame);
	uint8_t* to = CVPixelBufferGetBaseAddress(canvas);
	const size_t fs = CVPixelBufferGetBytesPerRow(frame), ts = CVPixelBufferGetBytesPerRow(canvas);
	for (int row = 0; row < h; row++)
		memcpy(to + (size_t)row * ts, from + (size_t)(y + row) * fs + (size_t)x * 4, (size_t)w * 4);
	CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
	_live = YES;
	_startsLeft = 5;
	[self finish:canvas width:w height:h still:NO];
	CVPixelBufferRelease(canvas);
}

// Queue. A picture the encoder takes, with room for a window of this size.
- (CVPixelBufferRef)canvasForWidth:(int)w height:(int)h CF_RETURNS_RETAINED
{
	int cw = _pool ? _poolWidth : 0, ch = _pool ? _poolHeight : 0;
	choose_canvas(w, h, &cw, &ch);
	if (w > cw || h > ch)
		return NULL;
	if (!_pool || cw != _poolWidth || ch != _poolHeight)
	{
		if (_pool)
			CVPixelBufferPoolRelease(_pool);
		_pool = NULL;
		NSDictionary* attrs = @{
			(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
			(id)kCVPixelBufferWidthKey : @(cw),
			(id)kCVPixelBufferHeightKey : @(ch),
			(id)kCVPixelBufferIOSurfacePropertiesKey : @{},
		};
		if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs, &_pool) !=
		    kCVReturnSuccess)
		{
			_pool = NULL;
			return NULL;
		}
		_poolWidth = cw;
		_poolHeight = ch;
	}
	CVPixelBufferRef out = NULL;
	return CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &out) == kCVReturnSuccess ? out : NULL;
}

// ---- Transparency ----

static BOOL row_opaque(const uint8_t* row, int w)
{
	const uint32_t* p = (const uint32_t*)row;
	uint32_t all = 0xff000000u;
	for (int x = 0; x < w; x++)
		all &= p[x];
	return all == 0xff000000u;
}

// The video has no transparency, so a pixel's own colour goes in it (what
// ScreenCaptureKit gives is multiplied by the alpha) and the alpha apart.
// Clear pixels take a neighbour's colour, which keeps edges clean.
static void own_colours(uint8_t* row, int w)
{
	int first = -1;
	uint8_t c[3] = { 0, 0, 0 };
	for (int x = 0; x < w; x++)
	{
		uint8_t* p = row + x * 4;
		const unsigned a = p[3];
		if (a == 0)
		{
			memcpy(p, c, 3);
			continue;
		}
		if (a < 255)
			for (int i = 0; i < 3; i++)
				p[i] = (uint8_t)MIN(255u, (p[i] * 255u + a / 2) / a);
		if (a > 32)
		{
			memcpy(c, p, 3);
			if (first < 0)
				first = x;
		}
	}
	for (int x = 0; x < first; x++)
		memcpy(row + x * 4, row + first * 4, 3);
}

// Queue. The mask message when the window's transparency changed, else nil.
- (NSData*)maskFrom:(uint8_t*)base stride:(size_t)stride width:(int)w height:(int)h
{
	const uint64_t now = mrdp_now_ns();
	const BOOL resized = w != _alphaWidth || h != _alphaHeight;
	// A large window's shape changes rarely: read it now and then only.
	const BOOL due = resized || !_sentMask || (size_t)w * (size_t)h < 600000 || now - _alphaNs > 250000000ull;
	if (!due)
	{
		if (!_opaque)
			for (int y = 0; y < h; y++)
				if (!row_opaque(base + (size_t)y * stride, w))
					own_colours(base + (size_t)y * stride, w);
		return nil;
	}
	_alphaNs = now;
	NSMutableData* alpha = [NSMutableData dataWithLength:(NSUInteger)w * (NSUInteger)h];
	uint8_t* a = alpha.mutableBytes;
	BOOL opaque = YES;
	for (int y = 0; y < h; y++)
	{
		uint8_t* row = base + (size_t)y * stride;
		uint8_t* out = a + (size_t)y * (size_t)w;
		if (row_opaque(row, w))
		{
			memset(out, 255, (size_t)w);
			continue;
		}
		opaque = NO;
		for (int x = 0; x < w; x++)
			out[x] = row[x * 4 + 3];
		own_colours(row, w);
	}
	if (_sentMask && !resized && opaque == _opaque && (opaque || [alpha isEqualToData:_alpha]))
		return nil;
	_alpha = alpha;
	_alphaWidth = w;
	_alphaHeight = h;
	_opaque = opaque;
	_sentMask = YES;

	NSMutableData* m = message(MSG_WINDOW_MASK);
	put32(m, _window);
	put16(m, (uint16_t)w);
	put16(m, (uint16_t)h);
	if (opaque)
	{
		put8(m, 0);
		return finish(m);
	}
	NSMutableData* packed = [NSMutableData dataWithLength:alpha.length + 4096];
	const size_t n = compression_encode_buffer(packed.mutableBytes, packed.length, alpha.bytes, alpha.length, NULL,
	                                           COMPRESSION_LZFSE);
	put8(m, n ? 1 : 2);
	[m appendBytes:n ? packed.bytes : alpha.bytes length:n ? n : alpha.length];
	return finish(m);
}

// Queue. The canvas is locked and holds the window at its top left; this
// fills the rest, reads its transparency and passes it on. As a still it also
// goes out at once, not as video, whose encoder and decoder take long to start;
// so does the first picture that needs a larger or smaller encoder.
- (void)finish:(CVPixelBufferRef)canvas width:(int)w height:(int)h still:(BOOL)still
{
	uint8_t* base = CVPixelBufferGetBaseAddress(canvas);
	const size_t stride = CVPixelBufferGetBytesPerRow(canvas);
	const int cw = (int)CVPixelBufferGetWidth(canvas), ch = (int)CVPixelBufferGetHeight(canvas);
	MRDPWindowShot* shot = [MRDPWindowShot new];
	shot.width = w;
	shot.height = h;
	shot.mask = [self maskFrom:base stride:stride width:w height:h];
	const BOOL anew = _encoder && (cw != _encoder.width || ch != _encoder.height) && w * h <= STILL_MAX;
	if (still || anew)
	{
		_sentStill = YES;
		if (shot.mask)
			_send(shot.mask);
		// Pictures still being encoded may bring older ones after it.
		if (!anew)
			shot.mask = nil;
		[self sendStill:base stride:stride width:w height:h];
	}
	// Its last column and row go on to the edge: a change of colour right at
	// the window's edge would blur into it.
	for (int y = 0; y < h && cw > w; y++)
	{
		uint8_t* row = base + (size_t)y * stride;
		memset_pattern4(row + w * 4, row + (w - 1) * 4, (size_t)(cw - w) * 4);
	}
	for (int y = h; y < ch; y++)
		memcpy(base + (size_t)y * stride, base + (size_t)(h - 1) * stride, (size_t)cw * 4);
	CVPixelBufferUnlockBaseAddress(canvas, 0);

	if (_pending)
	{
		// The picture this replaces may have carried a new mask.
		if (_pendingShot.mask && !shot.mask)
			shot.mask = _pendingShot.mask;
		CVPixelBufferRelease(_pending);
	}
	_pending = CVPixelBufferRetain(canvas);
	_pendingShot = shot;
	_pendingNs = mrdp_now_ns();
	[self pump];
}

// Queue.
- (void)sendStill:(const uint8_t*)base stride:(size_t)stride width:(int)w height:(int)h
{
	const size_t row = (size_t)w * 4, size = row * (size_t)h;
	NSMutableData* pixels = [NSMutableData dataWithLength:size];
	for (int y = 0; y < h; y++)
		memcpy((uint8_t*)pixels.mutableBytes + (size_t)y * row, base + (size_t)y * stride, row);
	NSMutableData* packed = [NSMutableData dataWithLength:size + 4096];
	const size_t n = compression_encode_buffer(packed.mutableBytes, packed.length, pixels.bytes, size, NULL, COMPRESSION_LZFSE);
	NSMutableData* m = message(MSG_WINDOW_STILL);
	put32(m, _window);
	put16(m, (uint16_t)w);
	put16(m, (uint16_t)h);
	put64(m, mrdp_now_ns());
	put8(m, n ? 1 : 2);
	[m appendBytes:n ? packed.bytes : pixels.bytes length:n ? n : size];
	_send(finish(m));
}

// ---- Encoding ----

// Queue.
- (BOOL)encoderForWidth:(int)w height:(int)h
{
	if (_encoder && _encoder.width == w && _encoder.height == h && _encoder.codec == _codec)
		return YES;
	[_encoder invalidate];
	_encoder = nil;
	int kbps = _kbps;
	if (kbps <= 0)
		kbps = (int)MIN(MAX(6000.0, 0.2 * w * h * _fps / 1000.0), 150000.0);
	for (int codec = _codec; codec <= CODEC_H264 && !_encoder; codec++)
	{
		_encoder = [[MRDPViewerEncoder alloc] initWithCodec:codec width:w height:h fps:_fps bitrateKbps:kbps];
		if (_encoder)
			_codec = codec;
		[_encoder limitKbps:_limitKbps];
	}
	_needKeyframe = YES;
	_outstanding = 0;
	return _encoder != nil;
}

// Queue: as the whole-screen viewer's pump, for one window.
- (void)pump
{
	if (atomic_load(&_stopped))
		return;
	const uint64_t now = mrdp_now_ns();
	if (_outstanding >= _maxInflight && now - _lastAckNs > 1000000000ull)
	{
		_outstanding = 0;
		_needKeyframe = YES;
		_lastAckNs = now;
	}
	if (_outstanding >= _maxInflight)
		return;
	CVPixelBufferRef frame = _pending;
	MRDPWindowShot* shot = _pendingShot;
	uint64_t capturedNs = _pendingNs;
	BOOL refresh = NO;
	if (frame)
	{
		_pending = NULL;
		_pendingShot = nil;
		if (_last)
			CVPixelBufferRelease(_last);
		if (_lastShot.mask && !shot.mask)
			shot.mask = _lastShot.mask;
		_last = frame;
		_lastShot = shot;
		_refreshesLeft = 3;
		_refreshDue = NO;
	}
	else if (_last && (_needKeyframe || (_refreshDue && _refreshesLeft > 0)))
	{
		frame = _last;
		shot = _lastShot;
		capturedNs = now;
		refresh = !_needKeyframe;
		_refreshDue = NO;
		if (refresh)
			_refreshesLeft--;
	}
	else
		return;

	if (_noEncoder || ![self encoderForWidth:(int)CVPixelBufferGetWidth(frame) height:(int)CVPixelBufferGetHeight(frame)])
	{
		if (!_noEncoder)
			MRDP_ERR("window %u: no video encoder: sending still pictures", _window);
		_noEncoder = YES;
		_needKeyframe = NO;
		_refreshesLeft = 0;
		[self stillInstead:frame shot:shot];
		return;
	}
	MRDPViewerPicture* picture = [MRDPViewerPicture new];
	picture.number = ++_next;
	picture.captureNs = capturedNs;
	picture.refresh = refresh;
	const BOOL key = _needKeyframe;
	_needKeyframe = NO;
	if (_outstanding++ == 0)
		_lastAckNs = now;
	MRDPViewerEncoder* encoder = _encoder;
	NSData* mask = shot.mask;
	shot.mask = nil;
	const int w = shot.width, h = shot.height;
	const BOOL ok = [encoder encode:frame
	                        picture:picture
	                       keyframe:key
	                     completion:^(MRDPViewerPicture* done) {
		                     if (done)
			                     [self encoded:done by:encoder mask:mask width:w height:h];
		                     else
			                     dispatch_async(self->_queue, ^{
				                     [self lost:encoder mask:mask shot:shot];
			                     });
	                     }];
	if (!ok)
		[self lost:encoder mask:mask shot:shot];
	if (!refresh || _refreshesLeft > 0)
		[self scheduleRefresh];
}

// Queue. Up to 20 a second.
- (void)stillInstead:(CVPixelBufferRef)frame shot:(MRDPWindowShot*)shot
{
	const uint64_t now = mrdp_now_ns(), gap = 50000000ull;
	if (now - _stillNs < gap)
	{
		if (_stillWaits)
			return;
		_stillWaits = YES;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gap - (now - _stillNs))), _queue, ^{
			self->_stillWaits = NO;
			if (self->_last && !atomic_load(&self->_stopped))
				[self stillInstead:self->_last shot:self->_lastShot];
		});
		return;
	}
	_stillNs = now;
	if (shot.mask)
		_send(shot.mask);
	shot.mask = nil;
	CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
	[self sendStill:CVPixelBufferGetBaseAddress(frame)
	         stride:CVPixelBufferGetBytesPerRow(frame)
	          width:shot.width
	         height:shot.height];
	CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
}

// Queue: the encoder dropped a picture.
- (void)lost:(MRDPViewerEncoder*)encoder mask:(NSData*)mask shot:(MRDPWindowShot*)shot
{
	MRDPWindowShot* next = _pendingShot ?: shot;
	if (!next.mask)
		next.mask = mask;
	if (_encoder != encoder)
		return;
	if (_outstanding > 0)
		_outstanding--;
	_needKeyframe = YES;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC), _queue, ^{
		[self pump];
	});
}

- (void)scheduleRefresh
{
	const uint64_t generation = ++_refreshGeneration;
	__weak MRDPWindowStream* weak = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), _queue, ^{
		MRDPWindowStream* s = weak;
		if (s && s->_refreshGeneration == generation && !s->_pending)
		{
			s->_refreshDue = YES;
			[s pump];
		}
	});
}

// VideoToolbox's thread.
- (void)encoded:(MRDPViewerPicture*)picture
             by:(MRDPViewerEncoder*)encoder
           mask:(NSData*)mask
          width:(int)w
         height:(int)h
{
	if (atomic_load(&_stopped))
		return;
	if (mask)
		_send(mask);
	if (picture.keyframe)
	{
		NSMutableData* f = message(MSG_WINDOW_FORMAT);
		put32(f, _window);
		put8(f, (uint8_t)encoder.codec);
		put32(f, (uint32_t)encoder.width);
		put32(f, (uint32_t)encoder.height);
		put8(f, (uint8_t)picture.parameterSets.count);
		for (NSData* ps in picture.parameterSets)
		{
			put16(f, (uint16_t)ps.length);
			[f appendData:ps];
		}
		_send(finish(f));
	}
	NSMutableData* m = message(MSG_WINDOW_PICTURE);
	put32(m, _window);
	put16(m, (uint16_t)w);
	put16(m, (uint16_t)h);
	put32(m, picture.number);
	put8(m, (uint8_t)((picture.keyframe ? 1 : 0) | (picture.refresh ? 2 : 0)));
	put64(m, picture.captureNs);
	put32(m, (uint32_t)MIN((picture.encodedNs - picture.submitNs) / 1000, UINT32_MAX));
	put32(m, (uint32_t)MIN((picture.submitNs - MIN(picture.captureNs, picture.submitNs)) / 1000, UINT32_MAX));
	[m appendData:picture.data];
	_send(finish(m));
}

- (void)acknowledged:(uint32_t)number decodeUs:(uint32_t)us
{
	dispatch_async(_queue, ^{
		if (self->_outstanding > 0)
			self->_outstanding--;
		self->_lastAckNs = mrdp_now_ns();
		[self pump];
	});
}

- (void)limitKbps:(int)kbps
{
	dispatch_async(_queue, ^{
		self->_limitKbps = kbps;
		[self->_encoder limitKbps:kbps];
	});
}

- (void)needKeyframe
{
	dispatch_async(_queue, ^{
		self->_needKeyframe = YES;
		[self pump];
	});
}

- (void)stop
{
	if (atomic_exchange(&_stopped, true))
		return;
	dispatch_async(_queue, ^{
		[self->_stream stopCaptureWithCompletionHandler:^(NSError* e){
		                                         }];
		self->_stream = nil;
		[self->_keeper stopCaptureWithCompletionHandler:^(NSError* e){
		}];
		self->_keeper = nil;
		[self->_encoder invalidate];
		self->_encoder = nil;
	});
}

@end
