// soundprobe: whether a capture of one app hears the app's first sound, and
// what makes it miss one.
//
//   soundprobe listen SECONDS
//   soundprobe fresh|silence [busy] [awake] [streams] [loose]
//
// listen: what the whole Mac plays, and when its output runs. fresh: new apps, each playing two sounds. silence: one app, after longer and
// longer silences. busy: with every processor taken. awake: with the output
// device kept running by this program. streams: the app draws in seven windows
// all the time, and each is captured. loose: the app doesn't keep the sound.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <objc/message.h>

#include <math.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <unistd.h>

extern char** environ;

static double now(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

static void run_for(double s)
{
	[NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]];
}

@interface Player : NSObject <NSSoundDelegate>
@end
@implementation Player
- (void)sound:(NSSound*)s didFinishPlaying:(BOOL)ok
{
	printf("      %.3f the app: finished, %d\n", now(), ok);
	fflush(stdout);
}
@end

@interface Moving : NSView
@end
@implementation Moving
- (void)drawRect:(NSRect)r
{
	static int n;
	[[NSColor colorWithHue:(n++ % 360) / 360.0 saturation:0.5 brightness:0.9 alpha:1] setFill];
	NSRectFill(self.bounds);
	for (int i = 0; i < 12; i++)
		[[NSString stringWithFormat:@"%d some text that changes %d", i, n] drawAtPoint:NSMakePoint(10, 20 * i) withAttributes:nil];
}
@end

static int player(BOOL draws, BOOL loose)
{
	NSApplication* app = NSApplication.sharedApplication;
	app.activationPolicy = NSApplicationActivationPolicyRegular;
	NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(200, 200, 300, 200)
	                                          styleMask:NSWindowStyleMaskTitled
	                                            backing:NSBackingStoreBuffered
	                                              defer:NO];
	[w orderFrontRegardless];
	NSMutableArray<Moving*>* views = [NSMutableArray array];
	for (int i = 0; draws && i < 7; i++)
	{
		NSWindow* m = [[NSWindow alloc] initWithContentRect:NSMakeRect(60 + 36 * i, 300 - 30 * i, 460, 300)
		                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
		                                            backing:NSBackingStoreBuffered
		                                              defer:NO];
		m.releasedWhenClosed = NO;
		m.contentView = [Moving new];
		[views addObject:(Moving*)m.contentView];
		[m orderFrontRegardless];
	}
	if (draws)
		[NSTimer scheduledTimerWithTimeInterval:1 / 60.0
		                                repeats:YES
		                                  block:^(NSTimer* t) {
			                                  for (Moving* v in views)
				                                  v.needsDisplay = YES;
		                                  }];
	Player* delegate = [Player new];
	NSSound* glass = loose ? nil : [NSSound soundNamed:@"Glass"];
	glass.delegate = delegate;
	NSFileHandle* in = NSFileHandle.fileHandleWithStandardInput;
	in.readabilityHandler = ^(NSFileHandle* h) {
		NSData* d = h.availableData;
		if (!d.length)
			exit(0);
		dispatch_async(dispatch_get_main_queue(), ^{
			const double from = now();
			const BOOL ok = [glass ?: [NSSound soundNamed:@"Glass"] play];
			printf("      %.3f the app: play took %.0f ms, %d\n", from, (now() - from) * 1000, ok);
			fflush(stdout);
		});
	};
	[app run];
	return 0;
}

@interface Ear : NSObject <SCStreamOutput>
@property(nonatomic) NSString* name;
@property(nonatomic) SCStream* stream;
@property(nonatomic) double first, heard, last;
@property(nonatomic) int buffers;
@end
@implementation Ear
- (void)stream:(SCStream*)s didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type
{
	if (type != SCStreamOutputTypeAudio)
		return;
	CMBlockBufferRef b = CMSampleBufferGetDataBuffer(sb);
	const size_t n = b ? CMBlockBufferGetDataLength(b) : 0;
	NSMutableData* d = [NSMutableData dataWithLength:n];
	if (!n || CMBlockBufferCopyDataBytes(b, 0, n, d.mutableBytes) != noErr)
		return;
	double loudest = 0;
	for (size_t i = 0; i < n / 4; i++)
		loudest = MAX(loudest, fabs(((const float*)d.bytes)[i]));
	@synchronized(self)
	{
		const double t = now();
		if (_last && t - _last > 0.2)
			printf("      %.3f %s: nothing came for %.0f ms\n", t, _name.UTF8String, (t - _last) * 1000);
		_last = t;
		_buffers++;
		if (loudest < 1e-5)
			return;
		if (!_first)
			_first = t;
		_heard += CMSampleBufferGetNumSamples(sb) / 48000.0;
	}
}
- (void)reset
{
	@synchronized(self)
	{
		_first = _heard = 0;
		_buffers = 0;
	}
}
@end

static SCShareableContent* content(void)
{
	__block SCShareableContent* got = nil;
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[SCShareableContent getShareableContentExcludingDesktopWindows:NO
	                                           onScreenWindowsOnly:NO
	                                             completionHandler:^(SCShareableContent* c, NSError* e) {
		                                             got = c;
		                                             dispatch_semaphore_signal(done);
	                                             }];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
	return got;
}

static Ear* listen_to(pid_t pid)
{
	SCShareableContent* c = content();
	SCRunningApplication* app = nil;
	for (SCRunningApplication* a in c.applications)
		if (a.processID == pid)
			app = a;
	SCDisplay* d = c.displays.firstObject;
	if (!d || (pid && !app))
		return nil;
	SCContentFilter* f = pid ? [[SCContentFilter alloc] initWithDisplay:d includingApplications:@[ app ] exceptingWindows:@[]]
	                         : [[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]];
	SCStreamConfiguration* k = [SCStreamConfiguration new];
	k.capturesAudio = YES;
	k.sampleRate = 48000;
	k.channelCount = 2;
	k.width = k.height = 2;
	Ear* e = [Ear new];
	e.name = pid ? @"the app's capture" : @"the Mac's capture";
	e.stream = [[SCStream alloc] initWithFilter:f configuration:k delegate:nil];
	[e.stream addStreamOutput:e type:SCStreamOutputTypeAudio sampleHandlerQueue:dispatch_queue_create("ear", 0) error:nil];
	((void (*)(id, SEL, long))objc_msgSend)(e.stream, NSSelectorFromString(@"setClientOutputType:"), 0);
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[e.stream startCaptureWithCompletionHandler:^(NSError* x) {
		if (x)
			printf("      %s: %s\n", e.name.UTF8String, x.localizedDescription.UTF8String);
		dispatch_semaphore_signal(done);
	}];
	dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
	return e;
}

@interface Eye : NSObject <SCStreamOutput>
@property(nonatomic) SCStream* stream;
@end
static atomic_int g_frames;
@implementation Eye
- (void)stream:(SCStream*)s didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type
{
	if (CMSampleBufferGetImageBuffer(sb))
		atomic_fetch_add(&g_frames, 1);
}
@end

static NSArray<Eye*>* look_at(pid_t pid)
{
	SCShareableContent* c = content();
	NSMutableArray* eyes = [NSMutableArray array];
	for (SCWindow* w in c.windows)
	{
		if (w.owningApplication.processID != pid || w.frame.size.width < 300)
			continue;
		for (int k = 0; k < 2; k++)
		{
			SCStreamConfiguration* g = [SCStreamConfiguration new];
			g.width = k ? 2 : (size_t)w.frame.size.width * 2;
			g.height = k ? 2 : (size_t)w.frame.size.height * 2;
			g.minimumFrameInterval = CMTimeMake(1, 60);
			Eye* e = [Eye new];
			SCContentFilter* f = k ? [[SCContentFilter alloc] initWithDisplay:c.displays.firstObject includingWindows:@[ w ]]
			                       : [[SCContentFilter alloc] initWithDesktopIndependentWindow:w];
			e.stream = [[SCStream alloc] initWithFilter:f configuration:g delegate:nil];
			[e.stream addStreamOutput:e type:SCStreamOutputTypeScreen sampleHandlerQueue:dispatch_queue_create("eye", 0) error:nil];
			((void (*)(id, SEL, long))objc_msgSend)(e.stream, NSSelectorFromString(@"setClientOutputType:"), 0);
			[e.stream startCaptureWithCompletionHandler:^(NSError* x) {
				if (x)
					printf("      a window's capture: %s\n", x.localizedDescription.UTF8String);
			}];
			[eyes addObject:e];
		}
	}
	return eyes;
}

static AudioObjectID output(void)
{
	AudioObjectPropertyAddress a = { kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, 0 };
	AudioObjectID d = 0;
	UInt32 size = sizeof d;
	AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, &d);
	return d;
}

static void watch_output(void)
{
	const AudioObjectID d = output();
	AudioObjectPropertyAddress name = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, 0 };
	CFStringRef s = NULL;
	UInt32 size = sizeof s;
	AudioObjectGetPropertyData(d, &name, 0, NULL, &size, &s);
	printf("output: %u '%s'\n", d, ((__bridge NSString*)s).UTF8String);
	AudioObjectPropertyAddress a = { kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, 0 };
	AudioObjectAddPropertyListenerBlock(d, &a, dispatch_queue_create("output", 0), ^(UInt32 n, const AudioObjectPropertyAddress* x) {
		UInt32 on = 0, len = sizeof on;
		AudioObjectPropertyAddress b = { kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, 0 };
		AudioObjectGetPropertyData(d, &b, 0, NULL, &len, &on);
		printf("      %.3f output: %s\n", now(), on ? "runs" : "stopped");
	});
}

static int g_missed[2], g_tries;

static void one(int to, NSArray<Ear*>* ears, const char* what)
{
	for (Ear* e in ears)
		[e reset];
	const double from = now();
	(void)write(to, "p", 1);
	run_for(3.2);
	g_tries++;
	printf("  %.3f %s:", from, what);
	for (NSUInteger i = 0; i < ears.count; i++)
	{
		Ear* e = ears[i];
		if (e.heard)
			printf(" %s heard %.0f ms, %.0f ms after;", e.name.UTF8String, e.heard * 1000, (e.first - from) * 1000);
		else
			printf(" %s MISSED it (%d buffers);", e.name.UTF8String, e.buffers);
		g_missed[i] += !e.heard;
	}
	printf("\n");
	fflush(stdout);
}

static pid_t launch(const char* self, BOOL draws, BOOL loose, int* to)
{
	int p[2];
	pipe(p);
	posix_spawn_file_actions_t actions;
	posix_spawn_file_actions_init(&actions);
	posix_spawn_file_actions_adddup2(&actions, p[0], 0);
	posix_spawn_file_actions_addclose(&actions, p[1]);
	pid_t pid = 0;
	char* args[] = { (char*)self, "player", draws ? "draws" : "-", loose ? "loose" : "-", NULL };
	posix_spawn(&pid, self, &actions, NULL, args, environ);
	close(p[0]);
	*to = p[1];
	return pid;
}

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		setvbuf(stdout, NULL, _IOLBF, 0);
		signal(SIGPIPE, SIG_IGN);
		if (argc > 1 && !strcmp(argv[1], "player"))
			return player(!strcmp(argv[2], "draws"), !strcmp(argv[3], "loose"));
		[NSApplication sharedApplication];
		if (argc > 2 && !strcmp(argv[1], "listen"))
		{
			watch_output();
			Ear* mac = listen_to(0);
			const double end = now() + atof(argv[2]);
			while (now() < end)
			{
				run_for(0.1);
				@synchronized(mac)
				{
					if (mac.first && now() - mac.first > 2.5)
					{
						printf("%.0f MAC    %.0f ms heard\n", mac.first * 1e9, mac.heard * 1000);
						[mac reset];
					}
				}
			}
			return 0;
		}
		BOOL busy = NO, awake = NO, silence = NO, streams = NO, loose = NO;
		for (int i = 1; i < argc; i++)
		{
			busy = busy || !strcmp(argv[i], "busy");
			awake = awake || !strcmp(argv[i], "awake");
			loose = loose || !strcmp(argv[i], "loose");
			streams = streams || !strcmp(argv[i], "streams");
			silence = silence || !strcmp(argv[i], "silence");
		}
		printf("==== %s%s%s%s%s\n", silence ? "silence" : "fresh", busy ? " busy" : "", awake ? " awake" : "",
		       streams ? " streams" : "", loose ? " loose" : "");
		watch_output();
		NSMutableArray* tasks = [NSMutableArray array];
		for (NSUInteger i = 0; busy && i < NSProcessInfo.processInfo.activeProcessorCount; i++)
		{
			NSTask* t = [NSTask new];
			t.launchPath = @"/usr/bin/yes";
			t.standardOutput = NSFileHandle.fileHandleWithNullDevice;
			[t launch];
			[tasks addObject:t];
		}
		AVAudioEngine* engine = nil;
		if (awake)
		{
			engine = [AVAudioEngine new];
			AVAudioSourceNode* node = [[AVAudioSourceNode alloc]
			    initWithRenderBlock:^OSStatus(BOOL* silent, const AudioTimeStamp* t, AVAudioFrameCount n, AudioBufferList* l) {
				    for (UInt32 i = 0; i < l->mNumberBuffers; i++)
					    memset(l->mBuffers[i].mData, 0, l->mBuffers[i].mDataByteSize);
				    return noErr;
			    }];
			[engine attachNode:node];
			[engine connect:node to:engine.mainMixerNode format:nil];
			NSError* e = nil;
			if (![engine startAndReturnError:&e])
				printf("no engine: %s\n", e.localizedDescription.UTF8String);
		}
		Ear* mac = listen_to(0);
		const double gaps[] = { 1, 5, 15, 30 };
		const int rounds = silence ? 1 : loose ? 10 : 5;
		for (int r = 0; r < rounds; r++)
		{
			int to = -1;
			const pid_t pid = launch(argv[0], streams, loose, &to);
			Ear* its = nil;
			for (int i = 0; i < 40 && !its; i++)
			{
				run_for(0.25);
				its = listen_to(pid);
			}
			if (!its)
				printf("the app isn't listed\n");
			NSArray* ears = its ? @[ mac, its ] : @[ mac ];
			NSArray<Eye*>* eyes = streams ? look_at(pid) : @[];
			atomic_store(&g_frames, 0);
			run_for(streams ? 3 : 1);
			if (streams)
				printf("      %d captures, %d pictures a second\n", (int)eyes.count, atomic_load(&g_frames) / 3);
			one(to, ears, "first sound");
			if (silence)
				for (int i = 0; i < 4; i++)
				{
					run_for(gaps[i]);
					char what[64];
					snprintf(what, sizeof what, "after %.0f s", gaps[i]);
					one(to, ears, what);
				}
			else if (!loose)
				one(to, ears, "second sound");
			for (Eye* e in eyes)
				[e.stream stopCaptureWithCompletionHandler:^(NSError* x){
				}];
			[its.stream stopCaptureWithCompletionHandler:^(NSError* e){
			}];
			close(to);
			kill(pid, SIGTERM);
			run_for(0.3);
		}
		for (NSTask* t in tasks)
			[t terminate];
		printf("missed by the Mac's capture %d, by the app's %d, of %d\n", g_missed[0], g_missed[1], g_tries);
	}
	return 0;
}
