// windowprobe: how macOS captures and controls single windows of another app.
//
//   windowprobe WINTESTAPP [SECTION...]
//
// Starts tools/remoteapps/wintestapp and measures against it: capturing a
// window that is in front, covered, off the screen, minimised or ordered out;
// many windows at once; a window that has just opened (a menu); resizing
// under a running capture; window notifications; and input to a window that is
// covered. Prints one line a finding.

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreMedia/CoreMedia.h>
#import <IOSurface/IOSurface.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <objc/runtime.h>

#include <dlfcn.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <unistd.h>

#include "../remoteapps/winshm.h"

typedef int (*main_conn_fn)(void);
typedef CFArrayRef (*hw_capture_fn)(int cid, const uint32_t* list, int count, uint32_t options);
typedef void (*conn_notify_fn)(uint32_t type, void* data, size_t length, void* context, int cid);
typedef CGError (*reg_conn_notify_fn)(int cid, conn_notify_fn proc, uint32_t type, void* context);
typedef CGError (*req_windows_fn)(int cid, const uint32_t* list, int count);
typedef OSStatus (*psn_for_pid_fn)(pid_t pid, ProcessSerialNumber* psn);
typedef CGError (*set_front_fn)(ProcessSerialNumber* psn, uint32_t wid, uint32_t mode);
typedef CGError (*post_record_fn)(ProcessSerialNumber* psn, uint8_t* bytes);

static main_conn_fn p_conn;
static hw_capture_fn p_capture;
static reg_conn_notify_fn p_notify;
static req_windows_fn p_request;
static psn_for_pid_fn p_psn;
static set_front_fn p_front;
static post_record_fn p_record;

static winshm* g_shm;
static pid_t g_pid;
static int g_stdin = -1;
static NSString* g_log = @"/tmp/wintestapp.log";

static uint64_t now_ns(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static double cpu_ms(void)
{
	struct rusage ru;
	getrusage(RUSAGE_SELF, &ru);
	return (ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * 1e3 + (ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e3;
}

static void run_for(double s)
{
	[NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]];
}

static void tell(NSString* command)
{
	NSString* line = [command stringByAppendingString:@"\n"];
	(void)write(g_stdin, line.UTF8String, strlen(line.UTF8String));
}

static uint32_t wid(int n)
{
	return g_shm->windows[n - 1].windowNumber;
}

static NSUInteger log_mark(void)
{
	return [NSData dataWithContentsOfFile:g_log].length;
}

static void log_since(const char* name, NSUInteger mark)
{
	NSData* d = [NSData dataWithContentsOfFile:g_log];
	if (d.length <= mark)
	{
		printf("%s: (nothing logged)\n", name);
		return;
	}
	NSString* s = [[NSString alloc] initWithData:[d subdataWithRange:NSMakeRange(mark, d.length - mark)]
	                                    encoding:NSUTF8StringEncoding];
	int shown = 0;
	for (NSString* line in [s componentsSeparatedByString:@"\n"])
	{
		const NSRange sp = [line rangeOfString:@" "];
		if (sp.location == NSNotFound || shown++ > 12)
			continue;
		printf("%s: %s\n", name, [line substringFromIndex:sp.location + 1].UTF8String);
	}
	fflush(stdout);
}

static NSString* pct(NSMutableArray<NSNumber*>* v)
{
	if (!v.count)
		return @"n/a";
	[v sortUsingSelector:@selector(compare:)];
	return [NSString stringWithFormat:@"p50 %.1f p95 %.1f max %.1f ms (n=%lu)", v[v.count / 2].doubleValue,
	                                  v[(NSUInteger)(0.95 * (v.count - 1))].doubleValue, v.lastObject.doubleValue,
	                                  (unsigned long)v.count];
}

static void print_image(const char* name, CGImageRef image, size_t maxSide)
{
	if (!image)
		return;
	size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
	const double k = MIN(1.0, (double)maxSide / MAX(w, h));
	const size_t ow = MAX(1, (size_t)(w * k)), oh = MAX(1, (size_t)(h * k));
	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef c = CGBitmapContextCreate(NULL, ow, oh, 8, 0, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
	CGColorSpaceRelease(cs);
	CGContextDrawImage(c, CGRectMake(0, 0, ow, oh), image);
	CGImageRef small = CGBitmapContextCreateImage(c);
	CGContextRelease(c);
	NSBitmapImageRep* rep = [[NSBitmapImageRep alloc] initWithCGImage:small];
	CGImageRelease(small);
	NSData* png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
	printf("IMAGE %s %zux%zu %s\n", name, w, h, [png base64EncodedStringWithOptions:0].UTF8String);
	fflush(stdout);
}

static SCShareableContent* content(BOOL onScreenOnly, double* ms)
{
	__block SCShareableContent* out = nil;
	const uint64_t t = now_ns();
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[SCShareableContent getShareableContentExcludingDesktopWindows:NO
	                                           onScreenWindowsOnly:onScreenOnly
	                                             completionHandler:^(SCShareableContent* c, NSError* e) {
		                                             out = c;
		                                             dispatch_semaphore_signal(done);
	                                             }];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
	if (ms)
		*ms = (now_ns() - t) / 1e6;
	return out;
}

static SCWindow* sc_window(uint32_t number)
{
	for (SCWindow* w in content(NO, NULL).windows)
		if (w.windowID == number)
			return w;
	return nil;
}

// ---- One captured stream ----

@interface Tap : NSObject <SCStreamOutput, SCStreamDelegate>
@property(nonatomic) int window; // whose patch to read (1...)
@property(nonatomic) CGPoint origin; // added to the patch's place, points
@property(nonatomic) NSMutableArray<NSNumber*>* latency;
@property(nonatomic) int frames;
@property(nonatomic) int last;
@property(nonatomic) uint64_t firstNs;
@property(nonatomic) NSDictionary* info;
@property(nonatomic) size_t width, height;
@property(nonatomic) SCStream* stream;
@property(nonatomic) CGImageRef image;
@property(nonatomic) BOOL keepImage;
@property(nonatomic) BOOL trace;
@property(nonatomic) int unreadable;
@end

@implementation Tap
- (instancetype)init
{
	self = [super init];
	_latency = [NSMutableArray array];
	_last = -1;
	return self;
}
- (void)stream:(SCStream*)s didStopWithError:(NSError*)e
{
	printf("stream stopped: %s\n", e.localizedDescription.UTF8String);
}
- (void)stream:(SCStream*)s didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type
{
	const uint64_t t = now_ns();
	CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
	if (!atts || !CFArrayGetCount(atts))
		return;
	NSDictionary* info = (__bridge NSDictionary*)CFArrayGetValueAtIndex(atts, 0);
	if ([info[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete)
		return;
	CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
	if (!pb)
		return;
	_frames++;
	if (!_firstNs)
		_firstNs = t;
	self.info = info;
	_width = CVPixelBufferGetWidth(pb);
	_height = CVPixelBufferGetHeight(pb);
	CGRect rect = CGRectZero;
	CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[SCStreamFrameInfoContentRect], &rect);
	const double scale = [info[SCStreamFrameInfoScaleFactor] doubleValue] * [info[SCStreamFrameInfoContentScale] doubleValue];
	if (_trace)
	{
		CGRect sr = CGRectZero;
		CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[SCStreamFrameInfoScreenRect], &sr);
		printf("  frame %d at %llu: %zux%zu content %.0f,%.0f %.0fx%.0f scale %.2f screen %.0f,%.0f %.0fx%.0f\n", _frames,
		       (unsigned long long)(t / 1000000), _width, _height, rect.origin.x, rect.origin.y, rect.size.width,
		       rect.size.height, scale, sr.origin.x, sr.origin.y, sr.size.width, sr.size.height);
	}
	CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
	const uint8_t* base = CVPixelBufferGetBaseAddress(pb);
	const size_t stride = CVPixelBufferGetBytesPerRow(pb);
	if (_window)
	{
		winshm_window* w = &g_shm->windows[_window - 1];
		const size_t x = (size_t)((rect.origin.x + _origin.x + w->x) * scale);
		const size_t y = (size_t)((rect.origin.y + _origin.y + w->y) * scale);
		if (x < _width && y < _height)
		{
			const int level = winshm_level(base[y * stride + x * 4 + 1]);
			if (level < 0)
				_unreadable++;
			else if (level != _last)
			{
				const uint64_t drawn = w->commitNs[level];
				if (drawn && t > drawn && t - drawn < 1000000000ull)
					[_latency addObject:@((t - drawn) / 1e6)];
				_last = level;
			}
		}
	}
	if (_keepImage)
	{
		CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		CGContextRef c = CGBitmapContextCreate((void*)base, _width, _height, 8, stride, cs,
		                                       kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
		CGColorSpaceRelease(cs);
		if (_image)
			CGImageRelease(_image);
		_image = CGBitmapContextCreateImage(c);
		CGContextRelease(c);
	}
	CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
}
@end

static double display_scale(void)
{
	CGDisplayModeRef m = CGDisplayCopyDisplayMode(CGMainDisplayID());
	const double s = (double)CGDisplayModeGetPixelWidth(m) / CGDisplayModeGetWidth(m);
	CGDisplayModeRelease(m);
	return s;
}

static SCStreamConfiguration* config(size_t w, size_t h, BOOL fit)
{
	SCStreamConfiguration* c = [SCStreamConfiguration new];
	c.width = w;
	c.height = h;
	c.scalesToFit = fit;
	c.showsCursor = NO;
	c.pixelFormat = kCVPixelFormatType_32BGRA;
	c.colorSpaceName = kCGColorSpaceSRGB;
	c.minimumFrameInterval = CMTimeMake(1, 60);
	c.queueDepth = 6;
	c.captureResolution = SCCaptureResolutionBest;
	c.ignoreShadowsSingleWindow = YES;
	c.backgroundColor = NSColor.clearColor.CGColor;
	return c;
}

static Tap* start(SCContentFilter* filter, SCStreamConfiguration* c, int window, double* ms)
{
	Tap* t = [Tap new];
	t.window = window;
	static dispatch_queue_t q;
	if (!q)
		q = dispatch_queue_create("probe", DISPATCH_QUEUE_SERIAL);
	t.stream = [[SCStream alloc] initWithFilter:filter configuration:c delegate:t];
	NSError* e = nil;
	[t.stream addStreamOutput:t type:SCStreamOutputTypeScreen sampleHandlerQueue:q error:&e];
	const uint64_t began = now_ns();
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	__block NSError* failed = nil;
	[t.stream startCaptureWithCompletionHandler:^(NSError* err) {
		failed = err;
		dispatch_semaphore_signal(done);
	}];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
	if (ms)
		*ms = (now_ns() - began) / 1e6;
	if (failed || e)
		printf("start failed: %s\n", (failed ?: e).localizedDescription.UTF8String);
	return t;
}

static void stop(Tap* t)
{
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[t.stream stopCaptureWithCompletionHandler:^(NSError* e) {
		dispatch_semaphore_signal(done);
	}];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
}

static Tap* start_window(int n, double* ms)
{
	SCWindow* w = sc_window(wid(n));
	if (!w)
	{
		printf("window %d is not listed\n", n);
		return nil;
	}
	const double k = display_scale();
	return start([[SCContentFilter alloc] initWithDesktopIndependentWindow:w],
	             config((size_t)(w.frame.size.width * k), (size_t)(w.frame.size.height * k), YES), n, ms);
}

static void measure(const char* name, Tap* t, double seconds)
{
	[t.latency removeAllObjects];
	t.frames = 0;
	t.unreadable = 0;
	run_for(seconds);
	NSMutableArray* copy = [t.latency mutableCopy];
	printf("%s: draw->frame %s, %.1f fps, %d unreadable\n", name, pct(copy).UTF8String, t.frames / seconds, t.unreadable);
	fflush(stdout);
}

// ---- Sections ----

static NSWindow* g_cover;

static void cover(BOOL on)
{
	if (on)
	{
		if (!g_cover)
		{
			g_cover = [[NSWindow alloc] initWithContentRect:NSScreen.mainScreen.frame
			                                      styleMask:NSWindowStyleMaskBorderless
			                                        backing:NSBackingStoreBuffered
			                                          defer:NO];
			g_cover.backgroundColor = NSColor.orangeColor;
			g_cover.opaque = YES;
			g_cover.releasedWhenClosed = NO;
			g_cover.level = NSNormalWindowLevel + 1;
		}
		[g_cover orderFrontRegardless];
	}
	else
		[g_cover orderOut:nil];
	run_for(0.4);
}

static void latency_section(void)
{
	SCDisplay* d = content(YES, NULL).displays.firstObject;
	const double k = display_scale();
	const CGSize pts = CGDisplayBounds(CGMainDisplayID()).size;
	tell(@"front 1");
	run_for(0.5);
	NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid(1)));
	CGRect f = CGRectZero;
	CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)[list.firstObject objectForKey:(id)kCGWindowBounds], &f);

	double ms = 0;
	Tap* t = start([[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]],
	               config((size_t)(pts.width * k), (size_t)(pts.height * k), YES), 1, &ms);
	t.origin = f.origin;
	run_for(0.5);
	measure("latency display", t, 4);
	stop(t);

	NSArray* apps = content(YES, NULL).applications;
	SCRunningApplication* mine = nil;
	for (SCRunningApplication* a in apps)
		if (a.processID == g_pid)
			mine = a;
	if (mine)
	{
		t = start([[SCContentFilter alloc] initWithDisplay:d includingApplications:@[ mine ] exceptingWindows:@[]],
		          config((size_t)(pts.width * k), (size_t)(pts.height * k), YES), 1, &ms);
		t.origin = f.origin;
		run_for(0.5);
		measure("latency app-on-display", t, 4);
		cover(YES);
		measure("latency app-on-display covered by another app", t, 3);
		cover(NO);
		stop(t);
	}

	t = start_window(1, &ms);
	printf("window stream started in %.1f ms\n", ms);
	run_for(0.5);
	t.keepImage = YES;
	run_for(0.2);
	t.keepImage = NO;
	print_image("window", t.image, 460);
	NSUInteger mark = log_mark();
	measure("latency window in front", t, 4);
	cover(YES);
	measure("latency window covered", t, 4);
	log_since("covered while captured", mark);
	cover(NO);
	tell(@"move 1 5000 5000");
	run_for(0.5);
	mark = log_mark();
	measure("latency window moved off the screen", t, 3);
	log_since("off screen", mark);
	tell(@"move 1 40 60");
	run_for(0.5);
	tell(@"out 1");
	run_for(0.5);
	measure("latency window ordered out", t, 3);
	tell(@"front 1");
	run_for(0.5);
	mark = log_mark();
	tell(@"mini 1");
	run_for(1.5);
	measure("latency window minimised", t, 3);
	log_since("minimised", mark);
	tell(@"unmini 1");
	run_for(1.5);
	measure("latency window back", t, 2);
	stop(t);
	mark = log_mark();
	cover(YES);
	run_for(1);
	log_since("covered while not captured", mark);
	cover(NO);
}

static void many_section(void)
{
	for (int i = 2; i <= 16; i++)
		tell(@"new");
	run_for(2);
	for (int n = 1; n <= 16; n *= 2)
	{
		NSMutableArray<Tap*>* taps = [NSMutableArray array];
		for (int i = 1; i <= n; i++)
		{
			Tap* t = start_window(i, NULL);
			if (t)
				[taps addObject:t];
		}
		run_for(1);
		for (Tap* t in taps)
		{
			[t.latency removeAllObjects];
			t.frames = 0;
		}
		const double cpu = cpu_ms();
		run_for(4);
		const double used = cpu_ms() - cpu;
		NSMutableArray* all = [NSMutableArray array];
		int frames = 0;
		for (Tap* t in taps)
		{
			[all addObjectsFromArray:[t.latency copy]];
			frames += t.frames;
		}
		printf("%d window streams: draw->frame %s, %.1f fps each, %.1f%% CPU here\n", (int)taps.count, pct(all).UTF8String,
		       frames / 4.0 / MAX(1, taps.count), used / 40);
		fflush(stdout);
		for (Tap* t in taps)
			stop(t);
	}
	for (int i = 3; i <= 16; i++)
		tell([NSString stringWithFormat:@"close %d", i]);
	run_for(0.5);
}

static uint32_t newest_menu(void)
{
	NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
	for (NSDictionary* w in list)
		if ([w[(id)kCGWindowOwnerPID] intValue] == g_pid && [w[(id)kCGWindowLayer] intValue] >= 100)
			return [w[(id)kCGWindowNumber] unsignedIntValue];
	return 0;
}

static void escape_key(void)
{
	for (int down = 1; down >= 0; down--)
	{
		CGEventRef e = CGEventCreateKeyboardEvent(NULL, 53, down);
		CGEventPost(kCGHIDEventTap, e);
		CFRelease(e);
	}
}

static void menu_section(void)
{
	tell(@"front 1");
	run_for(0.5);
	SCDisplay* d = content(YES, NULL).displays.firstObject;
	const double k = display_scale();
	const CGSize pts = CGDisplayBounds(CGMainDisplayID()).size;
	SCRunningApplication* mine = nil;
	for (SCRunningApplication* a in content(YES, NULL).applications)
		if (a.processID == g_pid)
			mine = a;
	tell(@"freeze 1 5");
	tell(@"freeze 2 5");
	run_for(0.3);
	Tap* overlay = mine ? start([[SCContentFilter alloc] initWithDisplay:d includingApplications:@[ mine ] exceptingWindows:@[]],
	                            config((size_t)(pts.width * k), (size_t)(pts.height * k), YES), 0, NULL)
	                    : nil;
	run_for(1);
	for (int round = 0; round < 3; round++)
	{
		overlay.firstNs = 0;
		overlay.frames = 0;
		const uint64_t before = now_ns();
		tell(@"popup 1");
		uint32_t menu = 0;
		while (!(menu = newest_menu()) && now_ns() - before < 3000000000ull)
			usleep(1000);
		const uint64_t seen = now_ns();
		const uint64_t commanded = g_shm->commandNs;
		uint64_t t0 = now_ns();
		CFArrayRef images = p_capture ? p_capture(p_conn(), &menu, 1, (1 << 11) | (1 << 8)) : NULL;
		const double hw = (now_ns() - t0) / 1e6;
		double listMs = 0;
		SCShareableContent* c = content(YES, &listMs);
		SCWindow* w = nil;
		for (SCWindow* x in c.windows)
			if (x.windowID == menu)
				w = x;
		double startMs = 0;
		Tap* t = w ? start([[SCContentFilter alloc] initWithDesktopIndependentWindow:w],
		                   config((size_t)(w.frame.size.width * k), (size_t)(w.frame.size.height * k), YES), 0, &startMs)
		           : nil;
		run_for(0.8);
		printf("menu round %d: listed %.1f ms after the command, SLSHWCaptureWindowList %.1f ms, shareable content %.1f ms, "
		       "stream start %.1f ms, its first frame %.1f ms after listed; app-on-display stream %.1f ms after the command\n",
		       round, (seen - commanded) / 1e6, hw, listMs, startMs, t.firstNs ? (t.firstNs - seen) / 1e6 : -1,
		       overlay.firstNs ? ((double)overlay.firstNs - commanded) / 1e6 : -1);
		if (w)
			printf("menu window: '%s' layer %ld %.0fx%.0f, a %s\n", w.title.UTF8String, (long)w.windowLayer, w.frame.size.width,
			       w.frame.size.height, w.owningApplication.applicationName.UTF8String);
		fflush(stdout);
		if (round == 0)
		{
			if (images && CFArrayGetCount(images))
				print_image("menu-hw", (CGImageRef)CFArrayGetValueAtIndex(images, 0), 300);
			t0 = now_ns();
			dispatch_semaphore_t done = dispatch_semaphore_create(0);
			__block CGImageRef shot = NULL;
			if (w)
				[SCScreenshotManager
				    captureImageWithFilter:[[SCContentFilter alloc] initWithDesktopIndependentWindow:w]
				             configuration:config((size_t)(w.frame.size.width * k), (size_t)(w.frame.size.height * k), YES)
				         completionHandler:^(CGImageRef image, NSError* e) {
					         shot = image ? CGImageRetain(image) : NULL;
					         dispatch_semaphore_signal(done);
				         }];
			dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
			printf("SCScreenshotManager: %.1f ms\n", (now_ns() - t0) / 1e6);
			print_image("menu-sck", shot, 300);
			overlay.keepImage = YES;
			escape_key();
			run_for(0.1);
			overlay.keepImage = NO;
		}
		if (images)
			CFRelease(images);
		if (t)
			stop(t);
		escape_key();
		run_for(0.6);
	}
	if (overlay)
		stop(overlay);
	tell(@"thaw 1");
	tell(@"thaw 2");
}

static void resize_section(void)
{
	tell(@"front 1");
	run_for(0.3);
	const double k = display_scale();
	SCWindow* w = sc_window(wid(1));
	Tap* t = start([[SCContentFilter alloc] initWithDesktopIndependentWindow:w], config((size_t)(1000 * k), (size_t)(700 * k), NO), 1, NULL);
	run_for(0.5);
	tell(@"freeze 1 5");
	run_for(0.3);
	t.trace = YES;
	printf("a 1000x700 stream that does not scale, and the window resized under it:\n");
	for (int i = 0; i < 4; i++)
	{
		printf("  size command at %llu\n", (unsigned long long)(now_ns() / 1000000));
		tell([NSString stringWithFormat:@"size 1 %d %d", 500 + 60 * i, 340 + 40 * i]);
		run_for(0.4);
	}
	t.keepImage = YES;
	tell(@"thaw 1");
	t.trace = NO;
	run_for(0.3);
	t.keepImage = NO;
	print_image("resized", t.image, 400);
	SCStreamConfiguration* c = config((size_t)(800 * k), (size_t)(600 * k), NO);
	const uint64_t t0 = now_ns();
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[t.stream updateConfiguration:c completionHandler:^(NSError* e) {
		dispatch_semaphore_signal(done);
	}];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
	printf("updateConfiguration: %.1f ms\n", (now_ns() - t0) / 1e6);
	run_for(0.3);
	printf("frames are now %zux%zu\n", t.width, t.height);
	stop(t);
	tell(@"size 1 460 328");
	run_for(0.3);

	AXUIElementRef app = AXUIElementCreateApplication(g_pid);
	CFTypeRef windows = NULL;
	AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &windows);
	if (windows && CFArrayGetCount(windows))
	{
		AXUIElementRef aw = (AXUIElementRef)CFArrayGetValueAtIndex(windows, 0);
		NSMutableArray* times = [NSMutableArray array];
		for (int i = 0; i < 20; i++)
		{
			CGSize s = CGSizeMake(460 + i * 5, 330 + i * 3);
			AXValueRef v = AXValueCreate(kAXValueTypeCGSize, &s);
			const uint64_t a = now_ns();
			AXUIElementSetAttributeValue(aw, kAXSizeAttribute, v);
			[times addObject:@((now_ns() - a) / 1e6)];
			CFRelease(v);
		}
		printf("setting a window's size through accessibility: %s\n", pct(times).UTF8String);
		CGSize big = CGSizeMake(3000, 2000);
		AXValueRef v = AXValueCreate(kAXValueTypeCGSize, &big);
		AXUIElementSetAttributeValue(aw, kAXSizeAttribute, v);
		CFRelease(v);
		run_for(0.4);
		printf("asked for 3000x2000 on a %.0fx%.0f screen: got %.0fx%.0f\n", CGDisplayBounds(CGMainDisplayID()).size.width,
		       CGDisplayBounds(CGMainDisplayID()).size.height, g_shm->windows[0].width, g_shm->windows[0].height);
	}
	if (windows)
		CFRelease(windows);
	CFRelease(app);
	tell(@"size 1 460 328");
	tell(@"move 1 40 60");
	run_for(0.3);
}

static uint64_t g_noteNs[2048];
static int g_notes[2048];
static uint64_t g_firstNote[2048];

static void on_note(uint32_t type, void* data, size_t length, void* context, int cid)
{
	if (type < 2048)
	{
		if (!g_firstNote[type])
			g_firstNote[type] = now_ns();
		g_notes[type]++;
		g_noteNs[type] = now_ns();
	}
}

static void show_notes(const char* what)
{
	run_for(0.5);
	printf("%s:", what);
	for (int i = 0; i < 2048; i++)
		if (g_notes[i])
			printf(" %d x%d (%.1f ms)", i, g_notes[i], ((double)g_firstNote[i] - g_shm->commandNs) / 1e6);
	printf("\n");
	fflush(stdout);
	memset(g_notes, 0, sizeof(g_notes));
	memset(g_firstNote, 0, sizeof(g_firstNote));
}

static void notify_section(void)
{
	if (!p_notify || !p_request)
	{
		printf("no SkyLight notifications: %p %p\n", (void*)p_notify, (void*)p_request);
		return;
	}
	for (uint32_t type = 700; type < 1600; type++)
		p_notify(p_conn(), on_note, type, NULL);
	const uint32_t two[2] = { wid(1), wid(2) };
	p_request(p_conn(), two, 2);
	run_for(0.5);
	memset(g_notes, 0, sizeof(g_notes));
	memset(g_firstNote, 0, sizeof(g_firstNote));
	tell(@"move 1 60 80");
	show_notes("SkyLight on move");
	tell(@"size 1 500 350");
	show_notes("SkyLight on resize");
	tell(@"front 2");
	show_notes("SkyLight on order front");
	tell(@"title 1 Another Title");
	show_notes("SkyLight on title");
	tell(@"new");
	show_notes("SkyLight on new window");
	tell(@"popup 1");
	show_notes("SkyLight on menu open");
	escape_key();
	show_notes("SkyLight on menu close");
	tell(@"mini 1");
	run_for(1);
	show_notes("SkyLight on minimise");
	tell(@"unmini 1");
	run_for(1);
	show_notes("SkyLight on restore");
	NSMutableArray* times = [NSMutableArray array];
	for (int i = 0; i < 30; i++)
	{
		const uint64_t a = now_ns();
		CFArrayRef l = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
		if (l)
			CFRelease(l);
		[times addObject:@((now_ns() - a) / 1e6)];
	}
	printf("CGWindowListCopyWindowInfo: %s\n", pct(times).UTF8String);
}

// ---- Input ----

static void make_key(uint32_t number, uint32_t mode)
{
	ProcessSerialNumber psn = { 0 };
	p_psn(g_pid, &psn);
	p_front(&psn, number, mode);
	uint8_t b[0xf8] = { 0 };
	b[0x04] = 0xf8;
	b[0x3a] = 0x10;
	memcpy(b + 0x3c, &number, 4);
	memset(b + 0x20, 0xff, 0x10);
	b[0x08] = 0x01;
	p_record(&psn, b);
	b[0x08] = 0x02;
	p_record(&psn, b);
}

static void click_pid(uint32_t number, CGPoint global, BOOL toPid)
{
	for (int i = 0; i < 3; i++)
	{
		const CGEventType type = i == 0 ? kCGEventMouseMoved : i == 1 ? kCGEventLeftMouseDown : kCGEventLeftMouseUp;
		CGEventRef e = CGEventCreateMouseEvent(NULL, type, global, kCGMouseButtonLeft);
		CGEventSetIntegerValueField(e, kCGMouseEventClickState, i ? 1 : 0);
		if (toPid)
		{
			CGEventSetIntegerValueField(e, kCGMouseEventWindowUnderMousePointer, number);
			CGEventSetIntegerValueField(e, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, number);
			CGEventPostToPid(g_pid, e);
		}
		else
			CGEventPost(kCGHIDEventTap, e);
		CFRelease(e);
		run_for(0.03);
	}
}

static CGRect frame_of(uint32_t number)
{
	NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, number));
	CGRect f = CGRectZero;
	if (list.count)
		CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)list.firstObject[(id)kCGWindowBounds], &f);
	return f;
}

static void input_section(void)
{
	tell(@"move 1 40 60");
	tell(@"move 2 40 60");
	tell(@"front 2");
	run_for(0.5);
	const CGRect f = frame_of(wid(1));
	const CGPoint pad = CGPointMake(f.origin.x + 200, f.origin.y + 120);

	NSUInteger mark = log_mark();
	click_pid(wid(1), pad, YES);
	run_for(0.3);
	log_since("click posted to the app, for window 1 covered by its window 2", mark);

	cover(YES);
	[NSApp activateIgnoringOtherApps:YES];
	run_for(0.3);
	mark = log_mark();
	click_pid(wid(1), pad, YES);
	run_for(0.3);
	log_since("the same while another app is in front", mark);

	mark = log_mark();
	CGEventRef s = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 1, -20);
	CGEventSetLocation(s, pad);
	CGEventSetIntegerValueField(s, kCGMouseEventWindowUnderMousePointer, wid(1));
	CGEventSetIntegerValueField(s, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, wid(1));
	CGEventPostToPid(g_pid, s);
	CFRelease(s);
	run_for(0.3);
	log_since("scroll posted to the app, for covered window 1", mark);

	mark = log_mark();
	for (int down = 1; down >= 0; down--)
	{
		CGEventRef e = CGEventCreateKeyboardEvent(NULL, 0, down);
		CGEventPostToPid(g_pid, e);
		CFRelease(e);
	}
	run_for(0.3);
	log_since("key posted to the app while another is in front", mark);
	cover(NO);

	if (p_psn && p_front && p_record)
	{
		mark = log_mark();
		uint64_t t = now_ns();
		make_key(wid(1), 0x200);
		printf("make_key took %.1f ms\n", (now_ns() - t) / 1e6);
		run_for(0.3);
		log_since("_SLPSSetFrontProcessWithOptions(window 1)", mark);
		NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
		for (NSDictionary* w in list)
			if ([w[(id)kCGWindowOwnerPID] intValue] == g_pid && [w[(id)kCGWindowLayer] intValue] == 0)
			{
				printf("frontmost of the app is now window number %u (window 1 is %u)\n",
				       [w[(id)kCGWindowNumber] unsignedIntValue], wid(1));
				break;
			}
		mark = log_mark();
		click_pid(wid(1), pad, NO);
		run_for(0.3);
		log_since("then a click through the HID tap", mark);
	}
	else
		printf("no SLPS functions: %p %p %p\n", (void*)p_psn, (void*)p_front, (void*)p_record);

	AXUIElementRef sys = AXUIElementCreateSystemWide();
	NSMutableArray* times = [NSMutableArray array];
	const CGPoint spots[] = { { f.origin.x + 230, f.origin.y + 14 }, { f.origin.x + 20, f.origin.y + 14 }, pad,
		                      { f.origin.x + 60, f.origin.y + 232 }, { f.origin.x + 300, f.origin.y + 300 } };
	const char* names[] = { "title bar", "close button", "pad", "Press button", "background" };
	for (int i = 0; i < 5; i++)
	{
		AXUIElementRef el = NULL;
		const uint64_t a = now_ns();
		const AXError err = AXUIElementCopyElementAtPosition(sys, spots[i].x, spots[i].y, &el);
		CFTypeRef role = NULL, sub = NULL;
		if (el)
		{
			AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &role);
			AXUIElementCopyAttributeValue(el, kAXSubroleAttribute, &sub);
		}
		[times addObject:@((now_ns() - a) / 1e6)];
		printf("accessibility element at the %s: %s %s (%d)\n", names[i], role ? [(__bridge id)role description].UTF8String : "-",
		       sub ? [(__bridge id)sub description].UTF8String : "-", err);
		if (role)
			CFRelease(role);
		if (sub)
			CFRelease(sub);
		if (el)
			CFRelease(el);
	}
	printf("hit test through accessibility: %s\n", pct(times).UTF8String);
	CFRelease(sys);
}

// ---- Which windows real apps have ----

static void dump_app(pid_t pid, const char* when)
{
	printf("windows %s:\n", when);
	NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
	for (NSDictionary* w in list)
	{
		CGRect b = CGRectZero;
		CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &b);
		const int layer = [w[(id)kCGWindowLayer] intValue];
		if (layer < 0 || layer > 2000)
			continue;
		printf("  %6u pid %5d%s %-28s layer %4d %.0f,%.0f %.0fx%.0f alpha %.2f '%s'\n", [w[(id)kCGWindowNumber] unsignedIntValue],
		       [w[(id)kCGWindowOwnerPID] intValue], [w[(id)kCGWindowOwnerPID] intValue] == pid ? "*" : " ",
		       [w[(id)kCGWindowOwnerName] UTF8String], layer, b.origin.x, b.origin.y, b.size.width, b.size.height,
		       [w[(id)kCGWindowAlpha] doubleValue], [w[(id)kCGWindowName] UTF8String] ?: "");
	}
	fflush(stdout);
}

static void shot(const char* name, uint32_t number, size_t side)
{
	CFArrayRef images = p_capture ? p_capture(p_conn(), &number, 1, (1 << 11) | (1 << 8)) : NULL;
	if (images && CFArrayGetCount(images))
		print_image(name, (CGImageRef)CFArrayGetValueAtIndex(images, 0), side);
	if (images)
		CFRelease(images);
}

static void windows_section(void)
{
	tell(@"front 1");
	run_for(0.5);
	dump_app(g_pid, "of the test app");
	tell(@"sheet 1");
	run_for(1);
	dump_app(g_pid, "with a sheet");
	escape_key();
	run_for(0.7);
	tell(@"popover 1");
	run_for(1);
	dump_app(g_pid, "with a popover");
	NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
	for (NSDictionary* w in list)
		if ([w[(id)kCGWindowOwnerPID] intValue] == g_pid)
		{
			shot("popover", [w[(id)kCGWindowNumber] unsignedIntValue], 260);
			break;
		}
	escape_key();
	run_for(0.7);
	tell(@"openpanel 1");
	run_for(2.5);
	dump_app(g_pid, "with an open panel");
	escape_key();
	run_for(0.7);

	for (NSString* path in @[ @"/System/Applications/TextEdit.app", @"/System/Applications/Calculator.app", @"/Applications/Safari.app" ])
	{
		NSWorkspaceOpenConfiguration* oc = [NSWorkspaceOpenConfiguration configuration];
		__block pid_t pid = 0;
		[NSWorkspace.sharedWorkspace openApplicationAtURL:[NSURL fileURLWithPath:path]
		                                    configuration:oc
		                                completionHandler:^(NSRunningApplication* a, NSError* e) {
			                                pid = a.processIdentifier;
		                                }];
		run_for(6);
		dump_app(pid, path.lastPathComponent.UTF8String);
		[[NSRunningApplication runningApplicationWithProcessIdentifier:pid] terminate];
		run_for(0.5);
	}
}

static void class_section(void)
{
	for (NSString* name in @[ @"SCWindow", @"SCContentFilter", @"SCStreamConfiguration", @"SCShareableContent", @"SCStream" ])
	{
		Class c = NSClassFromString(name);
		unsigned n = 0;
		Method* m = class_copyMethodList(c, &n);
		NSMutableArray* names = [NSMutableArray array];
		for (unsigned i = 0; i < n; i++)
			[names addObject:NSStringFromSelector(method_getName(m[i]))];
		free(m);
		m = class_copyMethodList(object_getClass(c), &n);
		for (unsigned i = 0; i < n; i++)
			[names addObject:[@"+" stringByAppendingString:NSStringFromSelector(method_getName(m[i]))]];
		free(m);
		[names sortUsingSelector:@selector(compare:)];
		printf("class %s: %s\n", name.UTF8String, [names componentsJoinedByString:@" "].UTF8String);
	}
}

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		if (argc < 2)
			return 2;
		setvbuf(stdout, NULL, _IOLBF, 0);
		void* sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
		p_conn = dlsym(sky, "SLSMainConnectionID");
		p_capture = dlsym(sky, "SLSHWCaptureWindowList");
		p_notify = dlsym(sky, "SLSRegisterConnectionNotifyProc");
		p_request = dlsym(sky, "SLSRequestNotificationsForWindows");
		p_front = dlsym(sky, "_SLPSSetFrontProcessWithOptions");
		p_record = dlsym(sky, "SLPSPostEventRecordTo");
		p_psn = dlsym(RTLD_DEFAULT, "GetProcessForPID");
		[NSApplication sharedApplication];
		[NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
		[NSApp finishLaunching];

		NSTask* task = [NSTask new];
		task.executableURL = [NSURL fileURLWithPath:@(argv[1])];
		task.arguments = @[ @"--shm", @"/tmp/wintestapp.shm", @"--log", g_log, @"--windows", @"2" ];
		NSPipe* in = [NSPipe pipe];
		task.standardInput = in;
		g_stdin = in.fileHandleForWriting.fileDescriptor;
		NSError* e = nil;
		if (![task launchAndReturnError:&e])
		{
			printf("cannot start the test app: %s\n", e.localizedDescription.UTF8String);
			return 1;
		}
		g_pid = task.processIdentifier;
		run_for(3);
		const int fd = open("/tmp/wintestapp.shm", O_RDONLY);
		g_shm = mmap(NULL, sizeof(winshm), PROT_READ, MAP_SHARED, fd, 0);
		close(fd);
		if (g_shm == MAP_FAILED || g_shm->magic != WINSHM_MAGIC)
		{
			printf("the test app did not start\n");
			return 1;
		}
		printf("macOS %s, display %.0fx%.0f points at %.1fx; accessibility %d, screen recording %d\n",
		       NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String, CGDisplayBounds(CGMainDisplayID()).size.width,
		       CGDisplayBounds(CGMainDisplayID()).size.height, display_scale(), AXIsProcessTrusted(), CGPreflightScreenCaptureAccess());

		struct
		{
			const char* name;
			void (*run)(void);
		} sections[] = { { "classes", class_section }, { "latency", latency_section }, { "menu", menu_section },
			             { "resize", resize_section }, { "notify", notify_section }, { "input", input_section },
			             { "windows", windows_section }, { "many", many_section } };
		for (size_t i = 0; i < sizeof(sections) / sizeof(sections[0]); i++)
		{
			BOOL wanted = argc == 2;
			for (int a = 2; a < argc; a++)
				wanted = wanted || !strcmp(argv[a], sections[i].name);
			if (!wanted)
				continue;
			printf("==== %s\n", sections[i].name);
			fflush(stdout);
			@autoreleasepool
			{
				sections[i].run();
			}
		}
		tell(@"quit");
		run_for(0.3);
		[task terminate];
	}
	return 0;
}
