// badgeprobe: which ways of capturing one window make macOS put its sharing
// badge over the window's title-bar buttons, and what draws the badge.
//
//   badgeprobe WINTESTAPP SECTION
#import <AppKit/AppKit.h>
#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <dlfcn.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

#include "../remoteapps/winshm.h"

static winshm* g_shm;
static pid_t g_pid;
static int g_stdin = -1;

static uint64_t now_ns(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}
static void run_for(double s)
{
	[NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]];
}
static void tell(NSString* c)
{
	c = [c stringByAppendingString:@"\n"];
	(void)write(g_stdin, c.UTF8String, strlen(c.UTF8String));
}
static uint32_t wid(int n)
{
	return g_shm->windows[n - 1].windowNumber;
}

static CFArrayRef (*g_capture)(int, const uint32_t*, int, uint32_t);
static int g_cid;

static CGImageRef grab(uint32_t w) CF_RETURNS_RETAINED
{
	CFArrayRef a = g_capture(g_cid, &w, 1, (1 << 11) | (1 << 8));
	CGImageRef i = (a && CFArrayGetCount(a)) ? CGImageRetain((CGImageRef)CFArrayGetValueAtIndex(a, 0)) : NULL;
	if (a)
		CFRelease(a);
	return i;
}

static void print_image(const char* name, CGImageRef image, CGRect crop)
{
	if (!image)
		return;
	CGImageRef part = CGRectIsEmpty(crop) ? CGImageRetain(image) : CGImageCreateWithImageInRect(image, crop);
	NSBitmapImageRep* rep = [[NSBitmapImageRep alloc] initWithCGImage:part];
	NSData* png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
	printf("IMAGE %s %zux%zu %s\n", name, CGImageGetWidth(part), CGImageGetHeight(part),
	       [png base64EncodedStringWithOptions:0].UTF8String);
	CGImageRelease(part);
	fflush(stdout);
}

static void badge(const char* name)
{
	NSArray* all = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID));
	NSMutableString* s = [NSMutableString string];
	for (NSDictionary* w in all)
	{
		if ([w[(id)kCGWindowOwnerPID] intValue] != g_pid)
			continue;
		CGRect r;
		CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &r);
		if (r.size.width < 120 && r.size.height < 60 && r.size.width > 8 && [w[(id)kCGWindowIsOnscreen] boolValue])
			[s appendFormat:@" [%@ %.0f,%.0f %.0fx%.0f '%@']", w[(id)kCGWindowNumber], r.origin.x, r.origin.y,
			                r.size.width, r.size.height, w[(id)kCGWindowName]];
	}
	printf("%s: %s%s\n", name, s.length ? "BADGE" : "no badge", s.UTF8String);
	char n[128];
	snprintf(n, sizeof n, "%s", name);
	for (char* p = n; *p; p++)
		if (*p == ' ')
			*p = '-';
	CGImageRef i = grab(wid(1));
	print_image(n, i, CGRectMake(0, 0, 200, 60));
	if (i)
		CGImageRelease(i);
	fflush(stdout);
}

@interface Sink : NSObject <SCStreamOutput, SCStreamDelegate>
@property(nonatomic) SCStream* stream;
@property(nonatomic) int frames;
@property(nonatomic) CGImageRef image;
@end
@implementation Sink
- (void)stream:(SCStream*)s didStopWithError:(NSError*)e
{
	printf("stopped: %s\n", e.localizedDescription.UTF8String);
}
- (void)stream:(SCStream*)s didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type
{
	CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
	if (!pb)
		return;
	if (++_frames != 20)
		return;
	CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef c = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetWidth(pb),
	                                       CVPixelBufferGetHeight(pb), 8, CVPixelBufferGetBytesPerRow(pb), cs,
	                                       kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
	_image = CGBitmapContextCreateImage(c);
	CGContextRelease(c);
	CGColorSpaceRelease(cs);
	CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
}
@end

static SCShareableContent* content(void)
{
	__block SCShareableContent* out = nil;
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[SCShareableContent getShareableContentExcludingDesktopWindows:NO
	                                           onScreenWindowsOnly:NO
	                                             completionHandler:^(SCShareableContent* c, NSError* e) {
		                                             out = c;
		                                             dispatch_semaphore_signal(done);
	                                             }];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
	return out;
}

static void try_stream(const char* name, SCContentFilter* f, void (^tweak)(SCStreamConfiguration*))
{
	SCStreamConfiguration* c = [SCStreamConfiguration new];
	c.width = 460;
	c.height = 332;
	c.scalesToFit = NO;
	c.showsCursor = NO;
	c.pixelFormat = kCVPixelFormatType_32BGRA;
	c.backgroundColor = NSColor.clearColor.CGColor;
	c.minimumFrameInterval = CMTimeMake(1, 60);
	@try
	{
		if (tweak)
			tweak(c);
	}
	@catch (NSException* e)
	{
		printf("%s: %s\n", name, e.reason.UTF8String);
		return;
	}
	Sink* s = [Sink new];
	s.stream = [[SCStream alloc] initWithFilter:f configuration:c delegate:s];
	[s.stream addStreamOutput:s type:SCStreamOutputTypeScreen sampleHandlerQueue:dispatch_queue_create("s", 0) error:nil];
	__block NSError* failed = nil;
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[s.stream startCaptureWithCompletionHandler:^(NSError* e) {
		failed = e;
		dispatch_semaphore_signal(done);
	}];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
	run_for(1.5);
	printf("%s: %d frames %s\n", name, s.frames, failed.localizedDescription.UTF8String ?: "");
	badge(name);
	char n[128];
	snprintf(n, sizeof n, "stream-%s", name);
	for (char* p = n; *p; p++)
		if (*p == ' ')
			*p = '-';
	print_image(n, s.image, CGRectZero);
	[s.stream stopCaptureWithCompletionHandler:^(NSError* e) {
		dispatch_semaphore_signal(done);
	}];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
	run_for(0.7);
}

static void set(id o, NSString* key, id v)
{
	[o setValue:v forKey:key];
}

static void streams(void)
{
	SCShareableContent* c = content();
	SCWindow* w = nil;
	SCRunningApplication* app = nil;
	for (SCWindow* x in c.windows)
		if (x.windowID == wid(1))
			w = x;
	for (SCRunningApplication* a in c.applications)
		if (a.processID == g_pid)
			app = a;
	SCDisplay* d = c.displays.firstObject;
	printf("window %u, app %d, display %u\n", w.windowID, app.processID, d.displayID);
	badge("before");
	const CGRect f = w.frame;
	void (^at)(SCStreamConfiguration*) = ^(SCStreamConfiguration* k) {
		k.sourceRect = f;
	};
	try_stream("display", [[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]], at);
	try_stream("display with window", [[SCContentFilter alloc] initWithDisplay:d includingWindows:@[ w ]], at);
	try_stream("display with app",
	           [[SCContentFilter alloc] initWithDisplay:d includingApplications:@[ app ] exceptingWindows:@[]], at);
	try_stream("window", [[SCContentFilter alloc] initWithDesktopIndependentWindow:w], nil);
	for (NSString* key in @[ @"systemRecording", @"isScreenshot", @"presenterOverlayPrivacyAlertSetting" ])
		try_stream([@"window " stringByAppendingString:key].UTF8String,
		           [[SCContentFilter alloc] initWithDesktopIndependentWindow:w], ^(SCStreamConfiguration* k) {
			           set(k, key, @1);
		           });
	SCContentFilter* all = [[SCContentFilter alloc] initWithDesktopIndependentWindow:w];
	@try
	{
		set(all, @"shareAll", @YES);
		try_stream("window shareAll", all, nil);
	}
	@catch (NSException* e)
	{
		printf("shareAll: %s\n", e.reason.UTF8String);
	}
}

static void methods_of(Class k, NSString* pattern)
{
	if (!k)
		return;
	NSRegularExpression* re = [NSRegularExpression regularExpressionWithPattern:pattern options:NSRegularExpressionCaseInsensitive error:nil];
	for (int meta = 0; meta < 2; meta++)
	{
		unsigned m = 0;
		Method* ms = class_copyMethodList(meta ? object_getClass(k) : k, &m);
		for (unsigned j = 0; j < m; j++)
		{
			NSString* n = NSStringFromSelector(method_getName(ms[j]));
			if ([re firstMatchInString:n options:0 range:NSMakeRange(0, n.length)])
				printf("%s %s[%s] %s\n", class_getName(k), meta ? "+" : "-", n.UTF8String, method_getTypeEncoding(ms[j]));
		}
		free(ms);
	}
}

static void dump(void)
{
	methods_of(SCStream.class, @"client|output|init|start|sharing");
	methods_of(SCContentFilter.class, @"init|sharing|serial|share");
	methods_of(SCStreamConfiguration.class, @"client|record|screenshot|sharing");
	for (NSString* n in @[ @"SLContentStream", @"SLContentFilter", @"SLContentStreamUpdate", @"SLSharingSession",
		                   @"SLSharingSessionContent", @"SLSharingSessionManager", @"SCStreamManager", @"RPDaemonProxy" ])
		methods_of(NSClassFromString(n), @".");
	const char* fns[] = { "SLSHWCaptureStreamCreateWithWindow", "SLContentStreamCreate", "SLSDisplayStreamCreateCustom" };
	for (size_t i = 0; i < 3; i++)
	{
		const uint32_t* f = dlsym(RTLD_DEFAULT, fns[i]);
		printf("CODE %s %p", fns[i], (void*)f);
		for (int j = 0; f && j < 200; j++)
			printf(" %08x", ((const uint32_t*)((uintptr_t)f & 0x7fffffffffffull))[j]);
		printf("\n");
	}
	const char* keys[] = { "kSLContentStreamDisableWindowSharingIndicatorKey", "kSLContentStreamWindowRecordingIndicatorKey",
		                   "kSLContentStreamFrameSizeKey", "kSLCaptureStreamWindowRecordingIndicator" };
	for (size_t i = 0; i < 4; i++)
	{
		CFTypeRef* v = dlsym(RTLD_DEFAULT, keys[i]);
		printf("%s = %s\n", keys[i], v ? [(__bridge id)*v description].UTF8String : "none");
	}
}

static NSString* log_from(NSUInteger mark)
{
	NSData* d = [NSData dataWithContentsOfFile:@"/tmp/badge.log"];
	if (d.length <= mark)
		return @"";
	NSString* s = [[NSString alloc] initWithData:[d subdataWithRange:NSMakeRange(mark, d.length - mark)] encoding:NSUTF8StringEncoding];
	NSMutableArray* o = [NSMutableArray array];
	for (NSString* l in [s componentsSeparatedByString:@"\n"])
		if ([l containsString:@"occlusion"])
			[o addObject:[l substringFromIndex:[l rangeOfString:@"occlusion"].location]];
	return [o componentsJoinedByString:@", "];
}

static void occlusion(void)
{
	SCWindow* w = nil;
	for (SCWindow* x in content().windows)
		if (x.windowID == wid(1))
			w = x;
	SCStreamConfiguration* c = [SCStreamConfiguration new];
	c.width = 460;
	c.height = 332;
	c.scalesToFit = NO;
	c.minimumFrameInterval = CMTimeMake(1, 60);
	Sink* s = [Sink new];
	s.stream = [[SCStream alloc] initWithFilter:[[SCContentFilter alloc] initWithDesktopIndependentWindow:w] configuration:c delegate:s];
	[s.stream addStreamOutput:s type:SCStreamOutputTypeScreen sampleHandlerQueue:dispatch_queue_create("s", 0) error:nil];
	((void (*)(id, SEL, long))objc_msgSend)(s.stream, NSSelectorFromString(@"setClientOutputType:"), 0);
	[s.stream startCaptureWithCompletionHandler:^(NSError* e){
	}];
	run_for(0.7);
	NSWindow* cover = [[NSWindow alloc] initWithContentRect:NSScreen.mainScreen.frame
	                                              styleMask:NSWindowStyleMaskBorderless
	                                                backing:NSBackingStoreBuffered
	                                                  defer:NO];
	cover.backgroundColor = NSColor.orangeColor;
	cover.releasedWhenClosed = NO;
	void (^watch)(const char*, NSUInteger) = ^(const char* name, NSUInteger mark) {
		s.frames = 0;
		run_for(1.5);
		const int first = s.frames;
		run_for(2);
		printf("occlusion %s: %d frames in 1.5 s, then %d in 2 s; %s\n", name, first, s.frames - first, log_from(mark).UTF8String);
	};
	watch("in front", 0);
	SCShareableContent* all = content();
	SCRunningApplication* app = nil;
	for (SCRunningApplication* a in all.applications)
		if (a.processID == g_pid)
			app = a;
	for (int way = 0; way < 4; way++)
	{
		SCStream* keeper = nil;
		SCStreamConfiguration* k = [SCStreamConfiguration new];
		k.width = k.height = 2;
		k.minimumFrameInterval = way == 3 ? CMTimeMake(10, 1) : CMTimeMake(1, 60);
		SCDisplay* d = all.displays.firstObject;
		if (way)
			keeper = [[SCStream alloc]
			    initWithFilter:way == 1 ? [[SCContentFilter alloc] initWithDisplay:d includingApplications:@[ app ] exceptingWindows:@[]]
			                            : [[SCContentFilter alloc] initWithDisplay:d includingWindows:@[ w ]]
			     configuration:k
			          delegate:nil];
		Sink* other = [Sink new];
		[keeper addStreamOutput:other type:SCStreamOutputTypeScreen sampleHandlerQueue:dispatch_queue_create("k", 0) error:nil];
		if (keeper)
			((void (*)(id, SEL, long))objc_msgSend)(keeper, NSSelectorFromString(@"setClientOutputType:"), 0);
		[keeper startCaptureWithCompletionHandler:^(NSError* e){
		}];
		run_for(0.5);
		const char* ways[] = { "alone", "with the app on the screen", "with it on the screen", "with it on the screen, seldom" };
		char name[128];
		NSUInteger mark = [NSData dataWithContentsOfFile:@"/tmp/badge.log"].length;
		[cover orderFrontRegardless];
		snprintf(name, sizeof name, "covered by another app, %s", ways[way]);
		watch(name, mark);
		[cover orderOut:nil];
		mark = [NSData dataWithContentsOfFile:@"/tmp/badge.log"].length;
		tell(@"move 2 0 30");
		tell(@"size 2 1000 700");
		tell(@"front 2");
		snprintf(name, sizeof name, "covered by its own app, %s", ways[way]);
		watch(name, mark);
		tell(@"size 2 460 328");
		tell(@"front 1");
		badge(ways[way]);
		[keeper stopCaptureWithCompletionHandler:^(NSError* e){
		}];
		run_for(0.3);
	}
	[s.stream stopCaptureWithCompletionHandler:^(NSError* e){
	}];
	run_for(0.3);
}

@interface Ear : NSObject <SCStreamOutput>
@property(nonatomic) int buffers;
@property(nonatomic) double loudest;
@end
@implementation Ear
- (void)stream:(SCStream*)s didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type
{
	if (type != SCStreamOutputTypeAudio)
		return;
	_buffers++;
	CMBlockBufferRef b = CMSampleBufferGetDataBuffer(sb);
	const size_t n = b ? CMBlockBufferGetDataLength(b) : 0;
	NSMutableData* d = [NSMutableData dataWithLength:n];
	if (n && CMBlockBufferCopyDataBytes(b, 0, n, d.mutableBytes) == noErr)
		for (size_t i = 0; i < n / 4; i++)
			_loudest = MAX(_loudest, fabs(((const float*)d.bytes)[i]));
}
@end

static void sound(void)
{
	for (int way = 0; way < 6; way++)
	{
		SCShareableContent* c = content();
		SCRunningApplication* app = nil;
		NSMutableArray* others = [NSMutableArray array];
		for (SCRunningApplication* a in c.applications)
			if (a.processID == g_pid)
				app = a;
			else
				[others addObject:a];
		SCDisplay* d = c.displays.firstObject;
		SCContentFilter* f = way < 3 ? [[SCContentFilter alloc] initWithDisplay:d includingApplications:@[ app ] exceptingWindows:@[]]
		                     : way < 5 ? [[SCContentFilter alloc] initWithDisplay:d excludingApplications:others exceptingWindows:@[]]
		                               : [[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]];
		SCStreamConfiguration* k = [SCStreamConfiguration new];
		k.capturesAudio = YES;
		k.width = k.height = 2;
		Ear* e = [Ear new];
		SCStream* s = [[SCStream alloc] initWithFilter:f configuration:k delegate:nil];
		[s addStreamOutput:e type:SCStreamOutputTypeAudio sampleHandlerQueue:dispatch_queue_create("a", 0) error:nil];
		void (*set)(id, SEL, long) = (void (*)(id, SEL, long))objc_msgSend;
		if (way == 1 || way == 4)
			set(s, NSSelectorFromString(@"setClientOutputType:"), 0);
		dispatch_semaphore_t done = dispatch_semaphore_create(0);
		__block NSError* failed = nil;
		[s startCaptureWithCompletionHandler:^(NSError* x) {
			failed = x;
			dispatch_semaphore_signal(done);
		}];
		dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
		if (way == 2)
			set(s, NSSelectorFromString(@"setClientOutputType:"), 0);
		run_for(0.5);
		tell(@"sound 1");
		run_for(1.5);
		const char* names[] = { "app", "app type 0", "app type 0 later", "not others", "not others type 0", "display" };
		printf("sound %s: %d buffers, loudest %.3f %s\n", names[way], e.buffers, e.loudest, failed.localizedDescription.UTF8String ?: "");
		badge(names[way]);
		[s stopCaptureWithCompletionHandler:^(NSError* x) {
			dispatch_semaphore_signal(done);
		}];
		dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
		run_for(0.7);
	}
}

static void client(void)
{
	SCWindow* w = nil;
	for (SCWindow* x in content().windows)
		if (x.windowID == wid(1))
			w = x;
	badge("before");
	for (long type = 0; type <= 6; type++)
		for (int after = 0; after < 2; after++)
		{
			SCStreamConfiguration* c = [SCStreamConfiguration new];
			c.width = 460;
			c.height = 332;
			c.showsCursor = NO;
			c.pixelFormat = kCVPixelFormatType_32BGRA;
			c.minimumFrameInterval = CMTimeMake(1, 60);
			Sink* s = [Sink new];
			s.stream = [[SCStream alloc] initWithFilter:[[SCContentFilter alloc] initWithDesktopIndependentWindow:w]
			                              configuration:c
			                                   delegate:s];
			SEL set = NSSelectorFromString(@"setClientOutputType:");
			if (![s.stream respondsToSelector:set])
				return (void)printf("no client output type\n");
			if (!after)
				((void (*)(id, SEL, long))objc_msgSend)(s.stream, set, type);
			[s.stream addStreamOutput:s type:SCStreamOutputTypeScreen sampleHandlerQueue:dispatch_queue_create("s", 0) error:nil];
			if (after)
				((void (*)(id, SEL, long))objc_msgSend)(s.stream, set, type);
			__block NSError* failed = nil;
			dispatch_semaphore_t done = dispatch_semaphore_create(0);
			[s.stream startCaptureWithCompletionHandler:^(NSError* e) {
				failed = e;
				dispatch_semaphore_signal(done);
			}];
			dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
			run_for(1.2);
			char n[64];
			snprintf(n, sizeof n, "client type %ld %s", type, after ? "after" : "before");
			printf("%s: now %ld, %d frames %s\n", n, ((long (*)(id, SEL))objc_msgSend)(s.stream, NSSelectorFromString(@"clientOutputType")),
			       s.frames, failed.localizedDescription.UTF8String ?: "");
			badge(n);
			[s.stream stopCaptureWithCompletionHandler:^(NSError* e) {
				dispatch_semaphore_signal(done);
			}];
			dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
			run_for(0.6);
		}
}

static int by_double(const void* a, const void* b)
{
	const double x = *(double*)a, y = *(double*)b;
	return x < y ? -1 : x > y;
}

static void hw(void)
{
	for (NSString* size in @[ @"size 1 460 328", @"size 1 980 640" ])
	{
		tell(size);
		run_for(0.6);
		enum
		{
			N = 200
		};
		double call[N], read[N], late[N];
		int nlate = 0, last = -1;
		const uint64_t began = now_ns();
		for (int i = 0; i < N; i++)
		{
			const uint64_t t = now_ns();
			CGImageRef im = grab(wid(1));
			const uint64_t u = now_ns();
			CFDataRef data = im ? CGDataProviderCopyData(CGImageGetDataProvider(im)) : NULL;
			const uint64_t v = now_ns();
			call[i] = (u - t) / 1e6;
			read[i] = (v - u) / 1e6;
			if (data)
			{
				winshm_window* w = &g_shm->windows[0];
				const double k = CGImageGetWidth(im) / w->width;
				const size_t at = (size_t)(w->y * k) * CGImageGetBytesPerRow(im) + (size_t)(w->x * k) * 4 + 1;
				const int level = at < (size_t)CFDataGetLength(data) ? winshm_level(CFDataGetBytePtr(data)[at]) : -1;
				if (level >= 0 && level != last && w->commitNs[level] && v - w->commitNs[level] < 1000000000ull)
					late[nlate++] = (v - w->commitNs[level]) / 1e6;
				last = level;
				if (i == 0)
					printf("image %zux%zu, %zu bits, info %x\n", CGImageGetWidth(im), CGImageGetHeight(im),
					       CGImageGetBitsPerPixel(im), CGImageGetBitmapInfo(im));
				CFRelease(data);
			}
			if (im)
				CGImageRelease(im);
		}
		const double s = (now_ns() - began) / 1e9;
		qsort(call, N, 8, by_double);
		qsort(read, N, 8, by_double);
		qsort(late, (size_t)nlate, 8, by_double);
		printf("hw %s: call p50 %.1f p95 %.1f ms, read p50 %.1f p95 %.1f ms, %.0f a second, draw->here p50 %.1f p95 %.1f "
		       "ms (n=%d)\n",
		       size.UTF8String, call[N / 2], call[N * 95 / 100], read[N / 2], read[N * 95 / 100], N / s,
		       nlate ? late[nlate / 2] : -1, nlate ? late[nlate * 95 / 100] : -1, nlate);
	}
	badge("after many hw captures");
}

// ---- What draws it ----

static void scan(const char* image, NSRegularExpression* re)
{
	dlopen(image, RTLD_LAZY);
	const char* base = strrchr(image, '/') + 1;
	for (uint32_t i = 0; i < _dyld_image_count(); i++)
	{
		const char* n = _dyld_get_image_name(i);
		const char* b = strrchr(n, '/');
		if (!b || strcmp(b + 1, base))
			continue;
		const struct mach_header_64* mh = (const void*)_dyld_get_image_header(i);
		const char* sections[] = { "__cstring", "__objc_methname", "__objc_classname" };
		for (int s = 0; s < 3; s++)
		{
			unsigned long size = 0;
			const char* p = (const char*)getsectiondata(mh, "__TEXT", sections[s], &size);
			for (const char* e = p + size; p && p < e; p += strlen(p) + 1)
			{
				if (strlen(p) < 4 || strlen(p) > 160)
					continue;
				NSString* str = @(p);
				if (str && [re firstMatchInString:str options:0 range:NSMakeRange(0, str.length)])
					printf("%s %s: %s\n", base, sections[s] + 2, p);
			}
		}
	}
	fflush(stdout);
}

static void strings(void)
{
	NSRegularExpression* re = [NSRegularExpression
	    regularExpressionWithPattern:
	        @"sharing(Indicator|Pill|Control|Badge|UI|State|Status|Overlay|Info|Picker|Menu|Active)|pill|beingShared|"
	        @"isShared(Window)?$|windowShar|screenShar|ScreenCapture|captureIndicator|StreamCapture|SharedWindow|"
	        @"ShareWindow|stopSharing|ContentStream"
	                         options:NSRegularExpressionCaseInsensitive
	                           error:nil];
	scan("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit", re);
	scan("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", re);
	scan("/System/Library/Frameworks/ScreenCaptureKit.framework/Versions/A/ScreenCaptureKit", re);
	NSRegularExpression* cls = [NSRegularExpression regularExpressionWithPattern:@"Shar(e|ing)|Pill|ScreenCapt|Badge"
	                                                                     options:0
	                                                                       error:nil];
	unsigned n = 0;
	const char** names = objc_copyClassNamesForImage("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit", &n);
	for (unsigned i = 0; i < n; i++)
	{
		NSString* s = @(names[i]);
		if (![cls firstMatchInString:s options:0 range:NSMakeRange(0, s.length)])
			continue;
		printf("class %s < %s:", names[i], class_getName(class_getSuperclass(objc_getClass(names[i]))));
		for (int meta = 0; meta < 2; meta++)
		{
			unsigned m = 0;
			Class k = objc_getClass(names[i]);
			Method* ms = class_copyMethodList(meta ? object_getClass(k) : k, &m);
			for (unsigned j = 0; j < m; j++)
				printf(" %s%s", meta ? "+" : "-", sel_getName(method_getName(ms[j])));
			free(ms);
		}
		printf("\n");
	}
}

// ---- Notifications of window changes ----

static uint64_t g_since;
static void note(uint32_t type, void* data, size_t length, void* context, int cid)
{
	printf("  %s %u (%.1f ms, %zu bytes, first %u)\n", (const char*)context, type, (now_ns() - g_since) / 1e6, length,
	       length >= 4 ? *(uint32_t*)data : 0);
}

static void notes(void)
{
	int (*new_connection)(int, int*) = dlsym(RTLD_DEFAULT, "SLSNewConnection");
	CGError (*reg)(int, void*, uint32_t, void*) = dlsym(RTLD_DEFAULT, "SLSRegisterConnectionNotifyProc");
	CGError (*reg2)(void*, uint32_t, void*) = dlsym(RTLD_DEFAULT, "SLSRegisterNotifyProc");
	CGError (*req)(int, const uint32_t*, int) = dlsym(RTLD_DEFAULT, "SLSRequestNotificationsForWindows");
	printf("connection %d, new %p reg %p reg2 %p req %p\n", g_cid, new_connection, reg, reg2, req);
	const uint32_t types[] = { 804, 806, 807, 808, 811, 815, 816, 1204, 1322, 1325, 1326, 1327, 1328, 1508 };
	int bad = 0;
	for (size_t i = 0; i < sizeof types / sizeof *types; i++)
	{
		bad += reg(g_cid, note, types[i], "connection") != 0;
		if (reg2)
			bad += reg2(note, types[i], "session") != 0;
	}
	uint32_t list[2] = { wid(1), wid(2) };
	printf("%d refused, windows %d\n", bad, req(g_cid, list, 2));
	for (NSString* c in @[ @"move 1 80 90", @"size 1 500 400", @"title 1 Hello", @"popup 1", @"front 2" ])
	{
		g_since = now_ns();
		printf("%s\n", c.UTF8String);
		tell(c);
		if ([NSProcessInfo.processInfo.arguments containsObject:@"nsapp"])
		{
			const double until = CACurrentMediaTime() + 0.8;
			while (CACurrentMediaTime() < until)
			{
				NSEvent* e = [NSApp nextEventMatchingMask:NSEventMaskAny
				                                untilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]
				                                   inMode:NSDefaultRunLoopMode
				                                  dequeue:YES];
				if (e)
					[NSApp sendEvent:e];
			}
		}
		else
			run_for(0.8);
	}
}

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		setvbuf(stdout, NULL, _IOLBF, 0);
		[NSApplication sharedApplication];
		[NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
		void* sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_GLOBAL);
		g_capture = dlsym(sl, "SLSHWCaptureWindowList");
		int (*conn)(void) = dlsym(sl, "SLSMainConnectionID");
		g_cid = conn();
		const char* section = argv[2];
		printf("==== %s\n", section);
		if (!strcmp(section, "dump"))
		{
			dump();
			return 0;
		}
		if (!strcmp(section, "strings"))
		{
			strings();
			return 0;
		}
		NSString* shm = @"/tmp/badge.shm";
		unlink(shm.UTF8String);
		NSTask* task = [NSTask new];
		task.executableURL = [NSURL fileURLWithPath:@(argv[1])];
		task.arguments = @[ @"--shm", shm, @"--log", @"/tmp/badge.log", @"--windows", @"2" ];
		NSPipe* in = [NSPipe pipe];
		task.standardInput = in;
		[task launchAndReturnError:nil];
		g_stdin = in.fileHandleForWriting.fileDescriptor;
		g_pid = task.processIdentifier;
		run_for(2);
		const int fd = open(shm.UTF8String, O_RDWR);
		g_shm = mmap(NULL, sizeof(winshm), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		if (g_shm == MAP_FAILED || !wid(1))
		{
			printf("the test app did not start\n");
			return 1;
		}
		tell(@"front 1");
		run_for(0.5);
		if (!strcmp(section, "streams"))
			streams();
		else if (!strcmp(section, "occlusion"))
			occlusion();
		else if (!strcmp(section, "sound"))
			sound();
		else if (!strcmp(section, "client"))
			client();
		else if (!strcmp(section, "hw"))
			hw();
		else if (!strcmp(section, "notes"))
			notes();
		[task terminate];
	}
	return 0;
}
