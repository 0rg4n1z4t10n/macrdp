// What macOS makes of trackpad gestures that another program posts.
//
//   gestureprobe decode    which event fields AppKit reads (nothing is posted)
//   gestureprobe app       which gestures reach an app's window
//   gestureprobe lookup    Look Up by its shortcut, again and in a force click
//   gestureprobe behind    the same while another app is in front
//   gestureprobe force     what makes a click one that can be pressed harder
//   gestureprobe system    Spaces, Mission Control, App Expose, Show Desktop, apps
//   gestureprobe tap       can a program take a gesture before the Dock does
//   gestureprobe trackpad  does a virtual Magic Trackpad get Apple's driver
//   gestureprobe send magnify|rotate|smart|swipe|sideways|vertical AMOUNT X Y [PID [MS]]
//                          one gesture, as a trackpad's, MS after PID's app came
//                          to the front
//   gestureprobe viewer PID LOG
//                          which Mac gets the swipes made over macrdp Viewer
//                          (LOG: what macrdp's side said, on this same Mac)
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <stdatomic.h>

#include "gestures.h"

static void *sky(const char *name) {
	static void *lib;
	if (!lib) lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
	return lib ? dlsym(lib, name) : NULL;
}

static NSString *const names[] = { @"", @"fields", @"HID", @"both" };
static CGEventSourceRef g_source;
static CGPoint g_at;

static BOOL g_inverted;

static void deliver(CGEventRef e, CGEventTapLocation tap) {
	if (!e) return;
	if (g_inverted) CGEventSetIntegerValueField(e, 136, 1);
	CGEventSetLocation(e, g_at);
	CGEventPost(tap, e);
	CFRelease(e);
}

static void post(uint8_t kind, uint8_t phase, double value, double vx, double vy, int how, CGEventTapLocation tap) {
	mrdp_gesture g = { kind, phase, value, vx, vy };
	deliver(mrdp_gesture_event(g_source, &g, how), tap);
	if (kind >= MRDP_GESTURE_DOCK_SIDEWAYS) deliver(mrdp_gesture_companion(g_source), tap);
}

static NSString *describe(NSEvent *e) {
	NSMutableString *s = [NSMutableString stringWithFormat:@"type %lu", (unsigned long)e.type];
	@try { [s appendFormat:@" phase %lx", (unsigned long)e.phase]; } @catch (id x) {}
	if (e.type == NSEventTypeMagnify) [s appendFormat:@" magnification %.4f", e.magnification];
	if (e.type == NSEventTypeRotate) [s appendFormat:@" rotation %.4f", e.rotation];
	if (e.type == NSEventTypeSwipe) [s appendFormat:@" delta %.2f,%.2f", e.deltaX, e.deltaY];
	if (e.type == NSEventTypePressure)
		[s appendFormat:@" pressure %.3f stage %ld transition %.3f behavior %ld", e.pressure, (long)e.stage,
		                e.stageTransition, (long)e.pressureBehavior];
	return s;
}

static int decode(void) {
	for (int type = 0; type <= 64; type++) {
		CGEventRef e = CGEventCreate(NULL);
		CGEventSetType(e, 29);
		CGEventSetIntegerValueField(e, 110, type);
		CGEventSetIntegerValueField(e, 132, 2);
		NSString *base = describe([NSEvent eventWithCGEvent:e]);
		if (![base hasPrefix:@"type 29"]) printf("HID type %d: %s\n", type, base.UTF8String);
		CFRelease(e);
		if ([base hasPrefix:@"type 29"]) continue;
		for (int f = 100; f < 180; f++) {
			if (f == 110) continue;
			for (int asDouble = 0; asDouble < 2; asDouble++) {
				e = CGEventCreate(NULL);
				CGEventSetType(e, 29);
				CGEventSetIntegerValueField(e, 110, type);
				CGEventSetIntegerValueField(e, 132, 2);
				if (asDouble) CGEventSetDoubleValueField(e, f, 0.25);
				else CGEventSetIntegerValueField(e, f, 4);
				NSString *now = describe([NSEvent eventWithCGEvent:e]);
				if (![now isEqualToString:base])
					printf("  field %d = %s: %s\n", f, asDouble ? "0.25" : "4", now.UTF8String);
				CFRelease(e);
			}
		}
	}
	printf("press behaviours by field 144:");
	for (int b = 0; b < 10; b++) {
		CGEventRef e = CGEventCreate(NULL);
		CGEventSetType(e, 29);
		CGEventSetIntegerValueField(e, 110, 32);
		CGEventSetIntegerValueField(e, 144, b);
		printf(" %d=%ld", b, (long)[NSEvent eventWithCGEvent:e].pressureBehavior);
		CFRelease(e);
	}
	printf("\n");
	CFTypeRef (*copyHID)(CGEventRef) = sky("SLEventCopyIOHIDEvent");
	printf("SLEventSetIOHIDEvent %d, SLEventCopyIOHIDEvent %d\n", sky("SLEventSetIOHIDEvent") != NULL, copyHID != NULL);
	for (int kind = 1; kind <= 18; kind++) {
		for (int how = 1; how <= 2; how++) {
			mrdp_gesture g = { (uint8_t)kind, 2, 0.25, 0, 0 };
			CGEventRef e = mrdp_gesture_event(NULL, &g, how);
			if (!e) continue;
			CFTypeRef h = copyHID ? copyHID(e) : NULL;
			NSString *d = h ? CFBridgingRelease(CFCopyDescription(h)) : @"none";
			d = [[d componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
			NSString *ns = @"no NSEvent";
			@try { ns = describe([NSEvent eventWithCGEvent:e]); } @catch (id x) {}
			printf("kind %d as %s: NSEvent %s; fields 110=%lld 113=%.3f 114=%.3f 123=%lld 124=%.3f 132=%lld; HID %s\n", kind,
			       how == 1 ? "fields" : "HID   ", ns.UTF8String, CGEventGetIntegerValueField(e, 110),
			       CGEventGetDoubleValueField(e, 113), CGEventGetDoubleValueField(e, 114), CGEventGetIntegerValueField(e, 123),
			       CGEventGetDoubleValueField(e, 124), CGEventGetIntegerValueField(e, 132), d.UTF8String);
			if (h) CFRelease(h);
			CFRelease(e);
		}
	}
	return 0;
}

static NSMutableArray<NSString *> *g_seen;

@interface Pad : NSView
@end
@implementation Pad
- (BOOL)acceptsFirstResponder { return YES; }
- (void)see:(NSEvent *)e as:(NSString *)name {
	@synchronized(g_seen) { [g_seen addObject:[NSString stringWithFormat:@"%@(%@)", name, describe(e)]]; }
}
- (void)magnifyWithEvent:(NSEvent *)e { [self see:e as:@"magnify"]; }
- (void)rotateWithEvent:(NSEvent *)e { [self see:e as:@"rotate"]; }
- (void)smartMagnifyWithEvent:(NSEvent *)e { [self see:e as:@"smartMagnify"]; }
- (void)swipeWithEvent:(NSEvent *)e { [self see:e as:@"swipe"]; }
- (void)quickLookWithEvent:(NSEvent *)e { [self see:e as:@"quickLook"]; }
- (void)pressureChangeWithEvent:(NSEvent *)e { [self see:e as:@"pressure"]; }
- (void)immediate:(NSGestureRecognizer *)r {
	if (r.state == NSGestureRecognizerStateBegan || r.state == NSGestureRecognizerStateEnded)
		@synchronized(g_seen) { [g_seen addObject:[NSString stringWithFormat:@"immediateAction(state %ld)", (long)r.state]]; }
}
- (void)beginGestureWithEvent:(NSEvent *)e { [self see:e as:@"begin"]; }
- (void)endGestureWithEvent:(NSEvent *)e { [self see:e as:@"end"]; }
@end

static NSWindow *window(void) {
	[NSApplication sharedApplication];
	NSApp.activationPolicy = NSApplicationActivationPolicyRegular;
	NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(200, 200, 600, 400)
	                                          styleMask:NSWindowStyleMaskTitled
	                                            backing:NSBackingStoreBuffered
	                                              defer:NO];
	w.title = @"gestureprobe";
	w.contentView = [[Pad alloc] initWithFrame:NSMakeRect(0, 0, 600, 400)];
	NSGestureRecognizer *r = [[NSClassFromString(@"NSImmediateActionGestureRecognizer") alloc] initWithTarget:w.contentView action:@selector(immediate:)];
	if (r) [w.contentView addGestureRecognizer:r];
	[w makeKeyAndOrderFront:nil];
	[w makeFirstResponder:w.contentView];
	[NSApp activateIgnoringOtherApps:YES];
	static NSWindow *kept;
	kept = w;
	const NSRect f = w.frame;
	g_at = CGPointMake(NSMidX(f), NSMaxY(NSScreen.screens[0].frame) - NSMidY(f));
	CGWarpMouseCursorPosition(g_at);
	return w;
}

static void run(NSString *path, NSArray *args);

static void take(const char *label) {
	usleep(400000);
	@synchronized(g_seen) {
		printf("%-34s %s\n", label, g_seen.count ? [g_seen componentsJoinedByString:@" "].UTF8String : "NOTHING");
		[g_seen removeAllObjects];
	}
	fflush(stdout);
}

static void app(void) {
	for (int tap = 0; tap < 2; tap++) {
		for (int how = 1; how <= 3; how++) {
			const char *(^label)(const char *) = ^(const char *what) {
				return [NSString stringWithFormat:@"%s, %@, %s tap:", what, names[how], tap ? "session" : "HID"].UTF8String;
			};
			for (uint8_t kind = MRDP_GESTURE_MAGNIFY; kind <= MRDP_GESTURE_ROTATE; kind++) {
				post(kind, 1, 0, 0, 0, how, tap);
				usleep(20000);
				post(kind, 2, kind == 1 ? 0.1 : 5, 0, 0, how, tap);
				usleep(20000);
				post(kind, 3, 0, 0, 0, how, tap);
				take(label(kind == 1 ? "magnify" : "rotate"));
			}
			post(MRDP_GESTURE_SMART_MAGNIFY, 0, 0, 0, 0, how, tap);
			take(label("smart magnify"));
			for (int d = 0; d < 4; d++) {
				post(MRDP_GESTURE_PAGE_SWIPE, 0, 0, d == 0 ? 1 : d == 1 ? -1 : 0, d == 2 ? 1 : d == 3 ? -1 : 0, how, tap);
				take(label(d == 0 ? "page left" : d == 1 ? "page right" : d == 2 ? "page up" : "page down"));
			}
			post(MRDP_GESTURE_PRESSURE, 1, 0.5, 1, 1, how, tap);
			usleep(20000);
			post(MRDP_GESTURE_PRESSURE, 2, 0.8, 2, 1, how, tap);
			usleep(20000);
			post(MRDP_GESTURE_PRESSURE, 3, 0, 0, 1, how, tap);
			take(label("pressure"));
		}
	}
}

// What the window server tells an app that is now in use, told to this one alone.
static void believe(int window) {
	OSStatus (*psnOf)(pid_t, ProcessSerialNumber *) = dlsym(RTLD_DEFAULT, "GetProcessForPID");
	CGError (*postRecord)(ProcessSerialNumber *, uint8_t *) = sky("SLPSPostEventRecordTo");
	ProcessSerialNumber psn = { 0 };
	if (!psnOf || !postRecord || psnOf(getpid(), &psn) != noErr) return;
	uint8_t r[0xf8] = { 0 };
	r[0x04] = 0xf8;
	r[0x08] = 0x0d;
	r[0x8a] = 1;
	memcpy(r + 0x3c, &window, 4);
	postRecord(&psn, r);
	usleep(300000);
	printf("told it is active: active %d, in front %s\n", NSApp.active, NSWorkspace.sharedWorkspace.frontmostApplication.localizedName.UTF8String);
}

static void behind(int window) {
	run(@"/usr/bin/open", @[ @"-a", @"Calculator" ]);
	sleep(4);
	printf("in front: %s, this app active: %d\n", NSWorkspace.sharedWorkspace.frontmostApplication.localizedName.UTF8String, NSApp.active);
	enum { MOVE = 1, F51 = 2, F91 = 4, INSIDE = 8, PID = 16, SKYLIGHT = 32, ACTIVE = 64 };
	const struct { const char *name; int how; } ways[] = {
		{ "as it is", 0 }, { "after a move there", MOVE }, { "51", F51 }, { "91 and 92", F91 }, { "51, 91, 92", F51 | F91 },
		{ "51, place in the window", F51 | INSIDE }, { "51, 91, 92, place", F51 | F91 | INSIDE },
		{ "to the process", PID }, { "to the process: 51", PID | F51 }, { "to the process: 51, 91, 92, place", PID | F51 | F91 | INSIDE },
		{ "SkyLight, process", SKYLIGHT }, { "SkyLight, process: 51", SKYLIGHT | F51 },
		{ "SkyLight, process: all", SKYLIGHT | F51 | F91 | INSIDE },
		{ "active, as it is", ACTIVE }, { "active, to the process", PID },
		{ "active, to the process: all", PID | F51 | F91 | INSIDE },
		{ "active, SkyLight, process", SKYLIGHT }, { "active, SkyLight, process: all", SKYLIGHT | F51 | F91 | INSIDE },
	};
	void (*setInside)(CGEventRef, CGPoint) = dlsym(RTLD_DEFAULT, "CGEventSetWindowLocation");
	void (*skyPost)(pid_t, CGEventRef) = sky("SLEventPostToPid");
	printf("CGEventSetWindowLocation %d, SLEventPostToPid %d\n", setInside != NULL, skyPost != NULL);
	for (size_t way = 0; way < sizeof ways / sizeof *ways; way++) {
		const int how = ways[way].how;
		if (how & ACTIVE) believe(window);
		if (how & MOVE) {
			deliver(CGEventCreateMouseEvent(g_source, kCGEventMouseMoved, g_at, kCGMouseButtonLeft), kCGHIDEventTap);
			usleep(200000);
		}
		for (uint8_t kind = MRDP_GESTURE_MAGNIFY; kind <= MRDP_GESTURE_PAGE_SWIPE; kind++) {
			for (int i = 0; i < (kind <= MRDP_GESTURE_ROTATE ? 3 : 1); i++) {
				mrdp_gesture g = { kind, kind <= MRDP_GESTURE_ROTATE ? (uint8_t)(i + 1) : 0, i == 1 ? 0.1 : 0, kind == MRDP_GESTURE_PAGE_SWIPE, 0 };
				CGEventRef e = mrdp_gesture_event(g_source, &g, 3);
				CGEventSetLocation(e, g_at);
				if (how & (PID | SKYLIGHT)) CGEventSetIntegerValueField(e, 40, getpid());
				if (how & F51) CGEventSetIntegerValueField(e, 51, window);
				if (how & F91) {
					CGEventSetIntegerValueField(e, 91, window);
					CGEventSetIntegerValueField(e, 92, window);
				}
				if ((how & INSIDE) && setInside) setInside(e, CGPointMake(300, 214));
				if (how & SKYLIGHT) {
					if (skyPost) skyPost(getpid(), e);
				} else if (how & PID) CGEventPostToPid(getpid(), e);
				else CGEventPost(kCGHIDEventTap, e);
				CFRelease(e);
				usleep(10000);
			}
		}
		take([NSString stringWithFormat:@"%s:", ways[way].name].UTF8String);
	}
}

// ---- Force clicks ----

static int g_forceField = -1;
static int64_t g_forceValue;

static void find_force(void) {
	for (int f = 0; f < 256; f++) {
		if (f == 55 || f == 58) continue;
		for (int k = 0; k < 3; k++) {
			const int64_t v = k == 0 ? 1 : k == 1 ? 1ll << 34 : -1;
			CGEventRef e = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, CGPointZero, kCGMouseButtonLeft);
			const NSUInteger base = [NSEvent eventWithCGEvent:e].associatedEventsMask;
			CGEventSetIntegerValueField(e, f, v);
			NSEvent *n = [NSEvent eventWithCGEvent:e];
			if (n.type == NSEventTypeLeftMouseDown && n.associatedEventsMask != base) {
				printf("field %d = %lld: associated events %lx, not %lx\n", f, v, (unsigned long)n.associatedEventsMask, (unsigned long)base);
				if (g_forceField < 0 && (n.associatedEventsMask & NSEventMaskPressure)) {
					g_forceField = f;
					g_forceValue = v;
				}
			}
			CFRelease(e);
		}
	}
	printf("the field for it: %d = %lld\n", g_forceField, g_forceValue);
}

static void force(int with) {
	CGEventRef e = CGEventCreateMouseEvent(g_source, kCGEventLeftMouseDown, g_at, kCGMouseButtonLeft);
	CGEventSetIntegerValueField(e, kCGMouseEventClickState, 1);
	if (with) CGEventSetIntegerValueField(e, g_forceField, g_forceValue);
	deliver(e, kCGHIDEventTap);
	post(MRDP_GESTURE_PRESSURE, 1, 0.3, 1, 0.1, 1, kCGHIDEventTap);
	for (int stage = 1; stage <= 2; stage++)
		for (int i = 1; i <= 12; i++) {
			usleep(16000);
			post(MRDP_GESTURE_PRESSURE, 2, i / 12.0, stage, stage == 1 ? i / 12.0 : 0, 1, kCGHIDEventTap);
		}
	usleep(300000);
	post(MRDP_GESTURE_PRESSURE, 3, 0, 0, 0, 1, kCGHIDEventTap);
	deliver(CGEventCreateMouseEvent(g_source, kCGEventLeftMouseUp, g_at, kCGMouseButtonLeft), kCGHIDEventTap);
}

static void force_clicks(void) {
	for (int with = 0; with < (g_forceField < 0 ? 1 : 2); with++) {
		force(with);
		take(with ? "force click, with the field:" : "force click, without:");
	}
}

// ---- Look Up ----

static NSTextView *g_text;

static NSString *extra_windows(void) {
	NSMutableArray *a = [NSMutableArray array];
	for (NSDictionary *w in (NSArray *)CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID)))
		if ([w[(id)kCGWindowOwnerPID] intValue] == getpid() && ![w[(id)kCGWindowName] isEqual:@"gestureprobe"])
			[a addObject:[NSString stringWithFormat:@"%@x%@", w[(id)kCGWindowBounds][@"Width"], w[(id)kCGWindowBounds][@"Height"]]];
	return a.count ? [a componentsJoinedByString:@" "] : nil;
}

static void click_at(CGPoint p, void (^held)(void)) {
	const CGPoint was = g_at;
	g_at = p;
	deliver(CGEventCreateMouseEvent(g_source, kCGEventMouseMoved, p, kCGMouseButtonLeft), kCGHIDEventTap);
	usleep(50000);
	for (int down = 1; down >= 0; down--) {
		CGEventRef e = CGEventCreateMouseEvent(g_source, down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp, p, kCGMouseButtonLeft);
		CGEventSetIntegerValueField(e, kCGMouseEventClickState, 1);
		deliver(e, kCGHIDEventTap);
		if (down && held) held();
		usleep(30000);
	}
	g_at = was;
}

static void press_keys(CGKeyCode code, CGEventFlags flags) {
	for (int down = 1; down >= 0; down--) {
		CGEventRef e = CGEventCreateKeyboardEvent(g_source, code, down);
		CGEventSetFlags(e, flags);
		CGEventPost(kCGHIDEventTap, e);
		CFRelease(e);
		usleep(10000);
	}
}

static void look_up(void) {
	const CGPoint middle = g_at;
	const char *names2[] = { "first", "again, another word", "same word", "after a click there", "in a force click", "again" };
	const int lines[] = { -4, -2, -2, 0, 2, 4 };
	for (int i = 0; i < 6; i++) {
		g_at = CGPointMake(middle.x - 200, middle.y + lines[i] * 20);
		deliver(CGEventCreateMouseEvent(g_source, kCGEventMouseMoved, g_at, kCGMouseButtonLeft), kCGHIDEventTap);
		usleep(500000);
		if (i == 3) click_at(g_at, nil);
		if (i == 4)
			click_at(g_at, ^{
				for (int k = 0; k <= 12; k++) {
					usleep(16000);
					post(MRDP_GESTURE_PRESSURE, k ? 2 : 1, k / 12.0, k > 6 ? 2 : 1, 0, 1, kCGHIDEventTap);
				}
				post(MRDP_GESTURE_PRESSURE, 3, 0, 0, 0, 1, kCGHIDEventTap);
			});
		press_keys(2, kCGEventFlagMaskControl | kCGEventFlagMaskCommand);
		int ms = 0;
		NSString *w = nil;
		for (; ms < 5000 && !(w = extra_windows()); ms += 100) usleep(100000);
		printf("look up, %s: %s after %d ms\n", names2[i], (w ?: @"NOTHING").UTF8String, ms);
		usleep(1000000);
		press_keys(53, 0);
		usleep(1000000);
		const bool escaped = !extra_windows();
		if (!escaped) click_at(CGPointMake(middle.x + 250, middle.y + 170), nil);
		usleep(1000000);
		printf("  closed by Escape %d, now %s\n", escaped, (extra_windows() ?: @"closed").UTF8String);
	}
	run(@"/bin/sh", @[ @"-c", @"pgrep -fl -i lookup; ls -t ~/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports | head -12" ]);
}

// ---- The Dock ----

static int (*mainConnection)(void);

static uint64_t active_space(void) {
	uint64_t (*get)(int) = sky("SLSGetActiveSpace");
	return get && mainConnection ? get(mainConnection()) : 0;
}

static NSArray<NSNumber *> *spaces(void) {
	CFArrayRef (*copy)(int) = sky("SLSCopyManagedDisplaySpaces");
	NSMutableArray *out = [NSMutableArray array];
	if (!copy) return out;
	for (NSDictionary *d in (NSArray *)CFBridgingRelease(copy(mainConnection())))
		for (NSDictionary *s in d[@"Spaces"]) [out addObject:s[@"id64"] ?: s[@"ManagedSpaceID"] ?: @0];
	return out;
}

static id ax(AXUIElementRef e, NSString *name) {
	CFTypeRef v = NULL;
	return AXUIElementCopyAttributeValue(e, (__bridge CFStringRef)name, &v) == kAXErrorSuccess ? CFBridgingRelease(v) : nil;
}

static AXUIElementRef dock(void) {
	NSRunningApplication *d = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.dock"].firstObject;
	return AXUIElementCreateApplication(d.processIdentifier);
}

static id find(id e, NSString *identifier, int depth) {
	if ([ax((__bridge AXUIElementRef)e, @"AXIdentifier") isEqual:identifier]) return e;
	if (depth == 0) return nil;
	for (id c in ax((__bridge AXUIElementRef)e, @"AXChildren")) {
		id f = find(c, identifier, depth - 1);
		if (f) return f;
	}
	return nil;
}

static NSString *state(void) {
	NSMutableString *s = [NSMutableString stringWithFormat:@"space %llu;", active_space()];
	id d = CFBridgingRelease(dock());
	[s appendString:@" dock"];
	for (id c in ax((__bridge AXUIElementRef)d, @"AXChildren")) {
		id i = ax((__bridge AXUIElementRef)c, @"AXIdentifier");
		if (!i) i = ax((__bridge AXUIElementRef)c, @"AXRole");
		[s appendFormat:@" %@", i];
		for (id k in ax((__bridge AXUIElementRef)c, @"AXChildren")) {
			id j = ax((__bridge AXUIElementRef)k, @"AXIdentifier");
			if (j) [s appendFormat:@"/%@", j];
		}
	}
	[s appendString:@"; dock windows"];
	for (NSDictionary *w in (NSArray *)CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID))) {
		if ([w[(id)kCGWindowOwnerName] isEqual:@"Dock"])
			[s appendFormat:@" %@:%@", w[(id)kCGWindowLayer], w[(id)kCGWindowName] ?: @""];
		if ([w[(id)kCGWindowName] isEqual:@"gestureprobe"]) {
			NSDictionary *b = w[(id)kCGWindowBounds];
			[s appendFormat:@" (our window at %@,%@)", b[@"X"], b[@"Y"]];
		}
	}
	[s appendFormat:@"; front %@", NSWorkspace.sharedWorkspace.frontmostApplication.localizedName];
	return s;
}

static void key(CGKeyCode code, CGEventFlags flags) {
	for (int down = 1; down >= 0; down--) {
		CGEventRef e = CGEventCreateKeyboardEvent(g_source, code, down);
		CGEventSetFlags(e, flags);
		CGEventPost(kCGHIDEventTap, e);
		CFRelease(e);
		usleep(20000);
	}
}

static void run(NSString *path, NSArray *args) {
	NSTask *t = [NSTask new];
	t.executableURL = [NSURL fileURLWithPath:path];
	t.arguments = args;
	[t launchAndReturnError:nil];
	[t waitUntilExit];
}

static void mission(NSString *what) {
	run(@"/System/Applications/Mission Control.app/Contents/MacOS/Mission Control", what ? @[ what ] : @[]);
}

static void swipe(uint8_t kind, double to, double velocity, int how, CGEventTapLocation tap) {
	const BOOL up = kind == MRDP_GESTURE_DOCK_VERTICAL;
	const int steps = 20;
	post(kind, 1, to / steps, 0, 0, how, tap);
	for (int i = 2; i <= steps; i++) {
		usleep(8000);
		post(kind, 2, to * i / steps, 0, 0, how, tap);
	}
	usleep(8000);
	post(kind, 3, to, up ? 0 : velocity, up ? velocity : 0, how, tap);
}

// A window in full screen has a space of its own, after the desktops.
static void own_space(BOOL on) {
	dispatch_sync(dispatch_get_main_queue(), ^{
		NSWindow *w = NSApp.windows.firstObject;
		w.styleMask |= NSWindowStyleMaskResizable;
		w.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
		[w toggleFullScreen:nil];
	});
	sleep(3);
	printf("in full screen %d: spaces %s, now %llu\n", on, [spaces() componentsJoinedByString:@" "].UTF8String, active_space());
}

static void sideways(void) {
	const int first = [spaces().firstObject unsignedLongLongValue] == active_space() ? 1 : -1;
	for (int how = 1; how <= 4; how++) {
		// Set, as far as is known, in a trackpad's own while scrolling is natural.
		g_inverted = how == 4;
		for (int i = 0; i < (g_inverted ? 4 : 2); i++) {
			const int sign = i % 2 ? -first : first;
			const uint64_t before = active_space();
			swipe(MRDP_GESTURE_DOCK_SIDEWAYS, sign * 0.6, sign * 2, MIN(how, 3), kCGHIDEventTap);
			usleep(1500000);
			printf("sideways %+d as %s%s: space %llu to %llu\n", sign, names[MIN(how, 3)].UTF8String, g_inverted ? ", inverted" : "",
			       before, active_space());
		}
	}
	g_inverted = NO;
}

static void system_gestures(void) {
	printf("at rest: %s\nspaces %s\n", state().UTF8String, [spaces() componentsJoinedByString:@" "].UTF8String);
	mission(nil);
	usleep(1500000);
	printf("Mission Control itself: %s\n", state().UTF8String);
	for (int i = 0; i < 2; i++) {
		id d = CFBridgingRelease(dock());
		id add = find(d, @"mc.spaces.add", 6);
		printf("add a space: %d\n", add ? AXUIElementPerformAction((__bridge AXUIElementRef)add, kAXPressAction) : -1);
		usleep(1000000);
	}
	key(53, 0);
	usleep(1200000);
	printf("spaces %s, now %llu\n", [spaces() componentsJoinedByString:@" "].UTF8String, active_space());
	if (spaces().count < 2) {
		own_space(YES);
		sideways();
		own_space(NO);
	}
	mission(@"2");
	usleep(1500000);
	printf("App Expose itself: %s\n", state().UTF8String);
	mission(@"2");
	usleep(1200000);
	mission(@"1");
	usleep(1500000);
	printf("Show Desktop itself: %s\n", state().UTF8String);
	mission(@"1");
	usleep(1200000);
	if (spaces().count > 1) sideways();
	for (int how = 1; how <= 3; how++) {
		for (int sign = 1; sign >= -1; sign -= 2) {
			swipe(MRDP_GESTURE_DOCK_VERTICAL, sign * 0.6, sign * 2, how, kCGHIDEventTap);
			usleep(1500000);
			printf("vertical %+d as %s: %s\n", sign, names[how].UTF8String, state().UTF8String);
			key(53, 0);
			usleep(1200000);
		}
	}
	for (int how = 1; how <= 3; how++) {
		for (int sign = 1; sign >= -1; sign -= 2) {
			swipe(MRDP_GESTURE_DOCK_PINCH, sign * 0.6, sign * 2, how, kCGHIDEventTap);
			usleep(1500000);
			printf("pinch %+d as %s: %s\n", sign, names[how].UTF8String, state().UTF8String);
			swipe(MRDP_GESTURE_DOCK_PINCH, -sign * 0.6, -sign * 2, how, kCGHIDEventTap);
			usleep(1500000);
			printf("  and back: %s\n", state().UTF8String);
			key(53, 0);
			usleep(1000000);
			[NSApp performSelectorOnMainThread:@selector(activateIgnoringOtherApps:) withObject:@YES waitUntilDone:YES];
		}
	}
}

// ---- Taking them ----

static atomic_int g_taken;
static BOOL g_swallow;

static CGEventRef tapped(CGEventTapProxy p, CGEventType type, CGEventRef e, void *c) {
	if (type != 29 && type != 30 && type != 31) return e;
	if (atomic_fetch_add(&g_taken, 1) < 1) {
		CFTypeRef (*copyHID)(CGEventRef) = sky("SLEventCopyIOHIDEvent");
		CFTypeRef h = copyHID ? copyHID(e) : NULL;
		NSString *d = h ? CFBridgingRelease(CFCopyDescription(h)) : @"none";
		d = [[d componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
		printf("  tap sees type %u: 110=%lld 123=%lld 124=%.3f 129=%.3f 132=%lld HID %s\n", type, CGEventGetIntegerValueField(e, 110),
		       CGEventGetIntegerValueField(e, 123), CGEventGetDoubleValueField(e, 124), CGEventGetDoubleValueField(e, 129),
		       CGEventGetIntegerValueField(e, 132), d.UTF8String);
		if (h) CFRelease(h);
	}
	return g_swallow ? NULL : e;
}

static void taps(void) {
	if (spaces().count < 2) own_space(YES);
	const CGEventTapLocation places[] = { kCGHIDEventTap, kCGSessionEventTap, kCGAnnotatedSessionEventTap };
	for (int i = 0; i < 3; i++) {
		CFMachPortRef port = CGEventTapCreate(places[i], kCGHeadInsertEventTap, kCGEventTapOptionDefault,
		                                      (1ull << 29) | (1ull << 30) | (1ull << 31), tapped, NULL);
		printf("tap at place %d: %s\n", i, port ? "made" : "refused");
		if (!port) continue;
		CFRunLoopSourceRef s = CFMachPortCreateRunLoopSource(NULL, port, 0);
		CFRunLoopAddSource(CFRunLoopGetMain(), s, kCFRunLoopCommonModes);
		for (int swallow = 0; swallow < 2; swallow++) {
			g_swallow = swallow;
			atomic_store(&g_taken, 0);
			const uint64_t before = active_space();
			const int first = [spaces() indexOfObject:@(before)] == 0 ? 1 : -1;
			swipe(MRDP_GESTURE_DOCK_SIDEWAYS, first * 0.6, first * 2, 3, kCGHIDEventTap);
			usleep(1500000);
			printf("  swallow %d: %d events, space %llu to %llu\n", swallow, atomic_load(&g_taken), before, active_space());
		}
		CGEventTapEnable(port, false);
		CFRunLoopRemoveSource(CFRunLoopGetMain(), s, kCFRunLoopCommonModes);
		CFRelease(s);
		CFRelease(port);
	}
}

// ---- A virtual trackpad ----

static int trackpad(void) {
	void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
	CFTypeRef (*create)(CFAllocatorRef, CFDictionaryRef, IOOptionBits) = dlsym(iokit, "IOHIDUserDeviceCreateWithProperties");
	void (*queue)(CFTypeRef, dispatch_queue_t) = dlsym(iokit, "IOHIDUserDeviceSetDispatchQueue");
	void (*activate)(CFTypeRef) = dlsym(iokit, "IOHIDUserDeviceActivate");
	typedef IOReturn (^get_block)(int type, uint32_t id, uint8_t *report, CFIndex *length);
	typedef IOReturn (^set_block)(int type, uint32_t id, const uint8_t *report, CFIndex length);
	void (*onGet)(CFTypeRef, get_block) = dlsym(iokit, "IOHIDUserDeviceRegisterGetReportBlock");
	void (*onSet)(CFTypeRef, set_block) = dlsym(iokit, "IOHIDUserDeviceRegisterSetReportBlock");
	static const uint8_t descriptor[] = {
		0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x85, 0x02, 0x05, 0x09, 0x19, 0x01, 0x29, 0x02, 0x15, 0x00, 0x25, 0x01, 0x95, 0x02,
		0x75, 0x01, 0x81, 0x02, 0x95, 0x01, 0x75, 0x06, 0x81, 0x03, 0x05, 0x01, 0x09, 0x01, 0xA1, 0x00, 0x16, 0x01, 0xF8, 0x26,
		0xFF, 0x07, 0x09, 0x30, 0x09, 0x31, 0x75, 0x10, 0x95, 0x02, 0x81, 0x06, 0xC0, 0xC0, 0x06, 0x00, 0xFF, 0x09, 0x0C, 0xA1,
		0x01, 0x15, 0x00, 0x26, 0xFF, 0x00, 0x85, 0x44, 0x75, 0x08, 0x96, 0x6B, 0x05, 0x09, 0x0C, 0x81, 0x00, 0x85, 0x01, 0x95,
		0x01, 0x09, 0x0C, 0xB1, 0x02, 0xC0
	};
	const int products[] = { 0x0265, 0x0324 };
	for (int i = 0; i < 2; i++) {
		NSDictionary *props = @{
			@"ReportDescriptor" : [NSData dataWithBytes:descriptor length:sizeof descriptor],
			@"VendorID" : @0x05AC,
			@"ProductID" : @(products[i]),
			@"Transport" : @"USB",
			@"Manufacturer" : @"Apple Inc.",
			@"Product" : @"Magic Trackpad",
			@"PrimaryUsagePage" : @1,
			@"PrimaryUsage" : @2,
		};
		CFTypeRef d = create ? create(NULL, (__bridge CFDictionaryRef)props, 0) : NULL;
		printf("virtual trackpad %04x as user %d: %s\n", products[i], getuid(), d ? "made" : "refused");
		if (!d) continue;
		if (onGet) onGet(d, ^IOReturn(int type, uint32_t id, uint8_t *r, CFIndex *n) {
			printf("  asked for report %u of kind %d, up to %ld bytes\n", id, type, (long)*n);
			return kIOReturnUnsupported;
		});
		if (onSet) onSet(d, ^IOReturn(int type, uint32_t id, const uint8_t *r, CFIndex n) {
			printf("  was sent report %u of kind %d, %ld bytes, first %02x %02x\n", id, type, (long)n, n > 0 ? r[0] : 0, n > 1 ? r[1] : 0);
			return kIOReturnSuccess;
		});
		if (queue && activate) {
			queue(d, dispatch_queue_create("trackpad", NULL));
			activate(d);
		}
		sleep(3);
		run(@"/bin/sh", @[ @"-c", @"ioreg -w0 -r -c AppleUserHIDDevice -c IOHIDUserDevice | grep -E '\\+-o' | cut -c1-140" ]);
		run(@"/bin/sh", @[ @"-c", @"ioreg -w0 -r -n 'Magic Trackpad' | grep -E '\\+-o' | cut -c1-140" ]);
		void *mt = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY);
		CFArrayRef (*list)(void) = mt ? dlsym(mt, "MTDeviceCreateList") : NULL;
		NSArray *all = list ? CFBridgingRelease(list()) : nil;
		printf("  multitouch devices macOS has now: %lu\n", (unsigned long)all.count);
		fflush(stdout);
		CFRelease(d);
	}
	return 0;
}

static id button(id e, NSString *title, int depth) {
	AXUIElementRef el = (__bridge AXUIElementRef)e;
	if ([ax(el, @"AXRole") isEqual:@"AXButton"] && ([ax(el, @"AXTitle") isEqual:title] || [ax(el, @"AXDescription") isEqual:title])) return e;
	if (depth == 0) return nil;
	for (id c in ax(el, @"AXChildren")) {
		id f = button(c, title, depth - 1);
		if (f) return f;
	}
	return nil;
}

static void print_tree(id e, int depth) {
	AXUIElementRef el = (__bridge AXUIElementRef)e;
	printf("  %*s%s\n", depth, "", [NSString stringWithFormat:@"%@ title %@ description %@", ax(el, @"AXRole"), ax(el, @"AXTitle"), ax(el, @"AXDescription")].UTF8String);
	if (depth < 12 && ![ax(el, @"AXRole") isEqual:@"AXMenuBar"])
		for (id c in ax(el, @"AXChildren")) print_tree(c, depth + 1);
}

static NSUInteger said(NSString *path, NSString *what) {
	NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
	return [s componentsSeparatedByString:what].count - 1;
}

// Gestures go to the app in front; this one is, if not for long.
static void to_front(pid_t pid, int ms) {
	OSStatus (*front)(ProcessSerialNumber *) = dlsym(RTLD_DEFAULT, "GetFrontProcess");
	OSStatus (*pidOf)(const ProcessSerialNumber *, pid_t *) = dlsym(RTLD_DEFAULT, "GetProcessPID");
	id app = CFBridgingRelease(AXUIElementCreateApplication(pid));
	const AXError set = AXUIElementSetAttributeValue((__bridge AXUIElementRef)app, kAXFrontmostAttribute, kCFBooleanTrue);
	ProcessSerialNumber psn;
	pid_t now = 0;
	int i = 0;
	for (; i < 1000 && front && pidOf && now != pid; i++) {
		if (front(&psn) == noErr) pidOf(&psn, &now);
		usleep(500);
	}
	usleep(ms * 1000);
	printf("      asked %d to the front: %d, after %d looks %d is\n", pid, set, i, now);
}

// What macrdp's side posts here is taken again by the viewer, round and round.
static int viewer(int argc, char **argv) {
	if (argc < 4) return 2;
	const pid_t pid = atoi(argv[2]);
	NSString *log = @(argv[3]);
	id app = CFBridgingRelease(AXUIElementCreateApplication(pid));
	id connect = nil;
	for (int i = 0; i < 10 && !connect; i++) {
		sleep(1);
		connect = button(app, @"Connect", 25);
	}
	if (!connect) {
		for (NSDictionary *w in (NSArray *)CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID)))
			if ([w[(id)kCGWindowLayer] intValue] >= 0) printf("  on screen: %s\n", [NSString stringWithFormat:@"%@ '%@' layer %@", w[(id)kCGWindowOwnerName], w[(id)kCGWindowName], w[(id)kCGWindowLayer]].UTF8String);
		print_tree(app, 0);
		return 1;
	}
	printf("the viewer's Connect button: %d\n", connect ? AXUIElementPerformAction((__bridge AXUIElementRef)connect, kAXPressAction) : -1);
	for (int i = 0; i < 40 && !said(log, @"streaming"); i++) usleep(500000);
	sleep(3);
	id w = ((NSArray *)ax((__bridge AXUIElementRef)app, @"AXWindows")).firstObject;
	if (!w) return 1;
	to_front(pid, 5);
	sleep(1);
	int rc = 0;
	for (int full = 0; full < 2; full++) {
		if (full) {
			AXUIElementSetAttributeValue((__bridge AXUIElementRef)w, CFSTR("AXFullScreen"), kCFBooleanTrue);
			sleep(4);
		}
		CGPoint p = { 0 };
		CGSize s = { 0 };
		id position = ax((__bridge AXUIElementRef)w, @"AXPosition"), size = ax((__bridge AXUIElementRef)w, @"AXSize");
		if (position) AXValueGetValue((__bridge AXValueRef)position, kAXValueTypeCGPoint, &p);
		if (size) AXValueGetValue((__bridge AXValueRef)size, kAXValueTypeCGSize, &s);
		g_at = CGPointMake(p.x + s.width / 2, p.y + s.height / 2);
		deliver(CGEventCreateMouseEvent(g_source, kCGEventMouseMoved, g_at, kCGMouseButtonLeft), kCGHIDEventTap);
		usleep(300000);
		NSUInteger pinches = said(log, @"gesture 1, phase 1"), swipes = said(log, @"gesture 17, phase 1");
		post(MRDP_GESTURE_MAGNIFY, 1, 0, 0, 0, 3, kCGHIDEventTap);
		usleep(16000);
		post(MRDP_GESTURE_MAGNIFY, 3, 0, 0, 0, 3, kCGHIDEventTap);
		usleep(500000);
		const bool pinched = said(log, @"gesture 1, phase 1") > pinches;
		swipe(MRDP_GESTURE_DOCK_VERTICAL, 0.6, 2, 3, kCGHIDEventTap);
		usleep(1500000);
		const bool sent = said(log, @"gesture 17, phase 1") > swipes;
		id d = CFBridgingRelease(dock());
		const bool here = find(d, @"mc", 1) != nil;
		if (!pinched) printf("  in front: %s; the window at %.0f,%.0f, %.0f by %.0f\n", state().UTF8String, p.x, p.y, s.width, s.height);
		printf("%s  %s: a pinch %s the remote Mac, a swipe up %s it and Mission Control %s here\n",
		       pinched && sent == (full == 1) && here == (full == 0) ? "ok  " : "FAIL", full ? "in full screen" : "in a window",
		       pinched ? "reaches" : "doesn't reach", sent ? "reaches" : "doesn't reach", here ? "opens" : "doesn't open");
		if (!pinched || sent != (full == 1) || here != (full == 0)) rc = 1;
		if (here) {
			swipe(MRDP_GESTURE_DOCK_VERTICAL, -0.6, -2, 3, kCGHIDEventTap);
			usleep(1500000);
		}
	}
	return rc;
}

static int send_one(int argc, char **argv) {
	if (argc < 6) return 2;
	NSString *what = @(argv[2]);
	const double amount = atof(argv[3]);
	g_at = CGPointMake(atof(argv[4]), atof(argv[5]));
	// Not a warp: macOS drops input for a quarter of a second after one.
	deliver(CGEventCreateMouseEvent(g_source, kCGEventMouseMoved, g_at, kCGMouseButtonLeft), kCGHIDEventTap);
	usleep(100000);
	if (argc > 6) to_front(atoi(argv[6]), argc > 7 ? atoi(argv[7]) : 5);
	const NSUInteger kind = [@[ @"", @"magnify", @"rotate", @"smart", @"swipe" ] indexOfObject:what];
	if ([what isEqual:@"sideways"] || [what isEqual:@"vertical"]) {
		swipe([what isEqual:@"sideways"] ? MRDP_GESTURE_DOCK_SIDEWAYS : MRDP_GESTURE_DOCK_VERTICAL, amount,
		      amount > 0 ? 2 : -2, 3, kCGHIDEventTap);
	} else if (kind == NSNotFound) {
		return 2;
	} else if (kind <= MRDP_GESTURE_ROTATE) {
		post(kind, 1, 0, 0, 0, 3, kCGHIDEventTap);
		post(kind, 2, amount, 0, 0, 3, kCGHIDEventTap);
		post(kind, 3, 0, 0, 0, 3, kCGHIDEventTap);
	} else {
		post(kind, 0, 0, amount, 0, 3, kCGHIDEventTap);
	}
	usleep(200000);
	return 0;
}

int main(int argc, char **argv) {
	@autoreleasepool {
		setvbuf(stdout, NULL, _IOLBF, 0);
		NSString *mode = argc > 1 ? @(argv[1]) : @"";
		mainConnection = sky("SLSMainConnectionID");
		g_source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
		g_seen = [NSMutableArray array];
		if ([mode isEqual:@"decode"]) return decode();
		if ([mode isEqual:@"trackpad"]) return trackpad();
		if ([mode isEqual:@"send"]) return send_one(argc, argv);
		if ([mode isEqual:@"viewer"]) return viewer(argc, argv);
		printf("accessibility %d, post %d, listen %d, page swipes by scrolling %d\n", AXIsProcessTrusted(), CGPreflightPostEventAccess(),
		       CGPreflightListenEventAccess(), NSEvent.isSwipeTrackingFromScrollEventsEnabled);
		if ([mode isEqual:@"force"]) find_force();
		const int number = (int)window().windowNumber;
		if ([mode isEqual:@"lookup"]) {
			NSWindow *w = NSApp.windows.firstObject;
			g_text = [[NSTextView alloc] initWithFrame:w.contentView.bounds];
			g_text.font = [NSFont systemFontOfSize:16];
			g_text.string = [@"" stringByPaddingToLength:1900 withString:@"elephant mountain umbrella " startingAtIndex:0];
			w.contentView = g_text;
			[w makeFirstResponder:g_text];
		}
		[NSThread detachNewThreadWithBlock:^{
			sleep(2);
			if ([mode isEqual:@"app"]) app();
			else if ([mode isEqual:@"force"]) force_clicks();
			else if ([mode isEqual:@"lookup"]) look_up();
			else if ([mode isEqual:@"behind"]) behind(number);
			else if ([mode isEqual:@"system"]) system_gestures();
			else if ([mode isEqual:@"tap"]) taps();
			exit(0);
		}];
		[NSApp run];
	}
	return 0;
}
