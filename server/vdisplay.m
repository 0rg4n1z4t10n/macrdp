// macrdp: a virtual display the size of the client's window.

#import "vdisplay.h"

#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <errno.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>

#import <objc/runtime.h>
#include <unistd.h>

#include "log.h"

// The CGVirtualDisplay interfaces, as CoreGraphics has them since macOS 11.
// The classes are looked up at run time, so a macOS without them only loses
// this feature.
@interface CGVirtualDisplayDescriptor : NSObject
@property(retain, nonatomic) dispatch_queue_t queue;
@property(retain, nonatomic) NSString *name;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@property(nonatomic) unsigned int serialNum;
@property(copy, nonatomic) void (^terminationHandler)(id, id);
@end

@interface CGVirtualDisplayMode : NSObject
@property(readonly, nonatomic) unsigned int width;
@property(readonly, nonatomic) unsigned int height;
@property(readonly, nonatomic) double refreshRate;
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(retain, nonatomic) NSArray *modes;
@property(nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
@property(readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

// The display's size in points as ScreenCaptureKit lists it, which follows a
// change sooner than this process's CoreGraphics does after mirroring changes
// (on macOS 26 CoreGraphics showed the size from before for seconds).
static BOOL listed_points(CGDirectDisplayID display, int *width, int *height)
{
	__block int w = 0, h = 0;
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
		for (SCDisplay *d in c.displays)
			if (d.displayID == display)
			{
				w = (int)d.width;
				h = (int)d.height;
			}
		dispatch_semaphore_signal(done);
	}];
	if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) != 0)
		return NO;
	*width = w;
	*height = h;
	return w > 0;
}

static void current_pixels(CGDirectDisplayID display, int *width, int *height)
{
	CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
	if (mode)
	{
		*width = (int)CGDisplayModeGetPixelWidth(mode);
		*height = (int)CGDisplayModeGetPixelHeight(mode);
		CGDisplayModeRelease(mode);
		return;
	}
	// Once the process has used ScreenCaptureKit, CoreGraphics gives no mode
	// for a display added later, though the display is up and has its size;
	// that size is in points, which are pixels unless it is HiDPI.
	*width = CGDisplayIsOnline(display) ? (int)CGDisplayPixelsWide(display) : 0;
	*height = CGDisplayIsOnline(display) ? (int)CGDisplayPixelsHigh(display) : 0;
}

static CFIndex mrdp_display_mode_count(CGDirectDisplayID display)
{
	CFArrayRef modes = CGDisplayCopyAllDisplayModes(display, NULL);
	if (!modes)
		return 0;
	const CFIndex n = CFArrayGetCount(modes);
	CFRelease(modes);
	return n;
}

// Sets the display's mode to the one with that pixel size and that width in
// points. scope: kCGConfigureForAppOnly or kCGConfigureForSession.
static BOOL choose_mode(CGDirectDisplayID display, int width, int height, int pointsWide,
                        CGConfigureOption scope)
{
	NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes : @YES};
	CFArrayRef modes = CGDisplayCopyAllDisplayModes(display, (__bridge CFDictionaryRef)options);
	if (!modes)
		return NO;
	BOOL ok = NO;
	for (CFIndex i = 0; i < CFArrayGetCount(modes) && !ok; i++)
	{
		CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
		if ((int)CGDisplayModeGetPixelWidth(mode) == width &&
		    (int)CGDisplayModeGetPixelHeight(mode) == height &&
		    (int)CGDisplayModeGetWidth(mode) == pointsWide)
		{
			CGDisplayConfigRef config = NULL;
			if (CGBeginDisplayConfiguration(&config) == kCGErrorSuccess)
			{
				CGConfigureDisplayWithDisplayMode(config, display, mode, NULL);
				ok = CGCompleteDisplayConfiguration(config, scope) == kCGErrorSuccess;
			}
		}
	}
	CFRelease(modes);
	return ok;
}

// Once a process has used ScreenCaptureKit, CoreGraphics lists no modes for
// a display added later, so the HiDPI mode can't be picked from it. A copy
// of the program that hasn't used it picks the mode instead, for the login
// session (a mode set for the app alone would end with that copy).
extern char **environ;
static char g_modeHelper[1024];

void mrdp_vdisplay_set_mode_helper(const char *executable)
{
	snprintf(g_modeHelper, sizeof(g_modeHelper), "%s", executable ? executable : "");
}

int mrdp_choose_display_mode_main(int argc, char **argv)
{
	if (argc != 6 || strcmp(argv[1], "--choose-display-mode"))
		return -1;
	@autoreleasepool
	{
		const CGDirectDisplayID display = (CGDirectDisplayID)strtoul(argv[2], NULL, 10);
		const int width = atoi(argv[3]), height = atoi(argv[4]), pointsWide = atoi(argv[5]);
		BOOL chose = NO;
		// The display may still be coming up: wait up to two seconds for the
		// mode to be listed, then for it to be in place.
		for (int i = 0; i < 100; i++)
		{
			if (!chose)
				chose = choose_mode(display, width, height, pointsWide, kCGConfigureForSession);
			if (chose)
			{
				CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
				const BOOL inPlace = mode && (int)CGDisplayModeGetPixelWidth(mode) == width &&
				                     (int)CGDisplayModeGetPixelHeight(mode) == height &&
				                     (int)CGDisplayModeGetWidth(mode) == pointsWide;
				if (mode)
					CGDisplayModeRelease(mode);
				if (inPlace)
					return 0;
			}
			CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
		}
		fprintf(stderr, "display %u: %s %dx%d pixels, %d points wide; offered: %s\n", display,
		        chose ? "did not show" : "no mode of", width, height, pointsWide,
		        mrdp_display_modes(display).UTF8String);
		return 1;
	}
}

// Runs the mode helper; YES once the mode is in place.
static BOOL choose_mode_elsewhere(CGDirectDisplayID display, int width, int height, int pointsWide)
{
	if (!g_modeHelper[0])
		return NO;
	char displayText[16], w[16], h[16], pw[16];
	snprintf(displayText, sizeof(displayText), "%u", display);
	snprintf(w, sizeof(w), "%d", width);
	snprintf(h, sizeof(h), "%d", height);
	snprintf(pw, sizeof(pw), "%d", pointsWide);
	char *const args[] = { g_modeHelper, "--choose-display-mode", displayText, w, h, pw, NULL };
	pid_t pid = 0;
	if (posix_spawn(&pid, g_modeHelper, NULL, NULL, args, environ) != 0)
	{
		MRDP_ERR("could not run %s to pick the display mode", g_modeHelper);
		return NO;
	}
	int status = 0;
	while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
		;
	return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

@implementation MRDPVirtualDisplay
{
	CGVirtualDisplay *_display;
	double _hz;
	NSArray<NSNumber *> *_mirrored;
	BOOL _up; // it has shown a mode we asked for
}

- (instancetype)initWithWidth:(int)width height:(int)height hiDPI:(BOOL)hiDPI refreshRate:(double)hz
{
	if (!(self = [super init]))
		return nil;
	Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
	Class displayClass = NSClassFromString(@"CGVirtualDisplay");
	if (!descriptorClass || !displayClass || !NSClassFromString(@"CGVirtualDisplaySettings") ||
	    !NSClassFromString(@"CGVirtualDisplayMode"))
	{
		MRDP_ERR("this macOS has no virtual displays");
		return nil;
	}
	_hz = hz > 0 ? hz : 60;

	CGVirtualDisplayDescriptor *descriptor = [descriptorClass new];
	// Its notices come on a queue of their own, so waiting for a mode change
	// never blocks them.
	static dispatch_queue_t events;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		events = dispatch_queue_create("macrdp.vdisplay.events", DISPATCH_QUEUE_SERIAL);
	});
	descriptor.queue = events;
	descriptor.name = @"macrdp";
	descriptor.maxPixelsWide = MRDP_VDISPLAY_MAX_SIDE;
	descriptor.maxPixelsHigh = MRDP_VDISPLAY_MAX_SIDE;
	// About 110 pixels per inch at the size asked for; macOS only uses it to
	// suggest a scale.
	const double mmPerPixel = 25.4 / (hiDPI ? 220.0 : 110.0);
	descriptor.sizeInMillimeters = CGSizeMake(width * mmPerPixel, height * mmPerPixel);
	descriptor.vendorID = 0x6d72; // "mr"
	descriptor.productID = 0x6470; // "dp"
	descriptor.serialNum = (unsigned int)getpid();
	descriptor.terminationHandler = ^(id a, id b) {
		MRDP_INFO("the virtual display was removed");
	};

	_display = [[displayClass alloc] initWithDescriptor:descriptor];
	if (!_display || !_display.displayID)
	{
		MRDP_ERR("could not create a virtual display");
		return nil;
	}
	_displayID = _display.displayID;
	if (![self resizeToWidth:width height:height hiDPI:hiDPI])
	{
		MRDP_ERR("the virtual display did not take %dx%d%s", width, height, hiDPI ? " (HiDPI)" : "");
		[self invalidate];
		return nil;
	}
	MRDP_INFO("virtual display %u: %dx%d pixels%s", _displayID, _pixelWidth, _pixelHeight,
	          _hiDPI ? ", HiDPI" : "");
	return self;
}

- (BOOL)resizeToWidth:(int)width height:(int)height hiDPI:(BOOL)hiDPI
{
	// While other screens mirror it, the display keeps its size (the mirror
	// set did not follow a new mode in CI), so mirroring stops for the change.
	const BOOL wasMirrored = _mirrored.count > 0;
	[self stopMirroring];
	const BOOL ok = [self applyWidth:width height:height hiDPI:hiDPI];
	if (wasMirrored)
		[self mirrorOtherDisplays];
	return ok;
}

// The display modes macOS offers for a display, HiDPI ones included, for
// the log: "1832x928 (3664x1856 px)".
NSString *mrdp_display_modes(CGDirectDisplayID display)
{
	NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes : @YES};
	CFArrayRef modes = CGDisplayCopyAllDisplayModes(display, (__bridge CFDictionaryRef)options);
	if (!modes)
		return @"none listed";
	NSMutableArray<NSString *> *list = [NSMutableArray array];
	for (CFIndex i = 0; i < CFArrayGetCount(modes) && list.count < 16; i++)
	{
		CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
		[list addObject:[NSString stringWithFormat:@"%zux%zu (%zux%zu px)", CGDisplayModeGetWidth(mode),
		                                           CGDisplayModeGetHeight(mode),
		                                           CGDisplayModeGetPixelWidth(mode),
		                                           CGDisplayModeGetPixelHeight(mode)]];
	}
	const CFIndex count = CFArrayGetCount(modes);
	CFRelease(modes);
	NSString *joined = [list componentsJoinedByString:@", "];
	return count > (CFIndex)list.count ? [joined stringByAppendingFormat:@" and %ld more", (long)(count - (CFIndex)list.count)]
	                                   : (list.count ? joined : @"none listed");
}

// width x height are pixels; with HiDPI the display is width/2 x height/2
// points, given to macOS as a mode in points with HiDPI on, which it draws at
// twice the pixels (as force-hidpi and DeskPad do). A new display first comes
// up at 1x at that size in points: asked for HiDPI straight away, it listed
// no modes and stayed at 1x on the CI machines, while a display already up
// took the HiDPI mode. When macOS gives no HiDPI mode, the display is left at
// 1x at the size in points: hiDPI then says NO, and the call still succeeds.
- (BOOL)applyWidth:(int)width height:(int)height hiDPI:(BOOL)hiDPI
{
	if (!_display)
		return NO;
	width &= ~1;
	height &= ~1;
	if (hiDPI && ((width % 4) || (height % 4)))
	{
		// HiDPI needs whole points.
		width &= ~3;
		height &= ~3;
	}
	if (!hiDPI)
		return [self applyWidth:width height:height hiDPI:NO modeInPoints:NO];
	if (!_up && ![self applyWidth:width / 2 height:height / 2 hiDPI:NO modeInPoints:NO])
		return NO;
	if ([self applyWidth:width height:height hiDPI:YES modeInPoints:YES])
		return YES;
	MRDP_INFO("virtual display %u: no HiDPI mode from %dx%d points; offered: %s; using %dx%d at 1x",
	          _displayID, width / 2, height / 2, mrdp_display_modes(_displayID).UTF8String, width / 2,
	          height / 2);
	return [self applyWidth:width / 2 height:height / 2 hiDPI:NO modeInPoints:NO];
}

- (BOOL)applyWidth:(int)width height:(int)height hiDPI:(BOOL)hiDPI modeInPoints:(BOOL)inPoints
{
	Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
	Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
	CGVirtualDisplaySettings *settings = [settingsClass new];
	settings.hiDPI = hiDPI ? 1 : 0;
	const unsigned int modeWidth = (unsigned int)(inPoints ? width / 2 : width);
	const unsigned int modeHeight = (unsigned int)(inPoints ? height / 2 : height);
	settings.modes = @[ [[modeClass alloc] initWithWidth:modeWidth height:modeHeight refreshRate:_hz] ];
	if (![_display applySettings:settings])
	{
		MRDP_ERR("the virtual display refused a mode of %ux%u%s", modeWidth, modeHeight,
		         hiDPI ? " (HiDPI)" : "");
		return NO;
	}

	// macOS applies the mode asynchronously.
	// A new display can take a few seconds to come up at all (it showed no
	// mode for over 2 s on a busy CI machine), so wait longer while it has
	// none, and 2 s once it has one.
	const CFAbsoluteTime begin = CFAbsoluteTimeGetCurrent();
	CFAbsoluteTime deadline = begin + 2.0;
	BOOL appeared = NO;
	const int pointsWide = hiDPI ? width / 2 : width;
	int chose = 0; // 1: picked here, 2: by the helper
	BOOL helperTried = NO;
	CFAbsoluteTime lastListed = begin;
	int pw = 0, ph = 0;
	for (;;)
	{
		current_pixels(_displayID, &pw, &ph);
		if (!appeared && pw == 0)
		{
			// Says what CoreGraphics knows while the display is not up yet.
			static int ticks;
			if (ticks++ % 25 == 0)
			{
				CGDirectDisplayID ids[16];
				uint32_t n = 0;
				CGGetOnlineDisplayList(16, ids, &n);
				char list[128] = "";
				for (uint32_t i = 0; i < n; i++)
					snprintf(list + strlen(list), sizeof(list) - strlen(list), " %u", ids[i]);
				MRDP_DBG("virtual display %u not up yet: online%s; it is %s, %zux%zu, main thread %d",
				         _displayID, list, CGDisplayIsOnline(_displayID) ? "online" : "offline",
				         CGDisplayPixelsWide(_displayID), CGDisplayPixelsHigh(_displayID),
				         [NSThread isMainThread]);
			}
		}
		if (!appeared && pw > 0)
		{
			appeared = YES;
			deadline = CFAbsoluteTimeGetCurrent() + 2.0;
		}
		else if (!appeared)
			deadline = begin + 8.0;
		const BOOL rightPoints = (int)CGDisplayPixelsWide(_displayID) == pointsWide;
		if (pw == width && ph == height && rightPoints)
			break;
		// Without HiDPI points are pixels, so ScreenCaptureKit's list can say
		// the new size is in place while CoreGraphics still shows the old one.
		if (appeared && !hiDPI && CFAbsoluteTimeGetCurrent() - lastListed > 0.25)
		{
			int lw = 0, lh = 0;
			lastListed = CFAbsoluteTimeGetCurrent();
			if (listed_points(_displayID, &lw, &lh) && lw == width && lh == height)
			{
				MRDP_DBG("virtual display %u: listed at %dx%d while CoreGraphics shows %dx%d",
				         _displayID, lw, lh, pw, ph);
				pw = width;
				ph = height;
				break;
			}
		}
		if (CFAbsoluteTimeGetCurrent() > deadline)
			break;
		if (hiDPI && !chose)
		{
			if (choose_mode(_displayID, width, height, pointsWide, kCGConfigureForAppOnly))
				chose = 1;
			else if (!helperTried && mrdp_display_mode_count(_displayID) == 0)
			{
				helperTried = YES;
				if (choose_mode_elsewhere(_displayID, width, height, pointsWide))
				{
					chose = 2;
					deadline = CFAbsoluteTimeGetCurrent() + 1.0;
					MRDP_INFO("virtual display %u: a helper picked the %dx%d HiDPI mode", _displayID,
					          width, height);
				}
			}
		}
		// A display whose modes this process can't see shows its size in
		// points only; the helper saw the pixels.
		if (chose == 2 && (int)CGDisplayPixelsWide(_displayID) == pointsWide &&
		    (int)CGDisplayPixelsHigh(_displayID) == height / 2)
		{
			pw = width;
			ph = height;
			break;
		}
		// On the main thread, let the run loop take CoreGraphics' notices,
		// which is how this process learns the new size.
		if (![NSThread isMainThread] ||
		    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false) == kCFRunLoopRunFinished)
			usleep(20000);
	}
	_pixelWidth = pw;
	_pixelHeight = ph;
	_hiDPI = hiDPI && (int)CGDisplayPixelsWide(_displayID) * 2 == pw;
	if (pw != width || ph != height || _hiDPI != hiDPI)
	{
		MRDP_ERR("the virtual display shows %dx%d%s, not %dx%d%s", pw, ph, _hiDPI ? " (HiDPI)" : "",
		         width, height, hiDPI ? " (HiDPI)" : "");
		return NO;
	}
	_up = YES;
	return YES;
}

- (BOOL)mirrorOtherDisplays
{
	CGDirectDisplayID online[32];
	uint32_t count = 0;
	if (CGGetOnlineDisplayList(32, online, &count) != kCGErrorSuccess)
		return NO;
	CGDisplayConfigRef config = NULL;
	if (CGBeginDisplayConfiguration(&config) != kCGErrorSuccess)
		return NO;
	NSMutableArray<NSNumber *> *mirrored = [NSMutableArray array];
	for (uint32_t i = 0; i < count; i++)
	{
		const CGDirectDisplayID d = online[i];
		if (d == _displayID || CGDisplayIsInMirrorSet(d))
			continue;
		if (CGConfigureDisplayMirrorOfDisplay(config, d, _displayID) == kCGErrorSuccess)
			[mirrored addObject:@(d)];
	}
	const CGError err = CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly);
	if (err != kCGErrorSuccess)
	{
		MRDP_ERR("could not mirror the Mac's screens to the virtual display (error %d)", err);
		return NO;
	}
	_mirrored = mirrored;
	MRDP_INFO("%lu screen(s) now mirror the virtual display", (unsigned long)mirrored.count);
	return YES;
}

- (void)stopMirroring
{
	if (!_mirrored.count)
		return;
	CGDisplayConfigRef config = NULL;
	if (CGBeginDisplayConfiguration(&config) == kCGErrorSuccess)
	{
		for (NSNumber *d in _mirrored)
			CGConfigureDisplayMirrorOfDisplay(config, d.unsignedIntValue, kCGNullDirectDisplay);
		CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly);
	}
	_mirrored = nil;
}

- (void)invalidate
{
	[self stopMirroring];
	_display = nil;
}

- (void)dealloc
{
	[self invalidate];
}

@end
