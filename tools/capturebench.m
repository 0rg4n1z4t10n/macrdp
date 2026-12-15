// capturebench: measures how quickly screen capture APIs see a change.
//
// It puts a small window on screen whose colour changes every few
// milliseconds, captures the display with each backend, reads the window's
// colour back from every captured frame, and reports:
//  - draw->capture: from committing a new colour to receiving a frame showing it
//    (includes WindowServer compositing, so it is what a remote user waits for
//    before encoding even starts);
//  - display->arrival: from the frame's display time (as reported by the API)
//    to its delivery to us;
//  - frame rate and the gaps between frames (pacing);
//  - CPU time this process used.
//
// Backends: ScreenCaptureKit (sck) and the older CGDisplayStream (cgds, loaded
// at run time because newer SDKs no longer declare it).
//
// Usage: capturebench [--seconds N] [--fps N] [--backend sck|cgds|all]
//        capturebench --animate-only SECONDS --shm FILE
//          (only animate, recording draw times for rdptest --latency FILE)
//        capturebench --hold-test MS
//          (animates, then stops on one picture, while a slow consumer keeps
//          each frame for MS milliseconds; reports whether that last picture
//          ever arrives, keeping the frames and with copies released at once)

#import <AppKit/AppKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <dlfcn.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "latency_shm.h"
#include <mach/mach_time.h>
#include <sys/resource.h>

#define LEVELS 50

static mach_timebase_info_data_t g_timebase;

static double mach_ms(uint64_t t)
{
	return (double)t * g_timebase.numer / g_timebase.denom / 1e6;
}

static double now_ms(void)
{
	return mach_ms(mach_absolute_time());
}

static double cpu_ms(void)
{
	struct rusage ru;
	getrusage(RUSAGE_SELF, &ru);
	return (ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * 1e3 +
	       (ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e3;
}

// Level i is drawn as grey (20 + 4 i), so captured luma maps back to i.
static int level_from_luma(int y)
{
	const int i = (int)lround((y - 20) / 4.0);
	return (i >= 0 && i < LEVELS) ? i : -1;
}

// --- The animated window ----------------------------------------------------

static volatile double g_commitMs[LEVELS];
static mrdp_lat_shm* g_shm;
static int g_level;
static CALayer* g_layer;
static NSWindow* g_window;

// The hold test stops the animation on this level.
#define FINAL_LEVEL 37
static volatile BOOL g_freeze;

static void animate_step(void)
{
	if (g_freeze)
	{
		if (g_level == FINAL_LEVEL)
			return;
		g_level = FINAL_LEVEL - 1;
	}
	g_level = (g_level + 1) % LEVELS;
	const CGFloat grey = (20 + 4 * g_level) / 255.0;
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	CGColorRef colour = CGColorCreateSRGB(grey, grey, grey, 1);
	g_layer.backgroundColor = colour;
	CGColorRelease(colour);
	[CATransaction commit];
	[CATransaction flush];
	g_commitMs[g_level] = now_ms();
	if (g_shm)
		g_shm->commitNs[g_level] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static BOOL open_shm(const char* path)
{
	const int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0644);
	if (fd < 0 || ftruncate(fd, sizeof(mrdp_lat_shm)) != 0)
		return NO;
	g_shm = mmap(NULL, sizeof(mrdp_lat_shm), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	close(fd);
	if (g_shm == MAP_FAILED)
	{
		g_shm = NULL;
		return NO;
	}
	return YES;
}

// --- Colour detail ------------------------------------------------------------

#define STRIPES_PIXELS 64

// A window showing one-pixel columns of pure red and pure blue, at one image
// pixel per display pixel. Returns its top-left corner in display pixels.
static NSWindow* g_stripes;

static void show_stripes(double scale, size_t* x, size_t* y)
{
	const size_t n = STRIPES_PIXELS;
	uint8_t* px = calloc(n * n, 4);
	for (size_t r = 0; r < n; r++)
		for (size_t c = 0; c < n; c++)
		{
			uint8_t* p = px + (r * n + c) * 4; // RGBA
			p[0] = (c % 2) ? 0 : 255;
			p[2] = (c % 2) ? 255 : 0;
			p[3] = 255;
		}
	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef ctx = CGBitmapContextCreate(px, n, n, 8, n * 4, cs,
	                                         (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
	CGImageRef image = CGBitmapContextCreateImage(ctx);
	CGContextRelease(ctx);
	CGColorSpaceRelease(cs);
	free(px);

	const NSRect frame = NSMakeRect(420, 200, n / scale, n / scale);
	g_stripes = [[NSWindow alloc] initWithContentRect:frame
	                                        styleMask:NSWindowStyleMaskBorderless
	                                          backing:NSBackingStoreBuffered
	                                            defer:NO];
	g_stripes.level = NSStatusWindowLevel;
	g_stripes.opaque = YES;
	g_stripes.contentView.wantsLayer = YES;
	CALayer* layer = g_stripes.contentView.layer;
	layer.contents = (__bridge id)image;
	layer.contentsScale = scale;
	layer.magnificationFilter = kCAFilterNearest;
	layer.minificationFilter = kCAFilterNearest;
	CGImageRelease(image);
	[g_stripes orderFrontRegardless];

	const CGRect bounds = CGDisplayBounds(CGMainDisplayID());
	const NSRect f = g_stripes.frame;
	*x = (size_t)lround(NSMinX(f) * scale);
	*y = (size_t)lround((bounds.size.height - NSMaxY(f)) * scale);
}

// --- Statistics -------------------------------------------------------------

typedef struct
{
	NSMutableArray<NSNumber*>* drawToCapture;
	NSMutableArray<NSNumber*>* displayToArrival;
	NSMutableArray<NSNumber*>* gaps;
	double lastArrival;
	int lastLevel;
	int frames;
	int unreadable;
	double startMs;
	double startCpu;
} stats_t;

static void stats_init(stats_t* s)
{
	s->drawToCapture = [NSMutableArray new];
	s->displayToArrival = [NSMutableArray new];
	s->gaps = [NSMutableArray new];
	s->lastArrival = 0;
	s->lastLevel = -1;
	s->frames = 0;
	s->unreadable = 0;
	s->startMs = now_ms();
	s->startCpu = cpu_ms();
}

static void stats_frame(stats_t* s, int luma, double displayMs)
{
	const double t = now_ms();
	s->frames++;
	if (s->lastArrival > 0)
		[s->gaps addObject:@(t - s->lastArrival)];
	s->lastArrival = t;
	if (displayMs > 0)
		[s->displayToArrival addObject:@(t - displayMs)];

	const int level = level_from_luma(luma);
	if (level < 0)
	{
		s->unreadable++;
		return;
	}
	if (level != s->lastLevel)
	{
		const double committed = g_commitMs[level];
		if (committed > 0 && t >= committed && t - committed < 1000)
			[s->drawToCapture addObject:@(t - committed)];
		s->lastLevel = level;
	}
}

static NSString* percentiles(NSArray<NSNumber*>* values)
{
	if (values.count == 0)
		return @"n/a";
	NSArray<NSNumber*>* v = [values sortedArrayUsingSelector:@selector(compare:)];
	double (^at)(double) = ^double(double p) {
		NSUInteger i = (NSUInteger)(p * (v.count - 1));
		return v[i].doubleValue;
	};
	return [NSString stringWithFormat:@"p50 %.1f ms, p95 %.1f ms, max %.1f ms (n=%lu)", at(0.5),
	                                  at(0.95), v.lastObject.doubleValue, (unsigned long)v.count];
}

static void stats_report(const char* name, stats_t* s)
{
	const double secs = (now_ms() - s->startMs) / 1e3;
	const double cpu = cpu_ms() - s->startCpu;
	printf("== %s\n", name);
	printf("%s.frames=%d (%.1f fps), unreadable=%d\n", name, s->frames, s->frames / secs,
	       s->unreadable);
	printf("%s.draw_to_capture: %s\n", name, percentiles(s->drawToCapture).UTF8String);
	printf("%s.display_to_arrival: %s\n", name, percentiles(s->displayToArrival).UTF8String);
	printf("%s.frame_gap: %s\n", name, percentiles(s->gaps).UTF8String);
	printf("%s.cpu=%.1f%% of one core (whole process, animation included)\n", name,
	       cpu / (secs * 10.0));
	fflush(stdout);
}

// --- Where to read the window's colour --------------------------------------

typedef struct
{
	CGDirectDisplayID display;
	size_t width, height; // capture size in pixels
	size_t px, py;        // sample point in capture pixels, from the top left
} geometry_t;

static geometry_t g_geo;

static void compute_geometry(void)
{
	g_geo.display = CGMainDisplayID();
	const CGRect bounds = CGDisplayBounds(g_geo.display);
	CGDisplayModeRef mode = CGDisplayCopyDisplayMode(g_geo.display);
	g_geo.width = mode ? CGDisplayModeGetPixelWidth(mode) : (size_t)bounds.size.width;
	g_geo.height = mode ? CGDisplayModeGetPixelHeight(mode) : (size_t)bounds.size.height;
	if (mode)
		CGDisplayModeRelease(mode);
	const double scale = g_geo.width / bounds.size.width;
	const NSRect f = g_window.frame; // Cocoa coordinates: origin at the bottom left
	const double cx = NSMidX(f);
	const double cyTop = bounds.size.height - NSMidY(f);
	g_geo.px = (size_t)(cx * scale);
	g_geo.py = (size_t)(cyTop * scale);
}

static int luma_at(const uint8_t* base, size_t stride)
{
	return base[g_geo.py * stride + g_geo.px];
}

// --- ScreenCaptureKit -------------------------------------------------------

@interface SCKBench : NSObject <SCStreamOutput>
{
  @public
	stats_t stats;
}
@end

@implementation SCKBench
- (void)stream:(SCStream*)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sb
                   ofType:(SCStreamOutputType)type
{
	if (type != SCStreamOutputTypeScreen)
		return;
	CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
	if (!atts || CFArrayGetCount(atts) == 0)
		return;
	NSDictionary* info = (__bridge NSDictionary*)CFArrayGetValueAtIndex(atts, 0);
	if ([info[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete)
		return;
	const double displayMs = mach_ms([info[SCStreamFrameInfoDisplayTime] unsignedLongLongValue]);
	CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
	if (!pb)
		return;
	CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
	const int y = luma_at(CVPixelBufferGetBaseAddressOfPlane(pb, 0),
	                      CVPixelBufferGetBytesPerRowOfPlane(pb, 0));
	CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
	stats_frame(&stats, y, displayMs);
}
@end

static void run_sck(double seconds, int fps)
{
	__block SCShareableContent* content = nil;
	dispatch_semaphore_t sem = dispatch_semaphore_create(0);
	[SCShareableContent getShareableContentExcludingDesktopWindows:NO
	                                           onScreenWindowsOnly:YES
	                                             completionHandler:^(SCShareableContent* c, NSError* e) {
		                                             content = c;
		                                             if (e)
			                                             printf("sck.error=%s\n",
			                                                    e.localizedDescription.UTF8String);
		                                             dispatch_semaphore_signal(sem);
	                                             }];
	dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
	SCDisplay* display = nil;
	for (SCDisplay* d in content.displays)
		if (d.displayID == g_geo.display)
			display = d;
	if (!display)
	{
		printf("sck: display not available\n");
		return;
	}

	SCContentFilter* filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
	SCStreamConfiguration* cfg = [SCStreamConfiguration new];
	cfg.width = g_geo.width;
	cfg.height = g_geo.height;
	cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
	cfg.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
	cfg.colorSpaceName = kCGColorSpaceSRGB;
	cfg.minimumFrameInterval = CMTimeMake(1, fps);
	cfg.queueDepth = 6;
	cfg.showsCursor = NO;

	SCKBench* bench = [SCKBench new];
	SCStream* stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:nil];
	NSError* err = nil;
	dispatch_queue_t q = dispatch_queue_create("sck", DISPATCH_QUEUE_SERIAL);
	[stream addStreamOutput:bench type:SCStreamOutputTypeScreen sampleHandlerQueue:q error:&err];

	__block BOOL started = NO;
	[stream startCaptureWithCompletionHandler:^(NSError* e) {
		started = (e == nil);
		if (e)
			printf("sck.start_error=%s\n", e.localizedDescription.UTF8String);
		dispatch_semaphore_signal(sem);
	}];
	dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
	if (!started)
		return;

	dispatch_sync(q, ^{
		stats_init(&bench->stats);
	});
	[NSThread sleepForTimeInterval:seconds];
	[stream stopCaptureWithCompletionHandler:^(NSError* e) {
		dispatch_semaphore_signal(sem);
	}];
	dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
	dispatch_sync(q, ^{
		stats_report("sck", &bench->stats);
	});
}

// --- Hold test ---------------------------------------------------------------
//
// ScreenCaptureKit renders into a small pool of surfaces (queueDepth). A
// consumer that keeps frames (an encoder with a backlog) can leave it with
// none free; it then drops pictures, and when the screen goes still right
// after, the last picture is never delivered at all. This shows whether that
// happens, and that releasing each frame at once (after copying it) avoids it.

@interface HoldBench : NSObject <SCStreamOutput>
{
  @public
	double holdMs;
	BOOL keep;
	int frames;
	int lastLevel;
	dispatch_queue_t releaseQueue;
}
@end

@implementation HoldBench
- (void)stream:(SCStream*)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sb
                   ofType:(SCStreamOutputType)type
{
	if (type != SCStreamOutputTypeScreen)
		return;
	CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
	if (!atts || CFArrayGetCount(atts) == 0)
		return;
	NSDictionary* info = (__bridge NSDictionary*)CFArrayGetValueAtIndex(atts, 0);
	if ([info[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete)
		return;
	CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
	if (!pb)
		return;
	CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
	const int y = luma_at(CVPixelBufferGetBaseAddressOfPlane(pb, 0),
	                      CVPixelBufferGetBytesPerRowOfPlane(pb, 0));
	CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
	frames++;
	const int level = level_from_luma(y);
	if (level >= 0)
		lastLevel = level;
	if (keep)
	{
		// A slow encoder: every frame is kept for holdMs, one after another.
		CVPixelBufferRetain(pb);
		const double ms = holdMs;
		dispatch_async(releaseQueue, ^{
			[NSThread sleepForTimeInterval:ms / 1e3];
			CVPixelBufferRelease(pb);
		});
	}
}
@end

static BOOL run_hold(double holdMs, BOOL keep)
{
	__block SCShareableContent* content = nil;
	dispatch_semaphore_t sem = dispatch_semaphore_create(0);
	[SCShareableContent getShareableContentExcludingDesktopWindows:NO
	                                           onScreenWindowsOnly:YES
	                                             completionHandler:^(SCShareableContent* c, NSError* e) {
		                                             content = c;
		                                             dispatch_semaphore_signal(sem);
	                                             }];
	dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
	SCDisplay* display = nil;
	for (SCDisplay* d in content.displays)
		if (d.displayID == g_geo.display)
			display = d;
	if (!display)
	{
		printf("hold: display not available\n");
		return NO;
	}
	SCContentFilter* filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
	SCStreamConfiguration* cfg = [SCStreamConfiguration new];
	cfg.width = g_geo.width;
	cfg.height = g_geo.height;
	cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
	cfg.minimumFrameInterval = CMTimeMake(1, 60);
	cfg.queueDepth = 6;
	cfg.showsCursor = NO;

	HoldBench* bench = [HoldBench new];
	bench->holdMs = holdMs;
	bench->keep = keep;
	bench->lastLevel = -1;
	bench->releaseQueue = dispatch_queue_create("hold.release", DISPATCH_QUEUE_SERIAL);
	SCStream* stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:nil];
	dispatch_queue_t q = dispatch_queue_create("hold", DISPATCH_QUEUE_SERIAL);
	[stream addStreamOutput:bench type:SCStreamOutputTypeScreen sampleHandlerQueue:q error:nil];
	__block BOOL started = NO;
	[stream startCaptureWithCompletionHandler:^(NSError* e) {
		started = (e == nil);
		dispatch_semaphore_signal(sem);
	}];
	dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
	if (!started)
	{
		printf("hold: capture did not start\n");
		return NO;
	}
	g_freeze = NO;
	[NSThread sleepForTimeInterval:2.0];
	g_freeze = YES;
	// Long enough for any backlog to drain and the still picture to come.
	[NSThread sleepForTimeInterval:2.0 + holdMs * 6 / 1e3];
	[stream stopCaptureWithCompletionHandler:^(NSError* e) {
		dispatch_semaphore_signal(sem);
	}];
	dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
	__block int frames = 0, last = -1;
	dispatch_sync(q, ^{
		frames = bench->frames;
		last = bench->lastLevel;
	});
	const BOOL ok = last == FINAL_LEVEL;
	printf("hold.%s: %d frames, the last one shows level %d, the screen shows %d: %s\n",
	       keep ? "keeping frames" : "releasing frames at once", frames, last, FINAL_LEVEL,
	       ok ? "up to date" : "STALE");
	fflush(stdout);
	return ok;
}

// --- CGDisplayStream --------------------------------------------------------

typedef void (^cgds_handler_t)(int32_t status, uint64_t displayTime, IOSurfaceRef surface,
                               const void* update);
typedef CFTypeRef (*cgds_create_t)(CGDirectDisplayID, size_t, size_t, int32_t, CFDictionaryRef,
                                   dispatch_queue_t, cgds_handler_t);
typedef int32_t (*cgds_startstop_t)(CFTypeRef);

static void run_cgds(double seconds, int fps)
{
	void* cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
	cgds_create_t create = cg ? (cgds_create_t)dlsym(cg, "CGDisplayStreamCreateWithDispatchQueue") : NULL;
	cgds_startstop_t start = cg ? (cgds_startstop_t)dlsym(cg, "CGDisplayStreamStart") : NULL;
	cgds_startstop_t stop = cg ? (cgds_startstop_t)dlsym(cg, "CGDisplayStreamStop") : NULL;
	if (!create || !start || !stop)
	{
		printf("cgds: not available on this system\n");
		return;
	}

	__block stats_t stats;
	dispatch_queue_t q = dispatch_queue_create("cgds", DISPATCH_QUEUE_SERIAL);
	// The property keys are exported constants; look them up the same way.
	NSString* (^key)(const char*) = ^NSString*(const char* name) {
		CFStringRef* k = (CFStringRef*)dlsym(cg, name);
		return k ? (__bridge NSString*)*k : @(name);
	};
	NSDictionary* props = @{
		key("kCGDisplayStreamMinimumFrameTime") : @(1.0 / fps),
		key("kCGDisplayStreamShowCursor") : @NO,
		key("kCGDisplayStreamQueueDepth") : @6,
		key("kCGDisplayStreamYCbCrMatrix") : (__bridge NSString*)kCVImageBufferYCbCrMatrix_ITU_R_709_2,
	};
	CFTypeRef ds = create(g_geo.display, g_geo.width, g_geo.height,
	                      (int32_t)kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
	                      (__bridge CFDictionaryRef)props, q,
	                      ^(int32_t status, uint64_t displayTime, IOSurfaceRef surface, const void* update) {
		                      if (status != 0 || !surface) // 0 = frame complete
			                      return;
		                      IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL);
		                      const int y =
		                          luma_at(IOSurfaceGetBaseAddressOfPlane(surface, 0),
		                                  IOSurfaceGetBytesPerRowOfPlane(surface, 0));
		                      IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
		                      stats_frame(&stats, y, mach_ms(displayTime));
	                      });
	if (!ds)
	{
		printf("cgds: could not create a stream\n");
		return;
	}
	dispatch_sync(q, ^{
		stats_init(&stats);
	});
	if (start(ds) != 0)
	{
		printf("cgds: could not start\n");
		CFRelease(ds);
		return;
	}
	[NSThread sleepForTimeInterval:seconds];
	stop(ds);
	dispatch_sync(q, ^{
		stats_report("cgds", &stats);
	});
	CFRelease(ds);
}

// --- Main ---------------------------------------------------------------------

int main(int argc, char* argv[])
{
	@autoreleasepool
	{
		mach_timebase_info(&g_timebase);
		double seconds = 5;
		int fps = 60;
		const char* backend = "all";
		double animateOnly = 0;
		const char* shmPath = NULL;
		double holdTest = 0;
		for (int i = 1; i < argc; i++)
		{
			if (!strcmp(argv[i], "--seconds") && i + 1 < argc)
				seconds = atof(argv[++i]);
			else if (!strcmp(argv[i], "--fps") && i + 1 < argc)
				fps = atoi(argv[++i]);
			else if (!strcmp(argv[i], "--backend") && i + 1 < argc)
				backend = argv[++i];
			else if (!strcmp(argv[i], "--animate-only") && i + 1 < argc)
				animateOnly = atof(argv[++i]);
			else if (!strcmp(argv[i], "--shm") && i + 1 < argc)
				shmPath = argv[++i];
			else if (!strcmp(argv[i], "--hold-test") && i + 1 < argc)
				holdTest = atof(argv[++i]);
		}

		printf("capturebench: preflight_access=%d\n", CGPreflightScreenCaptureAccess());

		[NSApplication sharedApplication];
		[NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
		g_window = [[NSWindow alloc] initWithContentRect:NSMakeRect(200, 200, 160, 160)
		                                       styleMask:NSWindowStyleMaskBorderless
		                                         backing:NSBackingStoreBuffered
		                                           defer:NO];
		g_window.level = NSStatusWindowLevel;
		g_window.opaque = YES;
		g_window.contentView.wantsLayer = YES;
		g_layer = g_window.contentView.layer;
		[g_window orderFrontRegardless];
		compute_geometry();
		if (shmPath)
		{
			if (!open_shm(shmPath))
			{
				printf("capturebench: cannot create %s\n", shmPath);
				return 1;
			}
			g_shm->displayWidth = (uint32_t)g_geo.width;
			g_shm->displayHeight = (uint32_t)g_geo.height;
			g_shm->px = (uint32_t)g_geo.px;
			g_shm->py = (uint32_t)g_geo.py;
			size_t sx = 0, sy = 0;
			const double scale = g_geo.width / CGDisplayBounds(g_geo.display).size.width;
			show_stripes(scale, &sx, &sy);
			g_shm->stripesX = (uint32_t)sx;
			g_shm->stripesY = (uint32_t)sy;
			g_shm->stripesSize = STRIPES_PIXELS;
			printf("capturebench: colour stripes at %zu,%zu\n", sx, sy);
			g_shm->magic = MRDP_LAT_MAGIC;
		}
		printf("capturebench: display %u, capture %zux%zu, sample point %zu,%zu\n", g_geo.display,
		       g_geo.width, g_geo.height, g_geo.px, g_geo.py);

		// Change the colour at 120 Hz on the main thread.
		[NSTimer scheduledTimerWithTimeInterval:1.0 / 120
		                                repeats:YES
		                                  block:^(NSTimer* t) {
			                                  animate_step();
		                                  }];

		dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
			[NSThread sleepForTimeInterval:1.0];
			if (holdTest > 0)
			{
				// Three times, as ScreenCaptureKit's timing varies.
				int keptStale = 0, releasedStale = 0;
				for (int run = 0; run < 3; run++)
				{
					keptStale += !run_hold(holdTest, YES);
					releasedStale += !run_hold(holdTest, NO);
				}
				printf("hold: keeping frames left a stale picture %d of 3 times, releasing them %d of 3 times\n",
				       keptStale, releasedStale);
				exit(releasedStale ? 1 : 0);
			}
			if (animateOnly > 0)
			{
				printf("capturebench: animating for %.0f s\n", animateOnly);
				fflush(stdout);
				[NSThread sleepForTimeInterval:animateOnly];
				exit(0);
			}
			if (!strcmp(backend, "all") || !strcmp(backend, "sck"))
				run_sck(seconds, fps);
			if (!strcmp(backend, "all") || !strcmp(backend, "cgds"))
				run_cgds(seconds, fps);
			exit(0);
		});
		[NSApp run];
	}
	return 0;
}
