// macrdp: the latency clock (see latencyclock.h).

#import "latencyclock.h"

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>

#import "encoder.h" // mrdp_now_ns

@interface MRDPClockStripView : NSView
@end

@implementation MRDPClockStripView
- (BOOL)isOpaque
{
	return YES;
}
- (void)drawRect:(NSRect)dirty
{
	const uint32_t ms = (uint32_t)(mrdp_now_ns() / 1000000ull) & ((1u << MRDP_CLOCK_BITS) - 1);
	const CGFloat c = MRDP_CLOCK_CELL_POINTS;
	for (int i = 0; i < MRDP_CLOCK_BITS + 2; i++)
	{
		BOOL white;
		if (i == 0)
			white = YES;
		else if (i == 1)
			white = NO;
		else
			white = (ms >> (MRDP_CLOCK_BITS - 1 - (i - 2))) & 1;
		[(white ? NSColor.whiteColor : NSColor.blackColor) setFill];
		NSRectFill(NSMakeRect(i * c, 0, c, c));
	}
}
@end

@interface MRDPClockView : NSView
@end

@implementation MRDPClockView
- (BOOL)isOpaque
{
	return YES;
}
- (void)drawRect:(NSRect)dirty
{
	[NSColor.blackColor setFill];
	NSRectFill(self.bounds);
	struct timespec ts;
	clock_gettime(CLOCK_REALTIME, &ts);
	struct tm tm;
	localtime_r(&ts.tv_sec, &tm);
	NSString* text = [NSString stringWithFormat:@"%02d:%02d:%02d.%03ld", tm.tm_hour, tm.tm_min,
	                                            tm.tm_sec, ts.tv_nsec / 1000000];
	NSDictionary* big = @{
		NSFontAttributeName : [NSFont monospacedDigitSystemFontOfSize:86 weight:NSFontWeightBold],
		NSForegroundColorAttributeName : NSColor.whiteColor,
	};
	const NSSize size = [text sizeWithAttributes:big];
	[text drawAtPoint:NSMakePoint((self.bounds.size.width - size.width) / 2, 70) withAttributes:big];
	// Which display refresh this is, as a moving square: in a photo, a
	// smeared or doubled square shows the client skipping or repeating pictures.
	const uint64_t frame = mrdp_now_ns() / 16666667ull;
	const CGFloat cell = self.bounds.size.width / 30;
	for (int i = 0; i < 30; i++)
	{
		[((frame % 30) == (uint64_t)i ? NSColor.systemGreenColor : [NSColor colorWithWhite:0.18 alpha:1]) setFill];
		NSRectFill(NSMakeRect(i * cell + 1, 40, cell - 2, 18));
	}
	// Colour detail: one-pixel red and blue lines. A client that keeps full
	// colour (4:4:4) shows them as lines; 4:2:0 blends them into purple.
	const CGFloat px = 1.0 / MAX(self.window.backingScaleFactor, 1.0);
	const NSRect stripes = NSMakeRect(self.bounds.size.width - 90, 170, 80, 40);
	int column = 0;
	for (CGFloat x = stripes.origin.x; x < NSMaxX(stripes); x += px, column++)
	{
		[(column % 2 ? NSColor.blueColor : NSColor.redColor) setFill];
		NSRectFill(NSMakeRect(x, stripes.origin.y, px, stripes.size.height));
	}
	NSString* help = @"Photograph this window and the client's copy of it together: the difference is the latency.";
	NSDictionary* small = @{
		NSFontAttributeName : [NSFont systemFontOfSize:12],
		NSForegroundColorAttributeName : [NSColor colorWithWhite:0.75 alpha:1],
	};
	const NSSize hs = [help sizeWithAttributes:small];
	[help drawAtPoint:NSMakePoint((self.bounds.size.width - hs.width) / 2, 12) withAttributes:small];
}
@end

@interface MRDPClockTicker : NSObject
@property(nonatomic) NSArray<NSView*>* views;
@property(nonatomic) CADisplayLink* link;
@end

@implementation MRDPClockTicker
- (void)tick:(CADisplayLink*)link
{
	for (NSView* v in self.views)
		v.needsDisplay = YES;
}
@end

static NSWindow* g_strip;
static NSWindow* g_clock;
static MRDPClockTicker* g_ticker;

bool mrdp_latency_clock_shown(void)
{
	return g_strip != nil;
}

static NSScreen* screen_for(CGDirectDisplayID display)
{
	for (NSScreen* s in NSScreen.screens)
	{
		NSNumber* n = s.deviceDescription[@"NSScreenNumber"];
		if (n && n.unsignedIntValue == display)
			return s;
	}
	return NSScreen.mainScreen;
}

void mrdp_latency_clock_show(bool show, CGDirectDisplayID display)
{
	if (!show)
	{
		[g_ticker.link invalidate];
		g_ticker = nil;
		[g_strip orderOut:nil];
		[g_clock orderOut:nil];
		g_strip = nil;
		g_clock = nil;
		return;
	}
	if (g_strip)
		return;
	NSScreen* screen = screen_for(display);
	const NSRect f = screen.frame;
	const CGFloat c = MRDP_CLOCK_CELL_POINTS;
	const NSRect stripFrame = NSMakeRect(f.origin.x, NSMaxY(f) - c, c * (MRDP_CLOCK_BITS + 2), c);
	g_strip = [[NSWindow alloc] initWithContentRect:stripFrame
	                                      styleMask:NSWindowStyleMaskBorderless
	                                        backing:NSBackingStoreBuffered
	                                          defer:NO
	                                         screen:screen];
	g_strip.level = NSScreenSaverWindowLevel;
	g_strip.opaque = YES;
	g_strip.ignoresMouseEvents = YES;
	g_strip.releasedWhenClosed = NO;
	g_strip.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
	                             NSWindowCollectionBehaviorStationary |
	                             NSWindowCollectionBehaviorIgnoresCycle;
	MRDPClockStripView* strip = [[MRDPClockStripView alloc] initWithFrame:NSMakeRect(0, 0, stripFrame.size.width, c)];
	g_strip.contentView = strip;
	[g_strip setFrame:stripFrame display:YES];
	[g_strip orderFrontRegardless];

	const NSRect clockFrame = NSMakeRect(NSMidX(f) - 330, NSMidY(f) - 110, 660, 220);
	g_clock = [[NSWindow alloc] initWithContentRect:clockFrame
	                                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
	                                        backing:NSBackingStoreBuffered
	                                          defer:NO
	                                         screen:screen];
	g_clock.title = @"macrdp Latency Clock";
	g_clock.releasedWhenClosed = NO;
	g_clock.level = NSFloatingWindowLevel;
	MRDPClockView* clock = [[MRDPClockView alloc] initWithFrame:NSMakeRect(0, 0, 660, 220)];
	g_clock.contentView = clock;
	[g_clock orderFrontRegardless];

	g_ticker = [MRDPClockTicker new];
	g_ticker.views = @[ strip, clock ];
	g_ticker.link = [strip displayLinkWithTarget:g_ticker selector:@selector(tick:)];
	[g_ticker.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
