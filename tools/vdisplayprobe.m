// vdisplayprobe: checks that macrdp's virtual display works on this Mac:
// creating it, changing its size (with and without HiDPI), mirroring the
// other screens to it, and capturing it with ScreenCaptureKit. Prints how
// long each change takes.
#import <Foundation/Foundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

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

int main(void)
{
	@autoreleasepool
	{
		int failures = 0;
		list_displays("before");
		double t = now_ms();
		MRDPVirtualDisplay* vd = [[MRDPVirtualDisplay alloc] initWithWidth:1280
		                                                            height:800
		                                                             hiDPI:NO
		                                                       refreshRate:60];
		printf("vdisplayprobe: create 1280x800 took %.0f ms\n", now_ms() - t);
		if (!vd)
		{
			printf("vdisplayprobe: no virtual display on this Mac\n");
			return 1;
		}
		list_displays("created");
		size_t w = 0, h = 0;
		failures += check(capture_once(vd.displayID, &w, &h) && w == 1280 && h == 800,
		                  "capture at 1280x800");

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
			failures += check(ok, what);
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
		[vd invalidate];
		vd = nil;
		printf("vdisplayprobe: removing took %.0f ms\n", now_ms() - t);
		usleep(1000000);
		list_displays("after");
		printf("vdisplayprobe: %d failure(s)\n", failures);
		return failures ? 1 : 0;
	}
}
