// vdisplayprobe: checks that macrdp's virtual display works on this Mac:
// creating it, changing its size (with and without HiDPI), mirroring the
// other screens to it, and capturing it with ScreenCaptureKit. Prints how
// long each change takes.
//
// Options, to find what stops a virtual display from coming up in a process:
//   --quick          only create, capture and remove it
//   --appkit         use the pasteboard first, as macrdp does, so AppKit is loaded
//   --capture-first  capture the main display before making it
//   --thread         make it from a thread other than the main one
//   --verbose        debug messages
#include <mach-o/dyld.h>
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <pthread.h>
#include <string.h>
#include <time.h>

#import "vdisplay.h"

int mrdp_log_level = 1;

static double now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

static void list_displays(const char* when)
{
	CGDirectDisplayID ids[16];
	uint32_t n = 0;
	CGGetOnlineDisplayList(16, ids, &n);
	printf("vdisplayprobe: %s: %u display(s)\n", when, n);
	for (uint32_t i = 0; i < n; i++)
	{
		const CGRect b = CGDisplayBounds(ids[i]);
		printf("  %u: %.0fx%.0f points at %.0f,%.0f, %zux%zu pixels%s%s, mirrors %u\n", ids[i],
		       b.size.width, b.size.height, b.origin.x, b.origin.y, CGDisplayPixelsWide(ids[i]),
		       CGDisplayPixelsHigh(ids[i]), CGDisplayIsMain(ids[i]) ? ", main" : "",
		       CGDisplayIsInMirrorSet(ids[i]) ? ", in mirror set" : "", CGDisplayMirrorsDisplay(ids[i]));
	}
}

// Captures one picture of the display; returns its size, or 0 on failure.
static BOOL capture_once(CGDirectDisplayID display, size_t* w, size_t* h)
{
	__block SCDisplay* target = nil;
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent* c, NSError* e) {
		for (SCDisplay* d in c.displays)
			if (d.displayID == display)
				target = d;
		dispatch_semaphore_signal(done);
	}];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
	if (!target)
	{
		printf("vdisplayprobe: ScreenCaptureKit does not list display %u\n", display);
		return NO;
	}
	SCContentFilter* filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
	SCStreamConfiguration* cfg = [SCStreamConfiguration new];
	cfg.width = (size_t)(filter.contentRect.size.width * filter.pointPixelScale);
	cfg.height = (size_t)(filter.contentRect.size.height * filter.pointPixelScale);
	__block CGImageRef image = NULL;
	[SCScreenshotManager captureImageWithFilter:filter
	                              configuration:cfg
	                          completionHandler:^(CGImageRef img, NSError* e) {
		                          if (img)
			                          image = CGImageRetain(img);
		                          else
			                          printf("vdisplayprobe: capture failed: %s\n",
			                                 e.localizedDescription.UTF8String);
		                          dispatch_semaphore_signal(done);
	                          }];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
	if (!image)
		return NO;
	*w = CGImageGetWidth(image);
	*h = CGImageGetHeight(image);
	CGImageRelease(image);
	return YES;
}

static int check(BOOL ok, const char* what)
{
	printf("vdisplayprobe: %s: %s\n", what, ok ? "ok" : "FAILED");
	return ok ? 0 : 1;
}

static void* create_on_thread(void* out)
{
	@autoreleasepool
	{
		*(void**)out = (__bridge_retained void*)[[MRDPVirtualDisplay alloc] initWithWidth:1280
		                                                                           height:800
		                                                                            hiDPI:NO
		                                                                      refreshRate:60];
	}
	return NULL;
}

int main(int argc, char** argv)
{
	// A copy of this program run to pick a HiDPI mode (see vdisplay.m).
	const int chooseStatus = mrdp_choose_display_mode_main(argc, argv);
	if (chooseStatus >= 0)
		return chooseStatus;
	{
		char exePath[4096];
		uint32_t size = sizeof(exePath);
		if (_NSGetExecutablePath(exePath, &size) == 0)
			mrdp_vdisplay_set_mode_helper(exePath);
	}
	@autoreleasepool
	{
		BOOL quick = NO, appkit = NO, captureFirst = NO, thread = NO;
		for (int i = 1; i < argc; i++)
		{
			if (!strcmp(argv[i], "--quick"))
				quick = YES;
			else if (!strcmp(argv[i], "--appkit"))
				appkit = YES;
			else if (!strcmp(argv[i], "--capture-first"))
				captureFirst = YES;
			else if (!strcmp(argv[i], "--thread"))
				thread = YES;
			else if (!strcmp(argv[i], "--verbose"))
				mrdp_log_level = 2;
		}
		int failures = 0;
		size_t w = 0, h = 0;
		if (appkit)
			printf("vdisplayprobe: pasteboard has %lu type(s)\n",
			       (unsigned long)NSPasteboard.generalPasteboard.types.count);
		if (captureFirst)
			printf("vdisplayprobe: capture of the main display first: %s\n",
			       capture_once(CGMainDisplayID(), &w, &h) ? "ok" : "failed");
		list_displays("before");
		double t = now_ms();
		MRDPVirtualDisplay* vd = nil;
		if (thread)
		{
			void* out = NULL;
			pthread_t th;
			pthread_create(&th, NULL, create_on_thread, &out);
			pthread_join(th, NULL);
			vd = (__bridge_transfer MRDPVirtualDisplay*)out;
		}
		else
			vd = [[MRDPVirtualDisplay alloc] initWithWidth:1280 height:800 hiDPI:NO refreshRate:60];
		printf("vdisplayprobe: create 1280x800 took %.0f ms\n", now_ms() - t);
		if (!vd)
		{
			printf("vdisplayprobe: no virtual display on this Mac\n");
			return 1;
		}
		list_displays("created");
		failures += check(capture_once(vd.displayID, &w, &h) && w == 1280 && h == 800,
		                  "capture at 1280x800");
		if (quick)
		{
			[vd invalidate];
			vd = nil;
			usleep(500000);
			printf("vdisplayprobe: %d failure(s)\n", failures);
			return failures ? 1 : 0;
		}

		struct { int w, h; BOOL hidpi; } sizes[] = {
			{ 1600, 900, NO }, { 1366, 768, NO }, { 2560, 1600, YES }, { 1918, 1078, NO }, { 1024, 768, NO }
		};
		for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++)
		{
			t = now_ms();
			const BOOL ok = [vd resizeToWidth:sizes[i].w height:sizes[i].h hiDPI:sizes[i].hidpi];
			printf("vdisplayprobe: resize to %dx%d%s took %.0f ms, shows %dx%d pixels, %.0fx%.0f points\n",
			       sizes[i].w, sizes[i].h, sizes[i].hidpi ? " HiDPI" : "", now_ms() - t, vd.pixelWidth,
			       vd.pixelHeight, CGDisplayBounds(vd.displayID).size.width,
			       CGDisplayBounds(vd.displayID).size.height);
			char what[64];
			snprintf(what, sizeof(what), "resize to %dx%d%s", sizes[i].w, sizes[i].h,
			         sizes[i].hidpi ? " HiDPI" : "");
			failures += check(ok && vd.hiDPI == sizes[i].hidpi, what);
			if (ok)
			{
				snprintf(what, sizeof(what), "capture at %dx%d", vd.pixelWidth, vd.pixelHeight);
				failures += check(capture_once(vd.displayID, &w, &h) && (int)w == vd.pixelWidth &&
				                      (int)h == vd.pixelHeight,
				                  what);
			}
		}

		t = now_ms();
		const BOOL mirrored = [vd mirrorOtherDisplays];
		printf("vdisplayprobe: mirroring took %.0f ms\n", now_ms() - t);
		failures += check(mirrored, "mirror the other screens");
		usleep(500000);
		list_displays("mirrored");
		failures += check(capture_once(vd.displayID, &w, &h), "capture while mirrored");
		t = now_ms();
		const BOOL resizedMirrored = [vd resizeToWidth:1600 height:900 hiDPI:NO];
		printf("vdisplayprobe: resize to 1600x900 while mirrored took %.0f ms, shows %dx%d\n",
		       now_ms() - t, vd.pixelWidth, vd.pixelHeight);
		failures += check(resizedMirrored, "resize while mirrored");
		failures += check(capture_once(vd.displayID, &w, &h) && w == 1600 && h == 900,
		                  "capture at 1600x900 while mirrored");
		list_displays("mirrored, resized");
		// What a phone asking for 1832x928 gets: that many points, drawn at
		// twice the pixels, while the Mac's screen mirrors it.
		t = now_ms();
		const BOOL hidpiMirrored = [vd resizeToWidth:3664 height:1856 hiDPI:YES];
		printf("vdisplayprobe: resize to 3664x1856 HiDPI while mirrored took %.0f ms, shows %dx%d "
		       "pixels, %.0fx%.0f points%s\n",
		       now_ms() - t, vd.pixelWidth, vd.pixelHeight, CGDisplayBounds(vd.displayID).size.width,
		       CGDisplayBounds(vd.displayID).size.height, vd.hiDPI ? ", HiDPI" : "");
		failures += check(hidpiMirrored && vd.hiDPI, "HiDPI resize while mirrored");
		if (hidpiMirrored)
			failures += check(capture_once(vd.displayID, &w, &h), "capture HiDPI while mirrored");
		list_displays("mirrored, HiDPI");

		t = now_ms();
		[vd invalidate];
		vd = nil;
		printf("vdisplayprobe: removing took %.0f ms\n", now_ms() - t);
		usleep(1000000);
		list_displays("after");

		// What the server does for a new session: a new display asked for
		// HiDPI straight away, once the other one is gone.
		t = now_ms();
		MRDPVirtualDisplay* fresh = [[MRDPVirtualDisplay alloc] initWithWidth:2560
		                                                               height:1600
		                                                                hiDPI:YES
		                                                          refreshRate:60];
		printf("vdisplayprobe: a new HiDPI display took %.0f ms, shows %dx%d pixels%s\n", now_ms() - t,
		       fresh.pixelWidth, fresh.pixelHeight, fresh.hiDPI ? ", HiDPI" : ", 1x");
		failures += check(fresh && fresh.hiDPI, "new display at HiDPI");
		[fresh invalidate];

		printf("vdisplayprobe: %d failure(s)\n", failures);
		return failures ? 1 : 0;
	}
}
