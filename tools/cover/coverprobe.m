// Research: does a covered window keep drawing once a 2x2 capture of its
// display includes it (server/windowstream.m, keepDrawing), every time?
//
//   coverprobe ROUNDS [none|filter|config|list|second]
// With 'none' it tries, on a miss, what brings the window back; with another it
// does that 300 and 1000 ms after each keeper has started.

#import <AppKit/AppKit.h>
#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <objc/message.h>

static double now_ms(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6;
}

static BOOL until(double ms, BOOL (^done)(void))
{
	const double end = now_ms() + ms;
	while (!done())
	{
		if (now_ms() > end)
			return NO;
		@autoreleasepool
		{
			NSEvent* e = [NSApp nextEventMatchingMask:NSEventMaskAny
			                                untilDate:[NSDate dateWithTimeIntervalSinceNow:0.002]
			                                   inMode:NSDefaultRunLoopMode
			                                  dequeue:YES];
			if (e)
				[NSApp sendEvent:e];
		}
	}
	return YES;
}

@interface Capture : NSObject <SCStreamOutput, SCStreamDelegate>
@property(atomic) SCStream* stream;
@property(atomic) SCContentFilter* filter;
@property(nonatomic) CGWindowID number;
@property(atomic) double asked, listed, started, first;
@property(atomic) int frames;
@property(atomic) NSString* failed;
@end

@implementation Capture
- (void)stream:(SCStream*)s didOutputSampleBuffer:(CMSampleBufferRef)b ofType:(SCStreamOutputType)t
{
	if (!self.first)
		self.first = now_ms();
	self.frames++;
}
- (void)stream:(SCStream*)s didStopWithError:(NSError*)e
{
	self.failed = e.localizedDescription;
}
- (void)start:(CGWindowID)number keeper:(BOOL)keeper queue:(dispatch_queue_t)q
{
	self.asked = now_ms();
	self.number = number;
	[SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:NO completionHandler:^(SCShareableContent* c, NSError* e) {
		dispatch_async(q, ^{
			self.listed = now_ms();
			SCWindow* w = nil;
			for (SCWindow* x in c.windows)
				if (x.windowID == number)
					w = x;
			if (!w)
			{
				self.failed = e.localizedDescription ?: @"not listed";
				return;
			}
			SCContentFilter* f = keeper ? [[SCContentFilter alloc] initWithDisplay:c.displays.firstObject includingWindows:@[ w ]]
			                            : [[SCContentFilter alloc] initWithDesktopIndependentWindow:w];
			self.filter = f;
			SCStreamConfiguration* o = [SCStreamConfiguration new];
			o.width = keeper ? 2 : 460;
			o.height = keeper ? 2 : 328;
			o.showsCursor = NO;
			o.minimumFrameInterval = CMTimeMake(1, 60);
			self.stream = [[SCStream alloc] initWithFilter:f configuration:o delegate:self];
			[self.stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:q error:NULL];
			SEL quiet = NSSelectorFromString(@"setClientOutputType:");
			if ([self.stream respondsToSelector:quiet])
				((void (*)(id, SEL, long long))objc_msgSend)(self.stream, quiet, 0);
			[self.stream startCaptureWithCompletionHandler:^(NSError* x) {
				self.started = now_ms();
				if (x)
					self.failed = x.localizedDescription;
			}];
		});
	}];
}
- (void)nudge:(NSString*)how queue:(dispatch_queue_t)q
{
	if ([how isEqualToString:@"filter"])
		[self.stream updateContentFilter:self.filter completionHandler:^(NSError* e) {
			if (e)
				printf("  filter: %s\n", e.localizedDescription.UTF8String);
		}];
	else if ([how isEqualToString:@"config"])
	{
		static int size;
		SCStreamConfiguration* o = [SCStreamConfiguration new];
		o.width = o.height = 2 + 2 * (++size % 2);
		o.showsCursor = NO;
		o.minimumFrameInterval = CMTimeMake(1, 60);
		[self.stream updateConfiguration:o completionHandler:^(NSError* e) {
			if (e)
				printf("  config: %s\n", e.localizedDescription.UTF8String);
		}];
	}
	else if ([how isEqualToString:@"list"])
		[SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:NO completionHandler:^(SCShareableContent* c, NSError* e){
		}];
	else if ([how isEqualToString:@"second"])
	{
		Capture* other = [Capture new];
		[other start:self.number keeper:YES queue:q];
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_MSEC), q, ^{
			[other stop];
		});
	}
}
- (void)stop
{
	[self.stream stopCaptureWithCompletionHandler:^(NSError* e){
	                                      }];
	self.stream = nil;
}
- (NSString*)told
{
	double a = self.asked;
	double (^d)(double) = ^(double x) { return x ? x - a : -1; };
	return [NSString stringWithFormat:@"listed %.0f, started %.0f, first picture %.0f ms, %d pictures%@", d(self.listed), d(self.started),
	                                  d(self.first), self.frames, self.failed ? [@", " stringByAppendingString:self.failed] : @""];
}
@end

static NSWindow* window(NSRect r, NSColor* color)
{
	NSWindow* w = [[NSWindow alloc] initWithContentRect:r styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
	w.releasedWhenClosed = NO;
	w.animationBehavior = NSWindowAnimationBehaviorNone;
	w.backgroundColor = color;
	return w;
}

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		setvbuf(stdout, NULL, _IOLBF, 0);
		const int rounds = argc > 1 ? atoi(argv[1]) : 50;
		NSString* how = argc > 2 ? @(argv[2]) : @"none";
		const BOOL load = YES;
		[NSApplication sharedApplication];
		NSApp.activationPolicy = NSApplicationActivationPolicyRegular;
		[NSApp finishLaunching];
		[NSApp activateIgnoringOtherApps:YES];
		dispatch_queue_t q = dispatch_queue_create("probe", DISPATCH_QUEUE_SERIAL);
		NSMutableArray* more = [NSMutableArray array];
		if (load)
			for (int i = 0; i < 4; i++)
			{
				NSWindow* w = window(NSMakeRect(640 + 40 * i, 60 + 40 * i, 300, 200), NSColor.systemTealColor);
				[w orderFront:nil];
				[more addObject:w];
				Capture* c = [Capture new];
				[c start:(CGWindowID)w.windowNumber keeper:NO queue:q];
				[more addObject:c];
			}
		__block int tick = 0;
		__block NSWindow* drawn = nil;
		NSTimer* t = [NSTimer timerWithTimeInterval:0.016 repeats:YES block:^(NSTimer* x) {
			tick++;
			NSColor* c = [NSColor colorWithHue:(tick % 100) / 100.0 saturation:0.5 brightness:1 alpha:1];
			drawn.backgroundColor = c;
			for (id w in more)
				if ([w isKindOfClass:NSWindow.class])
					((NSWindow*)w).backgroundColor = c;
		}];
		[NSRunLoop.mainRunLoop addTimer:t forMode:NSRunLoopCommonModes];
		int never = 0, late = 0, bare = 0;
		double sum = 0, most = 0;
		for (int i = 0; i < rounds; i++)
		{
			@autoreleasepool
			{
				NSWindow* w = window(NSMakeRect(80, 200, 460, 300), NSColor.whiteColor);
				NSWindow* cover = window(NSMakeRect(60, 180, 520, 360), NSColor.darkGrayColor);
				BOOL (^seen)(void) = ^BOOL { return (w.occlusionState & NSWindowOcclusionStateVisible) != 0; };
				[w orderFront:nil];
				drawn = w;
				Capture* own = [Capture new];
				[own start:(CGWindowID)w.windowNumber keeper:NO queue:q];
				until(4000, ^BOOL { return seen() && own.frames > 3; });
				const double wait = (i % 6) * 40;
				[cover orderFront:nil];
				const double covered = now_ms();
				until(wait, ^BOOL { return NO; });
				Capture* keeper = [Capture new];
				[keeper start:(CGWindowID)w.windowNumber keeper:YES queue:q];
				const BOOL hid = until(1000, ^BOOL { return !seen(); });
				const double hidAt = now_ms() - covered;
				if (!hid)
					bare++;
				BOOL ok;
				if ([how isEqualToString:@"none"])
					ok = until(2500, seen);
				else
				{
					until(2000, ^BOOL { return keeper.started > 0; });
					for (int n = 0; n < 2; n++)
					{
						const double at = keeper.started + (n ? 1000 : 300);
						until(at - now_ms(), ^BOOL { return NO; });
						[keeper nudge:how queue:q];
					}
					until(300, ^BOOL { return NO; });
					ok = until(1000, seen);
				}
				const double ms = now_ms() - covered;
				const int before = own.frames;
				until(300, ^BOOL { return NO; });
				const int drew = own.frames - before;
				if (ok && drew > 3)
				{
					sum += ms;
					most = MAX(most, ms);
					if (ms > 2500)
						late++;
				}
				else
				{
					never++;
					printf("round %d: MISSED. keeper %.0f ms after the cover, hidden %d at %.0f ms, seen %d, %d pictures in 300 ms; keeper: %s\n", i, wait,
					       hid, hidAt, seen(), drew, keeper.told.UTF8String);
					BOOL healed = until(1500, seen);
					printf("  with time: %d\n", healed);
					NSArray* cures = @[ @"filter", @"config", @"list", @"second" ];
					for (int n = 0; n < 4 && !healed; n++)
					{
						NSString* cure = cures[(never + n) % 4];
						[keeper nudge:cure queue:q];
						healed = until(1200, seen);
						until(1000, ^BOOL { return NO; });
						printf("  with %s: %d, a second later %d\n", cure.UTF8String, healed, seen());
					}
				}
				[keeper stop];
				[own stop];
				drawn = nil;
				[cover close];
				[w close];
				until(100, ^BOOL { return NO; });
			}
		}
		printf("%d rounds, %s: %d missed, %d late, %d never hidden; back in sight after %.0f ms on average, %.0f at most\n", rounds, how.UTF8String,
		       never, late, bare, sum / MAX(1, rounds - never), most);
	}
	return 0;
}
