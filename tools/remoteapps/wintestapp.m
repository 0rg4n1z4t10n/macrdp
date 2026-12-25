// wintestapp: an ordinary Mac app for testing remote app windows.
//
//   wintestapp [--shm FILE] [--log FILE] [--layout FILE] [--windows N] [--still]
//
// Each window has a grey patch that changes every 8 ms, a pad that logs the
// mouse, a text field and buttons that open a sheet, a popover, a menu and an
// open panel. What happens is logged one line each. Commands come on stdin or,
// when it is opened as an app (with no arguments), on /tmp/wintestapp.cmd,
// with the rest in /tmp/wintestapp.{shm,log,json}.

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>

#include <fcntl.h>
#include <stdarg.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "winshm.h"

static winshm* g_shm;
static FILE* g_log;
static NSString* g_layoutPath;
static BOOL g_still;
static FILE* g_commands;

static uint64_t now_ns(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void say(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
static void say(const char* fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	FILE* f = g_log ?: stdout;
	fprintf(f, "%llu ", (unsigned long long)now_ns());
	vfprintf(f, fmt, ap);
	fputc('\n', f);
	fflush(f);
	va_end(ap);
}

@interface Pad : NSView
@property(nonatomic) int number;
@end

@implementation Pad
{
	double _scrolled;
}
- (BOOL)isFlipped
{
	return YES;
}
- (BOOL)acceptsFirstResponder
{
	return YES;
}
- (BOOL)acceptsFirstMouse:(NSEvent*)event
{
	return YES;
}
- (void)drawRect:(NSRect)r
{
	[[NSColor colorWithSRGBRed:0.85 green:0.92 blue:1 alpha:1] setFill];
	NSRectFill(self.bounds);
	[@"pad" drawAtPoint:NSMakePoint(6, 4) withAttributes:nil];
}
- (void)updateTrackingAreas
{
	[super updateTrackingAreas];
	for (NSTrackingArea* a in self.trackingAreas)
		[self removeTrackingArea:a];
	[self addTrackingArea:[[NSTrackingArea alloc]
	                          initWithRect:NSZeroRect
	                               options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited |
	                                       NSTrackingActiveAlways | NSTrackingInVisibleRect
	                                 owner:self
	                              userInfo:nil]];
}
- (void)report:(NSEvent*)e as:(const char*)what
{
	const NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
	say("%s w%d pad %.0f,%.0f clicks %ld flags %lx", what, _number, p.x, p.y,
	    (e.type == NSEventTypeMouseMoved) ? 0L : (long)e.clickCount,
	    (unsigned long)(e.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask));
}
- (void)mouseDown:(NSEvent*)e
{
	[self.window makeFirstResponder:self];
	[self report:e as:"down"];
}
- (void)mouseUp:(NSEvent*)e
{
	[self report:e as:"up"];
}
- (void)mouseDragged:(NSEvent*)e
{
	[self report:e as:"drag"];
}
- (void)mouseExited:(NSEvent*)e
{
	say("exited w%d pad", _number);
}
- (void)mouseMoved:(NSEvent*)e
{
	[self report:e as:"move"];
}
- (void)rightMouseDown:(NSEvent*)e
{
	[self report:e as:"rightdown"];
	[super rightMouseDown:e];
}
- (void)scrollWheel:(NSEvent*)e
{
	_scrolled += e.scrollingDeltaY;
	say("scroll w%d %.1f total %.1f", _number, e.scrollingDeltaY, _scrolled);
}
- (void)magnifyWithEvent:(NSEvent*)e
{
	say("magnify w%d %.3f phase %lu", _number, e.magnification, (unsigned long)e.phase);
}
- (void)rotateWithEvent:(NSEvent*)e
{
	say("rotate w%d %.2f phase %lu", _number, e.rotation, (unsigned long)e.phase);
}
- (void)smartMagnifyWithEvent:(NSEvent*)e
{
	say("smartmagnify w%d", _number);
}
- (void)swipeWithEvent:(NSEvent*)e
{
	say("swipe w%d %.0f,%.0f", _number, e.deltaX, e.deltaY);
}
- (void)quickLookWithEvent:(NSEvent*)e
{
	say("lookup w%d", _number);
}
- (void)keyDown:(NSEvent*)e
{
	say("key w%d %u '%s'", _number, e.keyCode, e.characters.UTF8String ?: "");
}
- (NSMenu*)menuForEvent:(NSEvent*)e
{
	NSMenu* m = [[NSMenu alloc] initWithTitle:@"Context"];
	for (int i = 1; i <= 6; i++)
		[m addItemWithTitle:[NSString stringWithFormat:@"Context %d", i] action:@selector(picked:) keyEquivalent:@""].target = self;
	return m;
}
- (void)picked:(NSMenuItem*)item
{
	say("picked w%d '%s'", _number, item.title.UTF8String);
}
@end

@interface Card : NSView <NSDraggingSource>
@property(nonatomic) int number;
@property(nonatomic) BOOL takes;
@end

@implementation Card
- (void)drawRect:(NSRect)r
{
	[(_takes ? NSColor.systemGrayColor : NSColor.systemOrangeColor) setFill];
	NSRectFill(self.bounds);
}
- (BOOL)acceptsFirstMouse:(NSEvent*)event
{
	return YES;
}
- (void)mouseDown:(NSEvent*)e
{
}
- (void)mouseDragged:(NSEvent*)e
{
	if (_takes)
		return;
	NSDraggingItem* item = [[NSDraggingItem alloc] initWithPasteboardWriter:@"a card"];
	[item setDraggingFrame:self.bounds contents:[NSImage imageNamed:NSImageNameApplicationIcon]];
	say("dragging w%d", _number);
	[self beginDraggingSessionWithItems:@[ item ] event:e source:self];
}
- (NSDragOperation)draggingSession:(NSDraggingSession*)s sourceOperationMaskForDraggingContext:(NSDraggingContext)c
{
	return NSDragOperationCopy;
}
- (void)draggingSession:(NSDraggingSession*)s endedAtPoint:(NSPoint)p operation:(NSDragOperation)o
{
	say("dragged w%d %lu", _number, (unsigned long)o);
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)i
{
	return NSDragOperationCopy;
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)i
{
	say("dropped w%d '%s'", _number, [i.draggingPasteboard stringForType:NSPasteboardTypeString].UTF8String ?: "");
	return YES;
}
@end

// Tells when AppKit takes the pointer to be over it in the active app, as tooltips need.
@interface Over : NSObject
@end
@implementation Over
- (void)mouseEntered:(NSEvent*)e
{
	say("over Press");
}
- (void)mouseExited:(NSEvent*)e
{
	say("off Press");
}
@end
static Over* g_over;

@interface TestWindow : NSWindow <NSWindowDelegate, NSTextFieldDelegate>
@property(nonatomic) int number;
@property(nonatomic) CALayer* patch;
@property(nonatomic) NSView* patchView;
@property(nonatomic) Pad* pad;
@property(nonatomic) NSTextField* field;
@property(nonatomic) NSMutableDictionary<NSString*, NSView*>* named;
@property(nonatomic) int grey;
@end

static NSMutableArray<TestWindow*>* g_windows;

static void write_layout(void);

@implementation TestWindow

- (NSButton*)button:(NSString*)title action:(SEL)action at:(NSRect)r
{
	NSButton* b = [NSButton buttonWithTitle:title target:self action:action];
	b.frame = r;
	b.autoresizingMask = NSViewMinYMargin;
	[self.contentView addSubview:b];
	_named[title] = b;
	return b;
}

- (instancetype)initNumber:(int)number
{
	const NSRect screen = NSScreen.mainScreen.visibleFrame;
	const NSRect r = NSMakeRect(NSMinX(screen) + 30 + 36 * (number - 1), NSMaxY(screen) - 360 - 30 * (number - 1), 460, 300);
	self = [super initWithContentRect:r
	                        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
	                                  NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
	                          backing:NSBackingStoreBuffered
	                            defer:NO];
	_number = number;
	_named = [NSMutableDictionary dictionary];
	self.releasedWhenClosed = NO;
	self.title = [NSString stringWithFormat:@"Test Window %d", number];
	self.minSize = NSMakeSize(300, 240);
	self.delegate = self;
	NSView* c = self.contentView;
	c.wantsLayer = YES;
	const CGFloat top = c.bounds.size.height;

	_patchView = [[NSView alloc] initWithFrame:NSMakeRect(20, top - 80, 60, 60)];
	_patchView.autoresizingMask = NSViewMinYMargin;
	_patchView.wantsLayer = YES;
	_patch = _patchView.layer;
	[c addSubview:_patchView];

	_pad = [[Pad alloc] initWithFrame:NSMakeRect(100, top - 140, 340, 120)];
	_pad.number = number;
	_pad.autoresizingMask = NSViewMinYMargin | NSViewWidthSizable;
	[c addSubview:_pad];
	_named[@"pad"] = _pad;

	_field = [[NSTextField alloc] initWithFrame:NSMakeRect(20, top - 180, 420, 24)];
	_field.autoresizingMask = NSViewMinYMargin | NSViewWidthSizable;
	_field.placeholderString = @"text";
	_field.delegate = self;
	[c addSubview:_field];
	_named[@"field"] = _field;

	NSButton* press = [self button:@"Press" action:@selector(pressed:) at:NSMakeRect(20, top - 220, 90, 28)];
	press.toolTip = @"A tooltip on a button";
	g_over = g_over ?: [Over new];
	[press addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
	                                                    options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp | NSTrackingInVisibleRect
	                                                      owner:g_over
	                                                   userInfo:nil]];
	[self button:@"Sheet" action:@selector(showSheet:) at:NSMakeRect(120, top - 220, 90, 28)];
	[self button:@"Popover" action:@selector(showPopover:) at:NSMakeRect(220, top - 220, 90, 28)];
	[self button:@"Open Panel" action:@selector(showOpen:) at:NSMakeRect(320, top - 220, 110, 28)];
	NSPopUpButton* pop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(20, top - 256, 160, 26) pullsDown:NO];
	pop.autoresizingMask = NSViewMinYMargin;
	[pop addItemsWithTitles:@[ @"Red", @"Green", @"Blue", @"Yellow" ]];
	pop.target = self;
	pop.action = @selector(popped:);
	[c addSubview:pop];
	_named[@"popup"] = pop;
	NSSlider* slider = [NSSlider sliderWithValue:0 minValue:0 maxValue:100 target:self action:@selector(slid:)];
	slider.frame = NSMakeRect(200, top - 256, 100, 24);
	slider.autoresizingMask = NSViewMinYMargin;
	[c addSubview:slider];
	_named[@"slider"] = slider;
	for (int i = 0; i < 2; i++)
	{
		Card* card = [[Card alloc] initWithFrame:NSMakeRect(320 + 60 * i, top - 256, 40, 24)];
		card.number = number;
		card.takes = i == 1;
		card.autoresizingMask = NSViewMinYMargin;
		if (card.takes)
			[card registerForDraggedTypes:@[ NSPasteboardTypeString ]];
		[c addSubview:card];
		_named[i ? @"drop" : @"card"] = card;
	}
	return self;
}

- (void)popped:(NSPopUpButton*)b
{
	say("popup w%d '%s'", _number, b.titleOfSelectedItem.UTF8String);
}
- (void)slid:(NSSlider*)s
{
	say("slider w%d %.0f", _number, s.doubleValue);
}
- (void)pressed:(id)sender
{
	say("pressed w%d", _number);
}
- (void)showSheet:(id)sender
{
	NSAlert* a = [NSAlert new];
	a.messageText = @"A sheet";
	a.informativeText = @"It belongs to its window.";
	[a addButtonWithTitle:@"OK"];
	[a addButtonWithTitle:@"Cancel"];
	say("sheet w%d opening", _number);
	const int n = _number;
	[a beginSheetModalForWindow:self completionHandler:^(NSModalResponse r) {
		say("sheet w%d closed %ld", n, (long)r);
	}];
}
- (void)showPopover:(id)sender
{
	NSPopover* p = [NSPopover new];
	NSViewController* v = [NSViewController new];
	v.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 180, 90)];
	NSTextField* l = [NSTextField labelWithString:@"In a popover"];
	l.frame = NSMakeRect(20, 35, 140, 20);
	[v.view addSubview:l];
	p.contentViewController = v;
	p.behavior = NSPopoverBehaviorTransient;
	NSView* from = _named[@"Popover"];
	say("popover w%d opening", _number);
	[p showRelativeToRect:from.bounds ofView:from preferredEdge:NSRectEdgeMaxY];
}
- (void)showOpen:(id)sender
{
	NSOpenPanel* p = [NSOpenPanel openPanel];
	say("openpanel w%d opening", _number);
	[p beginWithCompletionHandler:^(NSModalResponse r) {
		say("openpanel closed %ld", (long)r);
	}];
}
- (void)controlTextDidChange:(NSNotification*)n
{
	say("text w%d '%s'", _number, _field.stringValue.UTF8String);
}

- (void)tick
{
	winshm_window* w = &g_shm->windows[_number - 1];
	int level = (_grey + 1) % WINSHM_LEVELS;
	if (w->frozen)
	{
		level = (int)w->frozen - 1;
		if (level == _grey)
			return;
	}
	_grey = level;
	const CGFloat grey = (20 + 4 * level) / 255.0;
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	CGColorRef colour = CGColorCreateSRGB(grey, grey, grey, 1);
	_patch.backgroundColor = colour;
	CGColorRelease(colour);
	[CATransaction commit];
	[CATransaction flush];
	w->commitNs[level] = now_ns();
}

- (void)publish
{
	winshm_window* w = &g_shm->windows[_number - 1];
	const NSRect p = [_patchView convertRect:_patchView.bounds toView:nil];
	w->x = (float)NSMidX(p);
	w->y = (float)(self.frame.size.height - NSMidY(p));
	w->width = (float)self.frame.size.width;
	w->height = (float)self.frame.size.height;
	w->windowNumber = (uint32_t)self.windowNumber;
	write_layout();
}

- (void)windowDidResize:(NSNotification*)n
{
	[self publish];
	say("resized w%d %.0fx%.0f", _number, self.frame.size.width, self.frame.size.height);
}
- (void)windowDidMove:(NSNotification*)n
{
	say("moved w%d %.0f,%.0f", _number, self.frame.origin.x,
	    NSScreen.screens[0].frame.size.height - NSMaxY(self.frame));
}
- (void)windowDidBecomeKey:(NSNotification*)n
{
	say("became-key w%d", _number);
}
- (void)windowDidResignKey:(NSNotification*)n
{
	say("resigned-key w%d", _number);
}
- (void)windowDidChangeOcclusionState:(NSNotification*)n
{
	say("occlusion w%d %s", _number, (self.occlusionState & NSWindowOcclusionStateVisible) ? "visible" : "hidden");
}
- (void)windowWillClose:(NSNotification*)n
{
	say("closed w%d", _number);
	g_shm->windows[_number - 1].windowNumber = 0;
}
- (void)windowDidMiniaturize:(NSNotification*)n
{
	say("miniaturized w%d", _number);
}
- (void)windowDidDeminiaturize:(NSNotification*)n
{
	say("deminiaturized w%d", _number);
}
@end

static void write_layout(void)
{
	if (!g_layoutPath)
		return;
	NSMutableDictionary* all = [NSMutableDictionary dictionary];
	for (TestWindow* w in g_windows)
	{
		NSMutableDictionary* d = [NSMutableDictionary dictionary];
		for (NSString* k in w.named)
		{
			NSView* v = w.named[k];
			const NSRect r = [v convertRect:v.bounds toView:nil];
			d[k] = @[ @(NSMinX(r)), @(w.frame.size.height - NSMaxY(r)), @(r.size.width), @(r.size.height) ];
		}
		d[@"number"] = @(w.windowNumber);
		d[@"size"] = @[ @(w.frame.size.width), @(w.frame.size.height) ];
		all[[NSString stringWithFormat:@"%d", w.number]] = d;
	}
	NSData* j = [NSJSONSerialization dataWithJSONObject:all options:NSJSONWritingSortedKeys error:NULL];
	[j writeToFile:g_layoutPath atomically:YES];
}

@interface Delegate : NSObject <NSApplicationDelegate, NSSoundDelegate>
@property(nonatomic) int count;
@end

@implementation Delegate

- (void)newWindow:(id)sender
{
	if (g_windows.count >= WINSHM_WINDOWS)
		return;
	TestWindow* w = [[TestWindow alloc] initNumber:(int)g_windows.count + 1];
	[g_windows addObject:w];
	[w makeKeyAndOrderFront:nil];
	[w publish];
	say("opened w%d number %ld", w.number, (long)w.windowNumber);
}

- (void)hello:(NSMenuItem*)sender
{
	say("menu '%s'", sender.title.UTF8String);
}

- (void)toggle:(NSMenuItem*)sender
{
	sender.state = sender.state == NSControlStateValueOn ? NSControlStateValueOff : NSControlStateValueOn;
	say("menu '%s' %s", sender.title.UTF8String, sender.state == NSControlStateValueOn ? "on" : "off");
}

- (void)applicationDidBecomeActive:(NSNotification*)n
{
	say("active");
}
- (void)applicationDidResignActive:(NSNotification*)n
{
	say("inactive");
}

- (void)applicationDidFinishLaunching:(NSNotification*)n
{
	NSMenu* bar = [NSMenu new];
	NSMenu* (^add)(NSString*) = ^NSMenu*(NSString* title) {
		NSMenuItem* i = [bar addItemWithTitle:title action:nil keyEquivalent:@""];
		NSMenu* m = [[NSMenu alloc] initWithTitle:title];
		i.submenu = m;
		return m;
	};
	NSMenu* app = add(@"WinTestApp");
	[app addItemWithTitle:@"Quit WinTestApp" action:@selector(terminate:) keyEquivalent:@"q"];
	NSMenu* file = add(@"File");
	[file addItemWithTitle:@"New Window" action:@selector(newWindow:) keyEquivalent:@"n"];
	[file addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
	NSMenu* edit = add(@"Edit");
	[edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
	[edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
	[edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
	[edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
	NSMenu* test = add(@"Test");
	[test addItemWithTitle:@"Say Hello" action:@selector(hello:) keyEquivalent:@"H"];
	[test addItemWithTitle:@"Toggle Me" action:@selector(toggle:) keyEquivalent:@"t"];
	[test addItem:NSMenuItem.separatorItem];
	NSMenuItem* more = [test addItemWithTitle:@"More" action:nil keyEquivalent:@""];
	more.submenu = [[NSMenu alloc] initWithTitle:@"More"];
	[more.submenu addItemWithTitle:@"Deep Item" action:@selector(hello:) keyEquivalent:@""];
	NSMenuItem* off = [test addItemWithTitle:@"Not Now" action:nil keyEquivalent:@""];
	off.enabled = NO;
	NSApp.mainMenu = bar;

	for (int i = 0; i < _count; i++)
		[self newWindow:nil];
	if (!g_still)
	{
		NSTimer* t = [NSTimer timerWithTimeInterval:0.008 repeats:YES block:^(NSTimer* timer) {
			for (TestWindow* w in g_windows)
				if (g_shm->windows[w.number - 1].windowNumber)
					[w tick];
		}];
		t.tolerance = 0;
		[NSRunLoop.mainRunLoop addTimer:t forMode:NSRunLoopCommonModes];
	}
	[NSApp activateIgnoringOtherApps:YES];
	say("ready pid %d", getpid());
	[NSThread detachNewThreadWithBlock:^{
		char line[512];
		while (fgets(line, sizeof(line), g_commands ?: stdin))
		{
			line[strcspn(line, "\n")] = 0;
			[self performSelectorOnMainThread:@selector(command:)
			                       withObject:@(line)
			                    waitUntilDone:NO
			                            modes:@[ NSRunLoopCommonModes ]];
		}
	}];
}

- (void)sound:(NSSound*)sound didFinishPlaying:(BOOL)ok
{
	say("sound finished %d", ok);
}

// A command: a word and a window's number, then its arguments.
- (void)command:(NSString*)line
{
	NSArray<NSString*>* a = [line componentsSeparatedByString:@" "];
	NSString* c = a[0];
	const NSUInteger n = a.count > 1 ? (NSUInteger)a[1].integerValue : 1;
	TestWindow* w = n >= 1 && n <= g_windows.count ? g_windows[n - 1] : nil;
	const double x = a.count > 2 ? a[2].doubleValue : 0, y = a.count > 3 ? a[3].doubleValue : 0;
	say("command %s", line.UTF8String);
	g_shm->commandNs = now_ns();
	if ([c isEqualToString:@"new"])
		[self newWindow:nil];
	else if ([c isEqualToString:@"close"])
		[w close];
	else if ([c isEqualToString:@"front"])
		[w makeKeyAndOrderFront:nil];
	else if ([c isEqualToString:@"out"])
		[w orderOut:nil];
	else if ([c isEqualToString:@"mini"])
		[w miniaturize:nil];
	else if ([c isEqualToString:@"unmini"])
		[w deminiaturize:nil];
	else if ([c isEqualToString:@"title"])
		w.title = [[a subarrayWithRange:NSMakeRange(2, a.count - 2)] componentsJoinedByString:@" "];
	else if ([c isEqualToString:@"size"])
	{
		NSRect r = w.frame;
		r.origin.y += r.size.height - y;
		r.size = NSMakeSize(x, y);
		[w setFrame:r display:YES];
	}
	else if ([c isEqualToString:@"move"])
		[w setFrameTopLeftPoint:NSMakePoint(x, NSScreen.screens[0].frame.size.height - y)];
	else if ([c isEqualToString:@"sheet"])
		[w showSheet:nil];
	else if ([c isEqualToString:@"unsheet"])
		[w endSheet:w.attachedSheet returnCode:NSModalResponseCancel];
	else if ([c isEqualToString:@"shift"])
		[w setFrameOrigin:NSMakePoint(w.frame.origin.x + x, w.frame.origin.y - y)];
	else if ([c isEqualToString:@"popover"])
		[w showPopover:nil];
	else if ([c isEqualToString:@"openpanel"])
		[w showOpen:nil];
	else if ([c isEqualToString:@"popup"])
	{
		NSMenu* m = [w.pad menuForEvent:NSApp.currentEvent];
		[m popUpMenuPositioningItem:nil atLocation:NSMakePoint(20, 20) inView:w.pad];
		say("popup-menu closed");
	}
	else if ([c isEqualToString:@"freeze"])
		g_shm->windows[n - 1].frozen = (uint32_t)x + 1;
	else if ([c isEqualToString:@"thaw"])
		g_shm->windows[n - 1].frozen = 0;
	else if ([c isEqualToString:@"state"])
		say("state: active %d, key '%s', main '%s'", NSApp.active, NSApp.keyWindow.title.UTF8String ?: "", NSApp.mainWindow.title.UTF8String ?: "");
	else if ([c isEqualToString:@"sound"])
	{
		static NSSound* sound;
		if (!sound)
		{
			sound = [NSSound soundNamed:@"Glass"];
			sound.delegate = self;
		}
		say("sound told");
		const BOOL ok = [sound play];
		say("sound started %d", ok);
	}
	else if ([c isEqualToString:@"quit"])
		[NSApp terminate:nil];
}
@end

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		const char* shm = "/tmp/wintestapp.shm";
		int count = 1;
		if (argc == 1)
		{
			g_log = fopen("/tmp/wintestapp.log", "w");
			g_layoutPath = @"/tmp/wintestapp.json";
			unlink("/tmp/wintestapp.cmd");
			mkfifo("/tmp/wintestapp.cmd", 0644);
			g_commands = fopen("/tmp/wintestapp.cmd", "r+");
		}
		for (int i = 1; i < argc; i++)
		{
			if (!strcmp(argv[i], "--shm") && i + 1 < argc)
				shm = argv[++i];
			else if (!strcmp(argv[i], "--log") && i + 1 < argc)
				g_log = fopen(argv[++i], "w");
			else if (!strcmp(argv[i], "--layout") && i + 1 < argc)
				g_layoutPath = @(argv[++i]);
			else if (!strcmp(argv[i], "--windows") && i + 1 < argc)
				count = atoi(argv[++i]);
			else if (!strcmp(argv[i], "--still"))
				g_still = YES;
		}
		const int fd = open(shm, O_RDWR | O_CREAT | O_TRUNC, 0644);
		if (fd < 0 || ftruncate(fd, sizeof(winshm)) != 0)
			return 1;
		g_shm = mmap(NULL, sizeof(winshm), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		close(fd);
		if (g_shm == MAP_FAILED)
			return 1;
		g_shm->magic = WINSHM_MAGIC;
		g_shm->pid = (uint32_t)getpid();
		g_windows = [NSMutableArray array];
		[NSApplication sharedApplication];
		[NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
		Delegate* d = [Delegate new];
		d.count = count;
		NSApp.delegate = d;
		[NSApp run];
	}
	return 0;
}
