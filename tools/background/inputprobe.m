// What input sent to one app does, and what it leaves alone.
//
//   inputprobe ways|states|parts|menus|hover|keys|latency DIR
//   inputprobe browser BUNDLE-IDENTIFIER DIR
//
// DIR has the logs and layouts of target.swift ("target" and "front", which is
// the app somebody at this Mac is using) or of a browser showing page.html.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <libproc.h>
#include <math.h>
#include <objc/runtime.h>

static void *sky(const char *name) {
	static void *lib;
	if (!lib) lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
	void *s = lib ? dlsym(lib, name) : NULL;
	return s ?: dlsym(RTLD_DEFAULT, name);
}

typedef enum { HID, SESSION, ANNOTATED, PID, SKY } route;
typedef enum { NO_PLACE, GLOBAL, LOCAL } place;
static const char *const routes[] = { "HID tap", "session tap", "annotated tap", "CGEventPostToPid", "SLEventPostToPid" };
static const char *const places[] = { "no window location", "global window location", "local window location" };

static route g_route = SKY;
static place g_place = LOCAL;
static BOOL g_fields = YES;
static int64_t g_subtype = 0;
static CGEventSourceRef g_source;
static NSString *g_dir;

// ---- The two apps ----

@interface App : NSObject
@property NSString *name;
@property NSDictionary *layout;
@property pid_t pid;
@property uint32_t window;
@property unsigned long long read;
@end
@implementation App
@end
static App *g_target, *g_front;

static CGRect frame_of(uint32_t window) {
	NSArray *l = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, window));
	CGRect r = CGRectZero;
	if (!l.count) { // not on screen
		NSArray *all = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID));
		l = [all filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"%K = %u", (__bridge NSString *)kCGWindowNumber, window]];
	}
	if (l.count) CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)l[0][(__bridge NSString *)kCGWindowBounds], &r);
	return r;
}

static App *load(NSString *name) {
	App *a = [App new];
	a.name = name;
	NSString *path = [g_dir stringByAppendingPathComponent:[name stringByAppendingString:@".json"]];
	for (int i = 0; i < 200 && !a.layout; i++) {
		NSData *d = [NSData dataWithContentsOfFile:path];
		if (d) a.layout = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
		if (!a.layout) usleep(100000);
	}
	if (!a.layout) { printf("no layout of %s\n", name.UTF8String); exit(1); }
	a.pid = [a.layout[@"pid"] intValue];
	a.window = [a.layout[@"window"] unsignedIntValue];
	return a;
}

static NSArray<NSString *> *fresh(App *a, BOOL withTimes) {
	NSFileHandle *f = [NSFileHandle fileHandleForReadingAtPath:[g_dir stringByAppendingPathComponent:[a.name stringByAppendingString:@".log"]]];
	[f seekToFileOffset:a.read];
	NSData *d = [f readDataToEndOfFile];
	a.read += d.length;
	[f closeFile];
	NSMutableArray *out = [NSMutableArray array];
	for (NSString *line in [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] componentsSeparatedByString:@"\n"]) {
		if (!line.length) continue;
		const NSRange space = [line rangeOfString:@" "];
		[out addObject:withTimes ? line : [line substringFromIndex:space.location + 1]];
	}
	return out;
}

// The lines without the raw events, and with runs of the same kind shortened.
static NSString *brief(NSArray<NSString *> *lines, BOOL events) {
	NSMutableArray *out = [NSMutableArray array];
	NSString *kind = nil, *last = nil;
	int run = 0;
	for (NSString *l in [lines arrayByAddingObject:@""]) {
		if (!events && [l hasPrefix:@"event "]) continue;
		NSArray *w = [l componentsSeparatedByString:@" "];
		NSString *k = [l hasPrefix:@"event"] ? [NSString stringWithFormat:@"%@%@", w[0], w[2]] : w[0];
		if ([k isEqual:kind]) { run++; last = l; continue; }
		if (run) [out addObject:[NSString stringWithFormat:@"..+%d %@", run, last]];
		run = 0;
		kind = k;
		if (l.length) [out addObject:[l stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
	}
	return out.count ? [out componentsJoinedByString:@" | "] : @"NOTHING";
}

static CGPoint centre(App *a, NSString *part) {
	NSArray *r = a.layout[part];
	return CGPointMake([r[0] doubleValue] + [r[2] doubleValue] / 2, [r[1] doubleValue] + [r[3] doubleValue] / 2);
}

// ---- State of this Mac ----

static CGPoint pointer(void) {
	CGEventRef e = CGEventCreate(NULL);
	const CGPoint p = CGEventGetLocation(e);
	CFRelease(e);
	return p;
}

static OSStatus psn_of(pid_t pid, ProcessSerialNumber *psn) {
	OSStatus (*get)(pid_t, ProcessSerialNumber *) = sky("GetProcessForPID");
	return get(pid, psn);
}

static pid_t front_pid(void) {
	OSStatus (*get)(ProcessSerialNumber *) = sky("_SLPSGetFrontProcess");
	OSStatus (*pidOf)(const ProcessSerialNumber *, pid_t *) = sky("GetProcessPID");
	ProcessSerialNumber psn = { 0 };
	pid_t pid = 0;
	if (get && pidOf && get(&psn) == noErr) pidOf(&psn, &pid);
	return pid;
}

static pid_t key_pid(void) {
	OSStatus (*get)(ProcessSerialNumber *, uint32_t *) = sky("SLPSGetKeyFocusProcess");
	OSStatus (*pidOf)(const ProcessSerialNumber *, pid_t *) = sky("GetProcessPID");
	ProcessSerialNumber psn = { 0 };
	uint32_t c = 0;
	pid_t pid = 0;
	if (get && pidOf && get(&psn, &c) == noErr) pidOf(&psn, &pid);
	return pid;
}

static NSArray<NSNumber *> *order(void) {
	NSArray *l = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
	NSMutableArray *out = [NSMutableArray array];
	for (NSDictionary *w in l) {
		const pid_t pid = [w[(__bridge NSString *)kCGWindowOwnerPID] intValue];
		if ((pid == g_target.pid || pid == g_front.pid) && [w[(__bridge NSString *)kCGWindowLayer] intValue] == 0)
			[out addObject:w[(__bridge NSString *)kCGWindowNumber]];
	}
	return out;
}

static NSArray<NSDictionary *> *raised_windows(pid_t pid) {
	NSArray *l = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
	NSMutableArray *out = [NSMutableArray array];
	for (NSDictionary *w in l) {
		const int layer = [w[(__bridge NSString *)kCGWindowLayer] intValue];
		if ([w[(__bridge NSString *)kCGWindowOwnerPID] intValue] == pid && layer > 25 && layer < 1000) [out addObject:w];
	}
	return out;
}

// ---- Events ----

static void set(CGEventRef e, uint32_t field, int64_t value) {
	static void (*f)(CGEventRef, uint32_t, int64_t);
	if (!f) f = sky("SLEventSetIntegerValueField");
	f(e, field, value);
}

static void deliver(CGEventRef e, App *a, uint32_t window, CGPoint local, BOOL mouse) {
	static void (*skyPost)(pid_t, CGEventRef);
	static void (*setPlace)(CGEventRef, CGPoint);
	if (!skyPost) {
		skyPost = sky("SLEventPostToPid");
		setPlace = sky("CGEventSetWindowLocation");
	}
	if (mouse && g_route != HID && g_fields) {
		set(e, 40, a.pid);
		set(e, 51, window);
		set(e, 91, window);
		set(e, 92, window);
	}
	if (mouse && g_route != HID && g_place != NO_PLACE) setPlace(e, g_place == LOCAL ? local : CGEventGetLocation(e));
	switch (g_route) {
		case HID: CGEventPost(kCGHIDEventTap, e); break;
		case SESSION: CGEventPost(kCGSessionEventTap, e); break;
		case ANNOTATED: CGEventPost(kCGAnnotatedSessionEventTap, e); break;
		case PID: CGEventPostToPid(a.pid, e); break;
		case SKY: skyPost(a.pid, e); break;
	}
}

static int64_t g_group = 1000, g_number = 100;
static BOOL g_real; // events carry the time that they were made

static int64_t g_time; // on a press, if not 0

static uint64_t mouse_in(App *a, uint32_t window, CGEventType type, CGPoint local, int button, int clicks) {
	const CGRect f = frame_of(window);
	const CGPoint at = CGPointMake(f.origin.x + local.x, f.origin.y + local.y);
	CGEventRef e = CGEventCreateMouseEvent(g_source, type, at, (CGMouseButton)button);
	CGEventSetFlags(e, 0);
	const BOOL down = type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown || type == kCGEventOtherMouseDown;
	if (down) g_group++, g_number++;
	if (type != kCGEventMouseMoved) {
		CGEventSetIntegerValueField(e, kCGMouseEventClickState, clicks);
		CGEventSetIntegerValueField(e, kCGMouseEventNumber, g_number);
		CGEventSetDoubleValueField(e, kCGMouseEventPressure, type == kCGEventLeftMouseUp ? 0 : 1);
	}
	CGEventSetIntegerValueField(e, kCGMouseEventSubtype, g_subtype);
	if (g_route != HID && !g_real) set(e, 58, g_time ?: g_group);
	const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	deliver(e, a, window, local, YES);
	CFRelease(e);
	return now;
}

static void move(App *a, CGPoint p) { mouse_in(a, a.window, kCGEventMouseMoved, p, 0, 0); usleep(20000); }

static void press(App *a, uint32_t window, CGPoint p, int button, int count) {
	static const CGEventType downs[] = { kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventOtherMouseDown };
	static const CGEventType ups[] = { kCGEventLeftMouseUp, kCGEventRightMouseUp, kCGEventOtherMouseUp };
	for (int i = 1; i <= count; i++) {
		mouse_in(a, window, downs[button], p, button, i);
		usleep(30000);
		mouse_in(a, window, ups[button], p, button, i);
		usleep(40000);
	}
}

static void drag(App *a, CGPoint from, CGPoint to) {
	mouse_in(a, a.window, kCGEventLeftMouseDown, from, 0, 1);
	usleep(30000);
	for (int i = 1; i <= 10; i++) {
		mouse_in(a, a.window, kCGEventLeftMouseDragged, CGPointMake(from.x + (to.x - from.x) * i / 10, from.y + (to.y - from.y) * i / 10), 0, 1);
		usleep(16000);
	}
	mouse_in(a, a.window, kCGEventLeftMouseUp, to, 0, 1);
}

static uint64_t wheel(App *a, CGPoint local, int dy, int phase, int momentum) {
	const CGRect f = frame_of(a.window);
	CGEventRef e = CGEventCreateScrollWheelEvent(g_source, kCGScrollEventUnitPixel, 2, dy, 0);
	CGEventSetIntegerValueField(e, kCGScrollWheelEventIsContinuous, 1);
	CGEventSetIntegerValueField(e, kCGScrollWheelEventScrollPhase, phase);
	CGEventSetIntegerValueField(e, kCGScrollWheelEventMomentumPhase, momentum);
	CGEventSetIntegerValueField(e, kCGScrollWheelEventPointDeltaAxis1, dy);
	CGEventSetDoubleValueField(e, kCGScrollWheelEventFixedPtDeltaAxis1, dy / 10.0);
	CGEventSetLocation(e, CGPointMake(f.origin.x + local.x, f.origin.y + local.y));
	const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	deliver(e, a, a.window, local, YES);
	CFRelease(e);
	return now;
}

static void scroll(App *a, CGPoint p) {
	wheel(a, p, -2, kCGScrollPhaseBegan, 0);
	for (int i = 0; i < 6; i++) usleep(16000), wheel(a, p, -10, kCGScrollPhaseChanged, 0);
	wheel(a, p, 0, kCGScrollPhaseEnded, 0);
	usleep(16000);
	wheel(a, p, -8, 0, kCGMomentumScrollPhaseBegin);
	for (int i = 0; i < 4; i++) usleep(16000), wheel(a, p, -6, 0, kCGMomentumScrollPhaseContinue);
	wheel(a, p, 0, 0, kCGMomentumScrollPhaseEnd);
}

static void key(App *a, CGKeyCode code, CGEventFlags flags) {
	for (int down = 1; down >= 0; down--) {
		CGEventRef e = CGEventCreateKeyboardEvent(g_source, code, down);
		CGEventSetFlags(e, flags);
		deliver(e, a, a.window, CGPointZero, NO);
		CFRelease(e);
		usleep(8000);
	}
}

static void text(App *a, NSString *s) {
	UniChar u[20];
	[s getCharacters:u range:NSMakeRange(0, s.length)];
	for (int down = 1; down >= 0; down--) {
		CGEventRef e = CGEventCreateKeyboardEvent(g_source, 0, down);
		CGEventKeyboardSetUnicodeString(e, s.length, u);
		deliver(e, a, a.window, CGPointZero, NO);
		CFRelease(e);
	}
}

static void hid(void (^block)(void)) {
	const route kept = g_route;
	g_route = HID;
	block();
	g_route = kept;
}

// The records by which the window server tells an app that it is active (0x0d)
// and that a window is key (1, 2), to one app alone.
static void record(App *a, uint32_t window, int kind, int sub) {
	OSStatus (*post)(ProcessSerialNumber *, uint8_t *) = sky("SLPSPostEventRecordTo");
	ProcessSerialNumber psn;
	uint8_t r[0xf8] = { 0 };
	if (psn_of(a.pid, &psn) != noErr) return;
	r[0x04] = 0xf8;
	r[0x08] = (uint8_t)kind;
	if (kind == 0x0d) r[0x8a] = (uint8_t)sub;
	else {
		r[0x3a] = 0x10;
		memset(r + 0x20, 0xff, 0x10);
	}
	memcpy(r + 0x3c, &window, 4);
	const OSStatus s = post(&psn, r);
	if (s) printf("  (record %d: %d)\n", kind, (int)s);
}

static void activate(App *a) {
	record(a, a.window, 0x0d, 1);
	usleep(20000);
	record(a, a.window, 1, 0);
	record(a, a.window, 2, 0);
}

// ---- One trial: does the app in use stay as it is? ----

static CGPoint g_rest;
static NSArray *g_orderBefore;

static void rest(void) {
	const CGRect f = frame_of(g_front.window);
	const CGPoint in = centre(g_front, @"field");
	g_rest = CGPointMake(f.origin.x + in.x, f.origin.y + in.y);
	const CGPoint now = pointer();
	if (front_pid() != g_front.pid || key_pid() != g_front.pid || hypot(now.x - g_rest.x, now.y - g_rest.y) > 1) {
		hid(^{
			press(g_front, g_front.window, in, 0, 1);
		});
		usleep(500000);
	}
	g_orderBefore = order();
	fresh(g_target, NO);
	fresh(g_front, NO);
}

static void result(const char *what, BOOL events) {
	usleep(350000);
	NSMutableArray *harm = [NSMutableArray array];
	const CGPoint p = pointer();
	if (hypot(p.x - g_rest.x, p.y - g_rest.y) > 1) [harm addObject:[NSString stringWithFormat:@"POINTER at %.0f,%.0f", p.x, p.y]];
	if (front_pid() != g_front.pid) [harm addObject:front_pid() == g_target.pid ? @"FRONT is the target" : @"FRONT is another"];
	if (key_pid() != g_front.pid) [harm addObject:[NSString stringWithFormat:@"KEYS go to %@", key_pid() == g_target.pid ? @"the target" : @(key_pid())]];
	if (![order() isEqual:g_orderBefore]) [harm addObject:@"ORDER changed"];
	NSString *front = brief(fresh(g_front, NO), YES);
	if (![front isEqual:@"NOTHING"]) [harm addObject:[@"the app in use saw " stringByAppendingString:front]];
	printf("%s: %s%s%s\n", what, brief(fresh(g_target, NO), events).UTF8String, harm.count ? "\n      ** " : "",
	       [harm componentsJoinedByString:@"; "].UTF8String);
	fflush(stdout);
}

static void trial(const char *what, void (^block)(void)) {
	rest();
	block();
	result(what, NO);
}

// ---- Modes ----

static void ways(void) {
	const CGPoint p = centre(g_target, @"always");
	for (route r = SESSION; r <= SKY; r++) {
		for (int fields = 0; fields <= 1; fields++) {
			for (place w = NO_PLACE; w <= LOCAL; w++) {
				if (!fields && w == GLOBAL) continue;
				g_route = r;
				g_fields = fields;
				g_place = w;
				rest();
				move(g_target, p);
				press(g_target, g_target.window, p, 0, 1);
				wheel(g_target, p, -5, 0, 0);
				result([NSString stringWithFormat:@"%s, %s, %s", routes[r], fields ? "fields" : "no fields", places[w]].UTF8String, YES);
			}
		}
	}
	g_route = SKY;
	g_fields = YES;
	g_place = LOCAL;
	rest();
	hid(^{
		move(g_target, p);
		press(g_target, g_target.window, p, 0, 1);
		wheel(g_target, p, -5, 0, 0);
	});
	result("HID tap", YES);
}

static void states(void) {
	void (^typed)(const char *) = ^(const char *when) {
		hid(^{
			key(g_front, 7, 0);
		});
		result([NSString stringWithFormat:@"  x typed at this Mac %s", when].UTF8String, NO);
	};
	trial("told active", ^{
		record(g_target, g_target.window, 0x0d, 1);
	});
	typed("then");
	trial("told key", ^{
		record(g_target, g_target.window, 1, 0);
		record(g_target, g_target.window, 2, 0);
	});
	typed("then");
	trial("told inactive", ^{
		record(g_target, g_target.window, 0x0d, 2);
	});
	typed("then");
	trial("told key alone, while inactive", ^{
		record(g_target, g_target.window, 1, 0);
		record(g_target, g_target.window, 2, 0);
	});
	trial("told both", ^{
		activate(g_target);
	});
	trial("told inactive again", ^{
		record(g_target, g_target.window, 0x0d, 2);
	});
}

static void menu_trial(const char *what, void (^open)(void), int item) {
	rest();
	open();
	usleep(400000);
	NSArray<NSDictionary *> *w = raised_windows(g_target.pid);
	result([NSString stringWithFormat:@"%s (menu windows %lu)", what, (unsigned long)w.count].UTF8String, NO);
	if (!w.count) return;
	const uint32_t menu = [w[0][(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
	const CGPoint at = CGPointMake(40, 5 + 22 * item + 11);
	g_orderBefore = order();
	mouse_in(g_target, menu, kCGEventMouseMoved, at, 0, 0);
	usleep(200000);
	result("  a move over an item", YES);
	press(g_target, menu, at, 0, 1);
	usleep(200000);
	result("  a click on it", YES);
	printf("  menu windows left: %lu\n", (unsigned long)raised_windows(g_target.pid).count);
	if (raised_windows(g_target.pid).count) {
		key(g_target, 53, 0);
		result("  Escape", NO);
	}
	if (raised_windows(g_target.pid).count) {
		hid(^{
			key(g_target, 53, 0);
		});
		result("  Escape by the HID tap", NO);
	}
}

// ---- Menus, by accessibility and by keys ----

static id ax_get(id el, NSString *name) {
	CFTypeRef v = NULL;
	if (!el || AXUIElementCopyAttributeValue((__bridge AXUIElementRef)el, (__bridge CFStringRef)name, &v) != kAXErrorSuccess) return nil;
	return CFBridgingRelease(v);
}

static id ax_at(CGPoint p) {
	id app = CFBridgingRelease(AXUIElementCreateApplication(g_target.pid));
	AXUIElementRef hit = NULL;
	const AXError e = AXUIElementCopyElementAtPosition((__bridge AXUIElementRef)app, (float)p.x, (float)p.y, &hit);
	if (e != kAXErrorSuccess) printf("  (element at %.0f,%.0f: error %d)\n", p.x, p.y, e);
	return hit ? CFBridgingRelease(hit) : nil;
}

static uint32_t open_menu(const char *what, void (^open)(void)) {
	rest();
	open();
	usleep(500000);
	NSArray<NSDictionary *> *w = raised_windows(g_target.pid);
	result([NSString stringWithFormat:@"%s (menu windows %lu)", what, (unsigned long)w.count].UTF8String, NO);
	return w.count ? [w[0][(__bridge NSString *)kCGWindowNumber] unsignedIntValue] : 0;
}

static void close_menu(void) {
	if (!raised_windows(g_target.pid).count) return;
	key(g_target, 53, 0);
	usleep(300000);
	printf("  Escape to the app: %lu menu windows left\n", (unsigned long)raised_windows(g_target.pid).count);
	if (raised_windows(g_target.pid).count) hid(^{ key(g_target, 53, 0); });
	usleep(300000);
}

static void menus(void) {
	App *t = g_target;
	rest();
	activate(t);
	result("told active", NO);
	void (^opens[2])(void) = {
		^{ press(t, t.window, centre(t, @"popup"), 0, 1); },
		^{ press(t, t.window, centre(t, @"menued"), 1, 1); },
	};
	const char *const names[] = { "pop-up menu", "context menu" };
	for (int k = 0; k < 2; k++) {
		uint32_t menu = open_menu(names[k], opens[k]);
		if (!menu) continue;
		const CGRect f = frame_of(menu);
		const CGPoint over = CGPointMake(CGRectGetMidX(f), f.origin.y + f.size.height * 0.4);
		id item = ax_at(over);
		printf("  there: %s '%s' in %s\n", [ax_get(item, @"AXRole") description].UTF8String, [ax_get(item, @"AXTitle") description].UTF8String,
		       [ax_get(ax_get(item, @"AXParent"), @"AXRole") description].UTF8String);
		CFArrayRef acts = NULL;
		if (item) AXUIElementCopyActionNames((__bridge AXUIElementRef)item, &acts);
		printf("  it can %s\n", [CFBridgingRelease(acts) componentsJoinedByString:@" "].UTF8String);
		AXError e = item ? AXUIElementSetAttributeValue((__bridge AXUIElementRef)item, kAXSelectedAttribute, kCFBooleanTrue) : -1;
		result([NSString stringWithFormat:@"  selected (%d)", e].UTF8String, NO);
		id parent = ax_get(item, @"AXParent");
		e = parent ? AXUIElementSetAttributeValue((__bridge AXUIElementRef)parent, kAXSelectedChildrenAttribute, (__bridge CFArrayRef) @[ item ]) : -1;
		result([NSString stringWithFormat:@"  chosen in its menu (%d)", e].UTF8String, NO);
		e = item ? AXUIElementPerformAction((__bridge AXUIElementRef)item, kAXPressAction) : -1;
		result([NSString stringWithFormat:@"  pressed (%d)", e].UTF8String, NO);
		close_menu();
		menu = open_menu(names[k], opens[k]);
		key(t, 125, kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn);
		key(t, 125, kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn);
		result("  down, down, sent to the app", NO);
		key(t, 36, 0);
		result("  Return, sent to the app", NO);
		close_menu();
		menu = open_menu(names[k], opens[k]);
		const CGRect m = frame_of(menu);
		hid(^{
			mouse_in(t, menu, kCGEventMouseMoved, CGPointMake(m.size.width / 2, m.size.height * 0.4), 0, 0);
		});
		result("  the pointer over it", NO);
		hid(^{
			press(t, menu, CGPointMake(m.size.width / 2, m.size.height * 0.4), 0, 1);
		});
		result("  and clicked", NO);
		close_menu();
	}
	record(t, t.window, 0x0d, 2);
}

// ---- What hovering needs ----

static void cross(App *a, BOOL in, long region, CGPoint local) {
	const CGRect f = frame_of(a.window);
	NSEvent *n = [NSEvent enterExitEventWithType:in ? NSEventTypeMouseEntered : NSEventTypeMouseExited
	                                    location:NSMakePoint(local.x, f.size.height - local.y)
	                               modifierFlags:0
	                                   timestamp:NSProcessInfo.processInfo.systemUptime
	                                windowNumber:a.window
	                                     context:nil
	                                 eventNumber:0
	                              trackingNumber:region
	                                    userData:NULL];
	CGEventRef e = CGEventCreateCopy(n.CGEvent);
	CGEventSetLocation(e, CGPointMake(f.origin.x + local.x, f.origin.y + local.y));
	deliver(e, a, a.window, local, YES);
	CFRelease(e);
}

// The number of the region that is a window's whole frame, from the last real
// event of it in the app's log.
static long region_of(App *a) {
	NSString *all = [NSString stringWithContentsOfFile:[g_dir stringByAppendingPathComponent:[a.name stringByAppendingString:@".log"]] encoding:NSUTF8StringEncoding error:NULL];
	long n = 0;
	for (NSString *line in [all componentsSeparatedByString:@"\n"]) {
		const NSRange r = [line rangeOfString:@" fields tracking "];
		if (r.length) n = [line substringFromIndex:NSMaxRange(r)].integerValue;
	}
	return n;
}

static void hover(void) {
	App *t = g_target;
	const CGPoint always = centre(t, @"always"), whenkey = centre(t, @"whenkey");
	void (^over)(const char *) = ^(const char *what) {
		for (int i = 0; i < 4; i++) move(t, CGPointMake(always.x + i * 5, always.y));
		for (int i = 0; i < 4; i++) move(t, CGPointMake(whenkey.x + i * 5, whenkey.y));
		result(what, YES);
	};
	rest();
	record(t, t.window, 0x0d, 2);
	usleep(300000);
	rest();
	over("inactive, the pointer elsewhere");
	activate(t);
	usleep(300000);
	rest();
	over("active, the pointer elsewhere");
	const CGRect f = frame_of(t.window);
	hid(^{
		mouse_in(t, t.window, kCGEventMouseMoved, CGPointMake(400, 400), 0, 0);
	});
	usleep(200000);
	printf("the pointer goes into the target's window, by the HID tap: %s\n", brief(fresh(t, NO), YES).UTF8String);
	g_rest = CGPointMake(f.origin.x + 400, f.origin.y + 400);
	over("active, the pointer in its window");
	// The real event that told AppKit so: its fields are in the log.
	NSString *all = [NSString stringWithContentsOfFile:[g_dir stringByAppendingPathComponent:@"target.log"] encoding:NSUTF8StringEncoding error:NULL];
	for (NSString *line in [all componentsSeparatedByString:@"\n"])
		if ([line containsString:@" fields "]) printf("  %s\n", [line substringFromIndex:[line rangeOfString:@" "].location].UTF8String);
	record(t, t.window, 0x0d, 2);
	usleep(200000);
	fresh(t, NO);
	over("inactive, the pointer in its window");
	rest();
	over("inactive, the pointer elsewhere again");
	const long region = region_of(t);
	printf("forging with region %ld\n", region);
	cross(t, YES, region, always);
	over("inactive, told that the pointer entered");
	cross(t, NO, region, always);
	over("inactive, told that it left");
	activate(t);
	usleep(200000);
	fresh(t, NO);
	cross(t, YES, region, always);
	over("active, told that the pointer entered");
	const CGPoint txt = centre(t, @"text"), button = centre(t, @"button"), sui = CGPointMake([t.layout[@"sui"][0] doubleValue] + 130, [t.layout[@"sui"][1] doubleValue] + 12);
	NSCursor *before = NSCursor.currentSystemCursor;
	move(t, txt);
	usleep(100000);
	NSCursor *after = NSCursor.currentSystemCursor;
	printf("the pointer's shape: %s before, %s over text\n", NSStringFromPoint(before.hotSpot).UTF8String, NSStringFromPoint(after.hotSpot).UTF8String);
	result("  over text", NO);
	move(t, sui);
	result("  over SwiftUI's", NO);
	move(t, button);
	usleep(2500000);
	printf("windows above, after 2.5 s over the button with a tooltip: %lu\n", (unsigned long)raised_windows(t.pid).count);
	result("  over the button", NO);
	cross(t, NO, region, button);
	result("told that it left", NO);
	record(t, t.window, 0x0d, 2);
}

// ---- How regions are numbered ----

static long number_member(id of, const char *name) {
	Ivar i = of ? class_getInstanceVariable(object_getClass(of), name) : NULL;
	return i ? *(int *)((char *)(__bridge void *)of + ivar_getOffset(i)) : -1;
}

static void spin(double s) { [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]]; }

static void regions(void) {
	[NSApplication sharedApplication];
	NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
	[NSApp finishLaunching];
	const int connection = ((int (*)(void))sky("SLSMainConnectionID"))();
	printf("this connection %d (%#x)\n", connection, connection);
	unsigned n = 0;
	Ivar *all = class_copyIvarList(NSWindow.class, &n);
	for (unsigned i = 0; i < n; i++)
		if (strcasestr(ivar_getName(all[i]), "track")) printf("NSWindow has %s %s\n", ivar_getName(all[i]), ivar_getTypeEncoding(all[i]));
	free(all);
	NSMutableArray *kept = [NSMutableArray array];
	for (int round = 0; round < 12; round++) {
		NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(300 + 10 * round, 300, 200, 100) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
		w.releasedWhenClosed = NO;
		[w.contentView addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:w userInfo:nil]];
		[w orderFrontRegardless];
		spin(0.15);
		id manager = nil;
		@try { manager = [w valueForKey:@"trackingAreaManager"]; } @catch (id x) {}
		if (!manager) @try { manager = [w performSelector:NSSelectorFromString(@"_trackingAreaManager")]; } @catch (id x) {}
		printf("window %ld: manager %s, region %ld\n", (long)w.windowNumber, manager ? object_getClassName(manager) : "none", number_member(manager, "_structuralRegionID"));
		[kept addObject:w];
		if (round % 3 == 2) {
			[kept[(NSUInteger)round - 1] close];
			printf("  closed one\n");
			spin(0.1);
		}
	}
	NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(300, 100, 200, 100) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
	w.releasedWhenClosed = NO;
	const char *const steps[] = { "made, not shown", "shown", "resized", "taken out", "shown again", "resized 40 times" };
	for (int i = 0; i < 6; i++) {
		for (int j = 0; i == 5 && j < 40; j++) [w setFrame:NSMakeRect(300, 100, 300 + 3 * j, 200 + j) display:YES], spin(0.016);
		if (i == 1 || i == 4) [w orderFrontRegardless];
		if (i == 2) [w setFrame:NSMakeRect(300, 100, 300, 200) display:YES];
		if (i == 3) [w orderOut:nil];
		spin(0.15);
		printf("window %ld %s: region %ld\n", (long)w.windowNumber, steps[i], number_member([w valueForKey:@"trackingAreaManager"], "_structuralRegionID"));
	}
	fflush(stdout);
}

// ---- The button held at the HID level, over a window of this program ----

static NSPanel *g_anchor;

static void hold(BOOL down) {
	const CGPoint p = pointer();
	if (!g_anchor) {
		[NSApplication sharedApplication];
		NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
		[NSApp finishLaunching];
		g_anchor = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 8, 8) styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
		g_anchor.level = NSScreenSaverWindowLevel;
		g_anchor.backgroundColor = [NSColor colorWithWhite:0.5 alpha:0.02];
		g_anchor.opaque = NO;
		g_anchor.hasShadow = NO;
		g_anchor.ignoresMouseEvents = NO;
		g_anchor.hidesOnDeactivate = NO;
	}
	if (down) {
		[g_anchor setFrameOrigin:NSMakePoint(p.x - 4, NSMaxY(NSScreen.screens[0].frame) - p.y - 4)];
		[g_anchor orderFrontRegardless];
		spin(0.1);
	}
	CGEventRef e = CGEventCreateMouseEvent(g_source, down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp, p, kCGMouseButtonLeft);
	CGEventSetIntegerValueField(e, kCGMouseEventClickState, 1);
	CGEventPost(kCGHIDEventTap, e);
	CFRelease(e);
	usleep(30000);
	if (!down) {
		spin(0.05);
		[g_anchor orderOut:nil];
		spin(0.05);
	}
	printf("  (button %s: apps see %lu)\n", down ? "held" : "released", (unsigned long)NSEvent.pressedMouseButtons);
}

// From one window of the app to another of its own, while neither is in front.
static id ax_window(App *a, uint32_t number) {
	AXError (*numberOf)(AXUIElementRef, uint32_t *) = dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
	id app = CFBridgingRelease(AXUIElementCreateApplication(a.pid));
	for (id w in ax_get(app, @"AXWindows")) {
		uint32_t n = 0;
		if (numberOf && numberOf((__bridge AXUIElementRef)w, &n) == kAXErrorSuccess && n == number) return w;
	}
	return nil;
}

// Whether a click brings its window forward, by the time on the event.
static void raising(void) {
	App *t = g_target;
	rest();
	activate(t);
	result("told active", NO);
	for (int i = 0; i < 4; i++) {
		g_real = i & 1;
		hid(^{
			press(g_front, g_front.window, centre(g_front, @"field"), 0, 1);
		});
		usleep(300000);
		rest();
		printf("windows, front to back: %s\n", [order() componentsJoinedByString:@" "].UTF8String);
		press(t, t.window, centre(t, @"always"), 0, 1);
		result(g_real ? "a click with the real time" : "a click with a time long past", NO);
		printf("windows, front to back: %s\n", [order() componentsJoinedByString:@" "].UTF8String);
	}
	g_real = NO;
	record(t, t.window, 0x0d, 2);
}

static id ax_find(id el, NSString *role, NSString *title, int depth) {
	if ([ax_get(el, @"AXRole") isEqual:role] && (!title || [ax_get(el, @"AXTitle") isEqual:title])) return el;
	if (depth == 0) return nil;
	for (id child in ax_get(el, @"AXChildren")) {
		id found = ax_find(child, role, title, depth - 1);
		if (found) return found;
	}
	return nil;
}

static NSString *above(pid_t pid) {
	NSMutableArray *out = [NSMutableArray array];
	for (NSDictionary *w in raised_windows(pid)) {
		CGRect r;
		CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString *)kCGWindowBounds], &r);
		[out addObject:[NSString stringWithFormat:@"%.0fx%.0f at %.0f,%.0f layer %@", r.size.width, r.size.height, r.origin.x, r.origin.y, w[(__bridge NSString *)kCGWindowLayer]]];
	}
	return out.count ? [out componentsJoinedByString:@", "] : @"none";
}

// What it takes for a tooltip to come.
static void tips(void) {
	App *t = g_target;
	hid(^{ mouse_in(t, t.window, kCGEventMouseMoved, CGPointMake(400, 400), 0, 0); });
	usleep(300000);
	const long region = region_of(t);
	printf("the window's region is %ld; windows above to begin: %s\n", region, above(t.pid).UTF8String);
	const CGPoint button = centre(t, @"button"), always = centre(t, @"always");
	const char *const kinds[] = { "not told that it is active", "told that it is active", "told, moves with old times", "told, slow moves", "told, the pointer over the button there",
		"in front, the pointer elsewhere", "in front, the pointer over the button", "told, back after leaving by moves alone", "told, back after a menu" };
	for (int kind = 0; kind < 9; kind++) {
		record(t, t.window, 0x0d, 2);
		usleep(200000);
		rest();
		if (kind == 5 || kind == 6) {
			[[NSRunningApplication runningApplicationWithProcessIdentifier:t.pid] activateWithOptions:NSApplicationActivateAllWindows];
			usleep(700000);
		} else if (kind > 0) activate(t);
		usleep(300000);
		if (kind == 4 || kind == 6) hid(^{ mouse_in(t, t.window, kCGEventMouseMoved, CGPointMake(button.x - 9, button.y), 0, 0); });
		else cross(t, YES, region, always);
		usleep(100000);
		if (kind == 7) {
			move(t, always);
			usleep(200000);
			move(t, CGPointMake(-20, -20));
			usleep(400000);
		} else if (kind == 8) {
			press(t, t.window, centre(t, @"popup"), 0, 1);
			usleep(1200000);
			key(t, 53, 0);
			usleep(1200000);
		}
		for (int i = 0; i < 9; i++) {
			const CGPoint at = CGPointMake(button.x - 8 + i, button.y);
			if (kind == 6) hid(^{ mouse_in(t, t.window, kCGEventMouseMoved, at, 0, 0); });
			else move(t, at);
			usleep(kind == 3 ? 150000 : 10000);
		}
		usleep(2600000);
		printf("%s: windows above: %s\n", kinds[kind], above(t.pid).UTF8String);
		if (kind == 4 || kind == 6) rest();
		else {
			move(t, CGPointMake(-20, -20));
			cross(t, NO, region, CGPointMake(-20, -20));
		}
		usleep(900000);
		printf("  after leaving: %s\n", above(t.pid).UTF8String);
	}
}

// Open and save panels, whose contents another process draws.
static void panels(void) {
	App *t = g_target;
	id app = CFBridgingRelease(AXUIElementCreateApplication(t.pid));
	for (int kind = 0; kind < 2; kind++) {
		__block App *service = nil, *host = nil;
		id (^open)(void) = ^id {
			rest();
			activate(t);
			key(t, kind ? 31 : 1, kCGEventFlagMaskCommand);
			usleep(2500000);
			id w = ax_get(app, @"AXFocusedWindow");
			uint32_t n = 0;
			AXError (*numberOf)(AXUIElementRef, uint32_t *) = dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
			if (w) numberOf((__bridge AXUIElementRef)w, &n);
			const CGRect f = frame_of(n);
			host = [App new];
			host.pid = t.pid;
			host.window = n;
			service = nil;
			for (NSDictionary *o in CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID))) {
				CGRect r;
				CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)o[(__bridge NSString *)kCGWindowBounds], &r);
				const pid_t p = [o[(__bridge NSString *)kCGWindowOwnerPID] intValue];
				char path[4096] = { 0 };
				proc_pidpath(p, path, sizeof(path));
				if (!strstr(path, "openAndSavePanelService")) continue;
				printf("    window %s of %s (%d), %.0fx%.0f at %.0f,%.0f layer %s%s\n", [o[(__bridge NSString *)kCGWindowNumber] description].UTF8String,
				       [o[(__bridge NSString *)kCGWindowOwnerName] description].UTF8String, p, r.size.width, r.size.height, r.origin.x, r.origin.y,
				       [o[(__bridge NSString *)kCGWindowLayer] description].UTF8String, CGRectEqualToRect(r, f) ? ", just over it" : "");
				if (!CGRectEqualToRect(r, f)) continue;
				service = [App new];
				service.pid = p;
				service.window = [o[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
			}
			id focus = ax_get(app, @"AXFocusedUIElement");
			pid_t owner = 0;
			if (focus) AXUIElementGetPid((__bridge AXUIElementRef)focus, &owner);
			printf("    its window: %s, identifier %s; keys go to %d\n", [ax_get(w, @"AXSubrole") description].UTF8String,
			       [ax_get(w, @"AXIdentifier") description].UTF8String, key_pid());
			printf("%s panel: window %u, %.0fx%.0f; focused %s '%s' of process %d\n", kind ? "open" : "save", n, f.size.width, f.size.height,
			       [ax_get(focus, @"AXRole") description].UTF8String, [ax_get(focus, @"AXValue") description].UTF8String, owner);
			result("  opened", NO);
			return w;
		};
		void (^typed)(const char *, App *) = ^(const char *what, App *to) {
			if (!to) return;
			rest();
			key(to, 0, 0);
			key(to, 11, 0);
			usleep(200000);
			id focus = ax_get(app, @"AXFocusedUIElement");
			printf("  the field says '%s'\n", [ax_get(focus, @"AXValue") description].UTF8String);
			result(what, NO);
		};
		id w = open();
		typed("  a, b to the app", t);
		typed("  a, b to the service", service);
		if (service) {
			record(service, service.window, 0x0d, 1);
			record(service, service.window, 1, 0);
			record(service, service.window, 2, 0);
			typed("  a, b to the service, told that it is active", service);
		}
		for (int way = 0; way < 7; way++) {
			App *to = way == 0 || way == 3 ? host : way == 1 || way == 4 || way == 6 ? service : nil;
			if (way == 2 || way == 5) {
				if (!service) continue;
				to = [App new];
				to.pid = service.pid;
				to.window = host.window;
			}
			if (!to) continue;
			if (![ax_get(app, @"AXFocusedWindow") isEqual:w] || !w) w = open();
			const char *const whom[] = { "to the app", "to the service, in its window", "to the service, in the app's window" };
			rest();
			if (way < 3) key(to, 53, 0);
			else {
				id cancel = ax_find(w, @"AXButton", @"Cancel", 8);
				CGRect f = { { 0 } };
				id p = ax_get(cancel, @"AXPosition"), z = ax_get(cancel, @"AXSize");
				if (p) AXValueGetValue((__bridge AXValueRef)p, kAXValueTypeCGPoint, &f.origin);
				if (z) AXValueGetValue((__bridge AXValueRef)z, kAXValueTypeCGSize, &f.size);
				const CGRect h = frame_of(host.window);
				pid_t owner = 0;
				if (cancel) AXUIElementGetPid((__bridge AXUIElementRef)cancel, &owner);
				printf("  Cancel: %.0fx%.0f at %.0f,%.0f of process %d\n", f.size.width, f.size.height, f.origin.x - h.origin.x, f.origin.y - h.origin.y, owner);
				if (way == 6) {
					record(to, to.window, 0x0d, 1);
					record(to, to.window, 1, 0);
					record(to, to.window, 2, 0);
					usleep(400000);
				}
				press(to, to.window, CGPointMake(CGRectGetMidX(f) - h.origin.x, CGRectGetMidY(f) - h.origin.y), 0, 1);
			}
			usleep(900000);
			result([NSString stringWithFormat:@"  %s %s", way < 3 ? "Escape" : "a click on Cancel", way == 6 ? "to the service, told that it is active" : whom[way % 3]].UTF8String, NO);
		}
		if ([ax_get(app, @"AXFocusedWindow") isEqual:w]) {
			id cancel = ax_find(w, @"AXButton", @"Cancel", 8);
			if (cancel) AXUIElementPerformAction((__bridge AXUIElementRef)cancel, kAXPressAction);
			usleep(900000);
			result("  Cancel by accessibility", NO);
		}
	}
	record(t, t.window, 0x0d, 2);
}

static int ax_set(id el, CFStringRef name, CFTypeRef value) {
	return el && value ? AXUIElementSetAttributeValue((__bridge AXUIElementRef)el, name, value) : -1;
}

static int ax_raise(id el) {
	return el ? AXUIElementPerformAction((__bridge AXUIElementRef)el, kAXRaiseAction) : -1;
}

static void switching(void) {
	App *t = g_target;
	const uint32_t one = t.window, two = [t.layout[@"second"] unsignedIntValue];
	id app = CFBridgingRelease(AXUIElementCreateApplication(t.pid));
	__block uint32_t from = one, to = two;
	void (^turn)(void) = ^{
		const uint32_t x = from;
		from = to;
		to = x;
		id w = ax_get(app, @"AXFocusedWindow");
		uint32_t n = 0;
		AXError (*numberOf)(AXUIElementRef, uint32_t *) = dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
		if (w && numberOf) numberOf((__bridge AXUIElementRef)w, &n);
		printf("    now %s is focused\n", n == one ? "the first" : n == two ? "the second" : "neither");
		from = n == two ? two : one;
		to = n == two ? one : two;
	};
	trial("told active, first key", ^{
		activate(t);
	});
	turn();
	void (^way)(const char *, void (^)(void)) = ^(const char *what, void (^block)(void)) {
		for (int i = 0; i < 2; i++) {
			trial([NSString stringWithFormat:@"to the %s: %s", to == one ? "first" : "second", what].UTF8String, block);
			turn();
		}
	};
	way("told key", ^{
		record(t, to, 1, 0);
		record(t, to, 2, 0);
	});
	way("told active with it", ^{
		record(t, to, 0x0d, 1);
	});
	way("told active with it, then key", ^{
		record(t, to, 0x0d, 1);
		record(t, to, 1, 0);
		record(t, to, 2, 0);
	});
	way("told inactive, active, key at once", ^{
		record(t, from, 0x0d, 2);
		record(t, to, 0x0d, 1);
		record(t, to, 1, 0);
		record(t, to, 2, 0);
	});
	way("told inactive, 40 ms, active, key", ^{
		record(t, from, 0x0d, 2);
		usleep(40000);
		record(t, to, 0x0d, 1);
		record(t, to, 1, 0);
		record(t, to, 2, 0);
	});
	way("AXMain", ^{
		printf("  (%d)\n", ax_set(ax_window(t, to), kAXMainAttribute, kCFBooleanTrue));
	});
	way("AXFocused", ^{
		printf("  (%d)\n", ax_set(ax_window(t, to), kAXFocusedAttribute, kCFBooleanTrue));
	});
	way("the app's AXFocusedWindow", ^{
		printf("  (%d)\n", ax_set(app, kAXFocusedWindowAttribute, (__bridge CFTypeRef)ax_window(t, to)));
	});
	way("AXRaise", ^{
		printf("  (%d)\n", ax_raise(ax_window(t, to)));
	});
	way("a click", ^{
		press(t, to, to == one ? centre(t, @"field") : CGPointMake(150, 70), 0, 1);
	});
	record(t, t.window, 0x0d, 2);
}

static void held(void) {
	App *t = g_target;
	NSArray *s = t.layout[@"slider"], *x = t.layout[@"text"];
	const CGPoint knob = CGPointMake([s[0] doubleValue] + 12, centre(t, @"slider").y);
	const CGPoint bar = CGPointMake([x[0] doubleValue] + [x[2] doubleValue] - 8, [x[1] doubleValue] + 12);
	const CGPoint divider = centre(t, @"divider");
	const CGRect f = frame_of(t.window);
	for (NSString *part in @[ @"slider", @"divider" ]) {
		const CGPoint c = centre(t, part);
		id el = ax_at(CGPointMake(f.origin.x + c.x, f.origin.y + c.y));
		printf("%s at %.0f,%.0f: %s, value %s of %s to %s, %s\n", part.UTF8String, c.x, c.y, [ax_get(el, @"AXRole") description].UTF8String,
		       [ax_get(el, @"AXValue") description].UTF8String, [ax_get(el, @"AXMinValue") description].UTF8String,
		       [ax_get(el, @"AXMaxValue") description].UTF8String, [ax_get(el, @"AXOrientation") description].UTF8String);
		rest();
		const double now = [ax_get(el, @"AXValue") doubleValue];
		const int e = ax_set(el, kAXValueAttribute, (__bridge CFTypeRef) @(now + 20));
		result([NSString stringWithFormat:@"  20 more by accessibility (%d)", e].UTF8String, NO);
		ax_set(el, kAXValueAttribute, (__bridge CFTypeRef) @(now));
	}
	rest();
	activate(t);
	result("told active", NO);
	for (int how = 0; how < 3; how++) {
		printf("==== %s\n", how == 0 ? "to the app" : how == 1 ? "to the app, the button held at the HID level" : "by the HID tap");
		void (^go)(const char *, CGPoint, CGPoint) = ^(const char *what, CGPoint from, CGPoint to) {
			rest();
			if (how == 1) hold(YES);
			if (how == 2) hid(^{ drag(t, from, to); });
			else drag(t, from, to);
			if (how == 1) hold(NO);
			result(what, NO);
			drag(t, to, from);
			usleep(300000);
		};
		go("slider", knob, centre(t, @"slider"));
		go("scroll bar", bar, CGPointMake(bar.x, bar.y + 60));
		go("split view", divider, CGPointMake(divider.x + 40, divider.y));
		go("always", CGPointMake(centre(t, @"always").x - 40, centre(t, @"always").y), centre(t, @"always"));
		go("drag and drop", centre(t, @"source"), centre(t, @"drop"));
	}
	record(t, t.window, 0x0d, 2);
}

static void parts(void) {
	App *t = g_target;
	const CGPoint sui = CGPointMake([t.layout[@"sui"][0] doubleValue], [t.layout[@"sui"][1] doubleValue]);
	const CGPoint txt = CGPointMake([t.layout[@"text"][0] doubleValue], [t.layout[@"text"][1] doubleValue]);
	const CGPoint always = centre(t, @"always"), whenkey = centre(t, @"whenkey");
	for (int active = 0; active <= 1; active++) {
		printf("==== the target %s\n", active ? "told that it is active and key" : "left inactive");
		rest();
		if (active) activate(t);
		else record(t, t.window, 0x0d, 2);
		result("to begin", NO);
		trial("move over 'always'", ^{ for (int i = 0; i < 4; i++) move(t, CGPointMake(always.x + i * 5, always.y)); });
		trial("move over 'whenkey'", ^{ for (int i = 0; i < 4; i++) move(t, CGPointMake(whenkey.x + i * 5, whenkey.y)); });
		trial("move over SwiftUI's", ^{ for (int i = 0; i < 4; i++) move(t, CGPointMake(sui.x + 130 + i * 5, sui.y + 12)); });
		trial("click button", ^{ press(t, t.window, centre(t, @"button"), 0, 1); });
		trial("right click", ^{ press(t, t.window, always, 1, 1); });
		trial("middle click", ^{ press(t, t.window, always, 2, 1); });
		trial("drag", ^{ drag(t, CGPointMake(always.x - 40, always.y), always); });
		trial("slider", ^{ drag(t, CGPointMake([t.layout[@"slider"][0] doubleValue] + 12, centre(t, @"slider").y), centre(t, @"slider")); });
		trial("click in text", ^{ press(t, t.window, CGPointMake(txt.x + 30, txt.y + 40), 0, 1); });
		trial("double click in text", ^{ press(t, t.window, CGPointMake(txt.x + 60, txt.y + 40), 0, 2); });
		trial("select by dragging", ^{ drag(t, CGPointMake(txt.x + 20, txt.y + 20), CGPointMake(txt.x + 120, txt.y + 80)); });
		trial("scroll text", ^{ scroll(t, centre(t, @"text")); });
		trial("scroll 'always'", ^{ scroll(t, always); });
		trial("SwiftUI button", ^{ press(t, t.window, CGPointMake(sui.x + 40, sui.y + 12), 0, 1); });
		trial("SwiftUI drag", ^{ drag(t, CGPointMake(sui.x + 125, sui.y + 12), CGPointMake(sui.x + 175, sui.y + 12)); });
		trial("SwiftUI scroll", ^{ scroll(t, CGPointMake(sui.x + 60, sui.y + 90)); });
		trial("SwiftUI text field", ^{
			press(t, t.window, CGPointMake(sui.x + 60, sui.y + 42), 0, 1);
			usleep(100000);
			key(t, 0, 0);
		});
		trial("click field and type a", ^{
			press(t, t.window, centre(t, @"field"), 0, 1);
			usleep(100000);
			key(t, 0, 0);
		});
		menu_trial("pop-up menu", ^{ press(t, t.window, centre(t, @"popup"), 0, 1); }, 2);
		menu_trial("context menu", ^{ press(t, t.window, centre(t, @"menued"), 1, 1); }, 2);
		menu_trial("SwiftUI context menu", ^{ press(t, t.window, CGPointMake(sui.x + 220, sui.y + 12), 1, 1); }, 0);
		trial("drag and drop", ^{
			drag(t, centre(t, @"source"), centre(t, @"drop"));
			usleep(800000);
		});
	}
	record(t, t.window, 0x0d, 2);
}

static void keys(void) {
	App *t = g_target;
	for (int active = 0; active <= 1; active++) {
		for (route r = PID; r <= SKY; r++) {
			printf("==== keys by %s, the target %s\n", routes[r], active ? "told that it is active and key" : "inactive");
			g_route = r;
			rest();
			if (active) activate(t);
			else record(t, t.window, 0x0d, 2);
			press(t, t.window, centre(t, @"field"), 0, 1);
			result("click in the field", NO);
			trial("a, shift b", ^{ key(t, 0, 0); key(t, 11, kCGEventFlagMaskShift); });
			trial("option-e, e", ^{ key(t, 14, kCGEventFlagMaskAlternate); key(t, 14, 0); });
			trial("text", ^{ text(t, @"h\u00e9llo"); });
			trial("left, z", ^{ key(t, 123, kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn); key(t, 6, 0); });
			trial("command-a, w", ^{ key(t, 0, kCGEventFlagMaskCommand); key(t, 13, 0); });
			trial("command-j (a menu's)", ^{ key(t, 38, kCGEventFlagMaskCommand); });
			trial("backspace, tab", ^{ key(t, 51, 0); key(t, 48, 0); });
		}
	}
	record(t, t.window, 0x0d, 2);
}

static void times(const char *what, NSMutableArray<NSNumber *> *d) {
	[d sortUsingSelector:@selector(compare:)];
	if (d.count) printf("%-40s %3lu came, ms: p50 %.2f p95 %.2f max %.2f\n", what, (unsigned long)d.count, d[d.count / 2].doubleValue, d[d.count * 95 / 100].doubleValue, d.lastObject.doubleValue);
	else printf("%-40s none came\n", what);
	fflush(stdout);
}

static void latency(void) {
	App *t = g_target;
	const CGPoint p = centre(t, @"always");
	static const route tried[] = { HID, PID, SKY };
	for (int round = 0; round < 2; round++) {
		for (int i = 0; i < 3; i++) {
			g_route = tried[i];
			for (int kind = 0; kind < 2; kind++) {
				rest();
				if (g_route == HID) press(t, t.window, p, 0, 1);
				usleep(300000);
				fresh(t, NO);
				NSMutableArray<NSNumber *> *sent = [NSMutableArray array];
				for (int n = 0; n < 60; n++) {
					[sent addObject:@(kind ? wheel(t, p, -3, 0, 0) : mouse_in(t, t.window, n % 2 ? kCGEventLeftMouseUp : kCGEventLeftMouseDown, p, 0, 1))];
					usleep(16000);
				}
				usleep(300000);
				NSMutableArray *d = [NSMutableArray array];
				NSUInteger at = 0;
				for (NSString *line in fresh(t, YES)) {
					NSArray *w = [line componentsSeparatedByString:@" "];
					if (kind ? ![w[1] isEqual:@"always.scroll"] : !([w[1] isEqual:@"always.down"] || [w[1] isEqual:@"always.up"])) continue;
					if (at < sent.count) [d addObject:@(([w[0] longLongValue] - sent[at++].longLongValue) / 1e6)];
				}
				times([NSString stringWithFormat:@"%s, %s", routes[g_route], kind ? "scrolls" : "clicks"].UTF8String, d);
			}
		}
	}
}

// ---- Browsers ----

static uint32_t main_window(pid_t pid) {
	NSArray *l = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
	for (NSDictionary *w in l) {
		CGRect r;
		CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString *)kCGWindowBounds], &r);
		if ([w[(__bridge NSString *)kCGWindowOwnerPID] intValue] == pid && [w[(__bridge NSString *)kCGWindowLayer] intValue] == 0 && r.size.height > 300)
			return [w[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
	}
	return 0;
}

static void browser(NSString *bundle) {
	g_target = load(@"page");
	NSRunningApplication *app = [NSRunningApplication runningApplicationsWithBundleIdentifier:bundle].firstObject;
	g_target.pid = app.processIdentifier;
	g_target.window = main_window(g_target.pid);
	const CGRect f = frame_of(g_target.window);
	const double y = f.size.height - [g_target.layout[@"inner"][1] doubleValue];
	printf("%s: pid %d window %u %gx%g at %g,%g; the page begins at %g\n", bundle.UTF8String, g_target.pid, g_target.window, f.size.width, f.size.height, f.origin.x, f.origin.y, y);
	NSMutableDictionary *l = [g_target.layout mutableCopy];
	for (NSString *k in @[ @"pad", @"text", @"in", @"scroll", @"drag", @"drop", @"sel", @"link" ])
		l[k] = @[ l[k][0], @([l[k][1] doubleValue] + y), l[k][2], l[k][3] ];
	g_target.layout = l;
	App *t = g_target;
	const CGPoint txt = CGPointMake([l[@"text"][0] doubleValue], [l[@"text"][1] doubleValue]);
	const CGPoint pad = centre(t, @"pad");
	for (int active = 0; active <= 1; active++) {
		printf("==== %s %s\n", bundle.UTF8String, active ? "told that it is active and key" : "left inactive");
		rest();
		if (active) activate(t);
		else record(t, t.window, 0x0d, 2);
		result("to begin", NO);
		trial("move over the pad and the link", ^{
			for (int i = 0; i < 4; i++) move(t, CGPointMake(pad.x + 5 * i, pad.y));
			move(t, centre(t, @"link"));
		});
		trial("click", ^{ press(t, t.window, pad, 0, 1); });
		trial("move, then click", ^{ move(t, pad); press(t, t.window, pad, 0, 1); });
		trial("double click a word", ^{ press(t, t.window, CGPointMake(txt.x + 70, txt.y + 12), 0, 2); });
		trial("select by dragging", ^{ drag(t, CGPointMake(txt.x + 5, txt.y + 12), CGPointMake(txt.x + 160, txt.y + 36)); });
		trial("right click", ^{ press(t, t.window, pad, 1, 1); });
		trial("middle click", ^{ press(t, t.window, pad, 2, 1); });
		trial("scroll the page", ^{ scroll(t, CGPointMake(txt.x + 300, txt.y + 60)); });
		trial("scroll inside", ^{ scroll(t, CGPointMake(centre(t, @"scroll").x, centre(t, @"scroll").y - 60)); });
		trial("scroll back", ^{ for (int i = 0; i < 6; i++) wheel(t, CGPointMake(txt.x + 300, txt.y + 60), 100, 0, 0), usleep(30000); usleep(300000); });
		trial("click the field, type a b", ^{
			press(t, t.window, centre(t, @"in"), 0, 1);
			usleep(150000);
			key(t, 0, 0);
			key(t, 11, 0);
		});
		trial("command-a", ^{ key(t, 0, kCGEventFlagMaskCommand); });
		trial("drag and drop", ^{ drag(t, centre(t, @"drag"), centre(t, @"drop")); usleep(800000); });
		menu_trial("a list", ^{ press(t, t.window, centre(t, @"sel"), 0, 1); }, 1);
	}
	record(t, t.window, 0x0d, 2);
}

static void collect(id el, NSString *role, int depth, NSMutableArray *into) {
	if ([ax_get(el, @"AXRole") isEqual:role]) [into addObject:el];
	if (depth == 0) return;
	for (id child in ax_get(el, @"AXChildren")) collect(child, role, depth - 1, into);
}

static CGRect ax_frame(id el) {
	CGRect f = { { 0 } };
	id p = ax_get(el, @"AXPosition"), z = ax_get(el, @"AXSize");
	if (p) AXValueGetValue((__bridge AXValueRef)p, kAXValueTypeCGPoint, &f.origin);
	if (z) AXValueGetValue((__bridge AXValueRef)z, kAXValueTypeCGSize, &f.size);
	return f;
}

// System Settings, whose panes other processes draw.
static void settings(void) {
	[NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.systempreferences.GeneralSettings"]];
	sleep(9);
	App *t = [App new];
	t.pid = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.systempreferences"].firstObject.processIdentifier;
	t.window = main_window(t.pid);
	g_target = t;
	id w = ax_window(t, t.window);
	CGPoint corner = { 20, 30 };
	id where = CFBridgingRelease(AXValueCreate(kAXValueTypeCGPoint, &corner));
	AXUIElementSetAttributeValue((__bridge AXUIElementRef)w, kAXPositionAttribute, (__bridge CFTypeRef)where);
	usleep(500000);
	void (^behind)(void) = ^{
		[[NSRunningApplication runningApplicationWithProcessIdentifier:g_front.pid] activateWithOptions:NSApplicationActivateAllWindows];
		usleep(700000);
	};
	behind();
	const CGRect f = frame_of(t.window);
	printf("System Settings: pid %d window %u %gx%g at %g,%g\n", t.pid, t.window, f.size.width, f.size.height, f.origin.x, f.origin.y);
	__block BOOL told = NO;
	App *(^drawer)(void) = ^App * {
		pid_t (*responsible)(pid_t) = dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid");
		App *found = nil;
		for (NSDictionary *o in CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID))) {
			CGRect r;
			CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)o[(__bridge NSString *)kCGWindowBounds], &r);
			const pid_t p = [o[(__bridge NSString *)kCGWindowOwnerPID] intValue];
			char path[4096] = { 0 };
			proc_pidpath(p, path, sizeof(path));
			if (p == t.pid || !strstr(path, ".appex")) continue;
			if (!told)
				printf("  window %s of %d %s, for %d, %.0fx%.0f at %.0f,%.0f layer %s, alpha %s\n", [o[(__bridge NSString *)kCGWindowNumber] description].UTF8String, p,
				       strrchr(path, '/') ?: "", responsible ? responsible(p) : -1, r.size.width, r.size.height, r.origin.x, r.origin.y,
				       [o[(__bridge NSString *)kCGWindowLayer] description].UTF8String, [o[(__bridge NSString *)kCGWindowAlpha] description].UTF8String);
			if (found || r.size.height < 200) continue;
			found = [App new];
			found.pid = p;
			found.window = [o[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
		}
		told = YES;
		return found;
	};
	NSString *(^state)(void) = ^NSString * {
		NSMutableArray *bars = [NSMutableArray array], *seen = [NSMutableArray array];
		collect(w, @"AXScrollBar", 9, bars);
		for (id b in bars) [seen addObject:[NSString stringWithFormat:@"%.3f", [ax_get(b, @"AXValue") doubleValue]]];
		return [NSString stringWithFormat:@"'%@' scrolled %@", ax_get(w, @"AXTitle"), [seen componentsJoinedByString:@" "]];
	};
	printf("to begin: %s\n", state().UTF8String);
	const CGPoint pane = CGPointMake(f.size.width * 0.6, f.size.height * 0.6), list = CGPointMake(90, f.size.height * 0.6);
	for (int i = 0; i < 2; i++) {
		const CGPoint p = i ? list : pane;
		id el = ax_at(CGPointMake(f.origin.x + p.x, f.origin.y + p.y));
		pid_t owner = 0;
		if (el) AXUIElementGetPid((__bridge AXUIElementRef)el, &owner);
		char path[4096] = { 0 };
		proc_pidpath(owner, path, sizeof(path));
		printf("%s: %s of %d %s\n", i ? "the list" : "the pane", [ax_get(el, @"AXRole") description].UTF8String, owner, path);
	}
	void (^try)(const char *, void (^)(void)) = ^(const char *what, void (^block)(void)) {
		rest();
		NSString *before = state();
		block();
		usleep(500000);
		NSString *after = state();
		printf("    %s%s\n", after.UTF8String, [before isEqual:after] ? " (NOTHING)" : "");
		result(what, NO);
	};
	void (^again)(BOOL) = ^(BOOL active) {
		[NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.systempreferences.GeneralSettings"]];
		sleep(4);
		behind();
		rest();
		if (active) activate(t);
		told = NO;
	};
	again(NO);
	App *drawn = drawer();
	if (drawn) {
		const CGPoint in = CGPointMake(250, 380);
		try("  scroll the pane, sent to the app", ^{ scroll(t, pane); });
		try("  scroll the pane, sent to its own process", ^{ scroll(drawn, in); });
		try("  scroll up", ^{ for (int i = 0; i < 12; i++) wheel(drawn, in, 100, 0, 0), usleep(30000); });
		try("  scroll the list, sent to the app", ^{ scroll(t, list); });
	}
	NSString *(^shown)(void) = ^NSString * {
		NSMutableArray *names = [NSMutableArray array];
		__block void (^walk)(id, int);
		void (^step)(id, int) = ^(id el, int depth) {
			for (NSString *a in @[ @"AXTitle", @"AXDescription", @"AXValue", @"AXIdentifier" ]) {
				id v = ax_get(el, a);
				if ([v isKindOfClass:NSString.class] && [v length] && ax_frame(el).origin.x > f.origin.x + 200)
					[names addObject:[NSString stringWithFormat:@"%@ %@", [[ax_get(el, @"AXRole") description] substringFromIndex:2], v]];
			}
			if (depth > 0)
				for (id child in ax_get(el, @"AXChildren")) walk(child, depth - 1);
		};
		walk = step;
		walk(w, 14);
		walk = nil;
		return [[names componentsJoinedByString:@"; "] substringToIndex:MIN((NSUInteger)500, [names componentsJoinedByString:@"; "].length)];
	};
	const char *const kinds[] = { "a click, the app told long before that it is active", "told just then", "told 100 ms before", "told 300 ms before",
		"never told", "told long before, up at once", "two clicks, told just then", "by the pointer, in front for long", "by the pointer, in front just then" };
	for (int kind = 0; kind < 9; kind++) {
		record(t, t.window, 0x0d, 2);
		const BOOL before = kind == 0 || kind == 5;
		again(before);
		usleep(300000);
		App *d = drawer();
		if (!d) break;
		const CGPoint at = CGPointMake(213, 250);
		NSString *was = shown();
		if (kind == 0) printf("  the pane: %s\n", was.UTF8String);
		if (kind == 1 || kind == 2 || kind == 3 || kind == 6) activate(t);
		if (kind == 2) usleep(100000);
		if (kind == 3) usleep(300000);
		if (kind >= 7) {
			[[NSRunningApplication runningApplicationWithProcessIdentifier:t.pid] activateWithOptions:NSApplicationActivateAllWindows];
			usleep(kind == 7 ? 700000 : 20000);
			hid(^{ press(d, d.window, at, 0, 1); });
		} else if (kind == 5) {
			mouse_in(d, d.window, kCGEventLeftMouseDown, at, 0, 1);
			mouse_in(d, d.window, kCGEventLeftMouseUp, at, 0, 1);
		} else press(d, d.window, at, 0, 1);
		if (kind == 6) usleep(700000), press(d, d.window, at, 0, 1);
		usleep(3000000);
		NSString *after = shown();
		printf("%s: %s\n", kinds[kind], [was isEqual:after] ? "NOTHING" : [@"opened " stringByAppendingString:[after substringToIndex:MIN((NSUInteger)120, after.length)]].UTF8String);
		result("  and", NO);
	}
}

// How a row that is clicked looks changed: a coarse picture of the window.
static NSData *look(uint32_t window) {
	NSString *file = [g_dir stringByAppendingPathComponent:@"look.png"];
	NSTask *task = [NSTask launchedTaskWithLaunchPath:@"/usr/sbin/screencapture" arguments:@[ @"-x", @"-o", @"-l", @(window).stringValue, file ]];
	[task waitUntilExit];
	NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithContentsOfFile:file];
	NSMutableData *d = [NSMutableData data];
	for (int x = 35; rep && x < 95; x++)
		for (int y = 20; y < 95; y += 2) {
			const uint8_t v = (uint8_t)([rep colorAtX:rep.pixelsWide * x / 100 y:rep.pixelsHigh * y / 100].greenComponent * 255);
			[d appendBytes:&v length:1];
		}
	return d;
}

static int differs(NSData *a, NSData *b) {
	if (!a.length || a.length != b.length) return -1;
	int n = 0;
	for (NSUInteger i = 0; i < a.length; i++) n += abs(((const uint8_t *)a.bytes)[i] - ((const uint8_t *)b.bytes)[i]) > 12;
	return n;
}

// Clicks on a row of a pane of System Settings, again and again.
static void rows(void) {
	NSURL *general = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.systempreferences.GeneralSettings"];
	[NSWorkspace.sharedWorkspace openURL:general];
	sleep(8);
	App *t = [App new];
	t.pid = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.systempreferences"].firstObject.processIdentifier;
	t.window = main_window(t.pid);
	g_target = t;
	const char *const kinds[] = { "scrolled", "moved", "scrolled, moved", "scrolled with phases, moved", "scrolled, moved for a second", "scrolled, moved, by the pointer" };
	int came[6] = { 0 }, tried[6] = { 0 };
	const uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	for (int n = 0; clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start < 260 * NSEC_PER_SEC; n++) {
		const int kind = n % 6;
		[NSWorkspace.sharedWorkspace openURL:general];
		usleep(2000000);
		[[NSRunningApplication runningApplicationWithProcessIdentifier:g_front.pid] activateWithOptions:NSApplicationActivateAllWindows];
		usleep(700000);
		const CGRect f = frame_of(t.window);
		App *d = nil;
		int panes = 0;
		for (NSDictionary *o in CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID))) {
			CGRect r;
			CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)o[(__bridge NSString *)kCGWindowBounds], &r);
			char path[4096] = { 0 };
			const pid_t p = [o[(__bridge NSString *)kCGWindowOwnerPID] intValue];
			proc_pidpath(p, path, sizeof(path));
			if (!strstr(path, ".appex/") || !CGRectContainsRect(f, r) || r.size.height < 200) continue;
			panes++;
			if (d) continue;
			d = [App new];
			d.pid = p;
			d.window = [o[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
		}
		if (!d) { printf("no pane\n"); continue; }
		const CGRect g = frame_of(d.window);
		rest();
		const uint64_t told = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
		if (kind < 5) activate(t);
		else [[NSRunningApplication runningApplicationWithProcessIdentifier:t.pid] activateWithOptions:NSApplicationActivateAllWindows];
		usleep(1000000);
		const CGPoint at = CGPointMake(f.origin.x + f.size.width * 0.6 - g.origin.x, 250);
		__block NSData *was = nil;
		void (^all)(void) = ^{
			if (kind != 1)
				for (int i = 0; i < 8; i++) wheel(d, CGPointMake(at.x, 370), 200, kind == 3 ? (i == 0 ? 1 : i == 7 ? 4 : 2) : 0, 0), usleep(50000);
			usleep(1500000);
			if (kind)
				for (int i = 0; i < (kind == 4 ? 30 : 1); i++) move(d, CGPointMake(at.x - (kind == 4 ? 30 - i : 0), at.y)), usleep(20000);
			usleep(300000);
			was = look(t.window);
			g_time = NSEC_PER_SEC;
			mouse_in(d, d.window, kCGEventLeftMouseDown, at, 0, 1);
			usleep(80000);
			g_time += 80 * NSEC_PER_MSEC;
			mouse_in(d, d.window, kCGEventLeftMouseUp, at, 0, 1);
			g_time = 0;
		};
		if (kind == 5) hid(all);
		else all();
		usleep(2500000);
		const int other = differs(was, look(t.window));
		tried[kind]++;
		came[kind] += other > 100;
		printf("%s (pane %u of %d, %.0fx%.0f, %d panes, %.1f s): %s, %d points changed\n", kinds[kind], d.window, d.pid, g.size.width, g.size.height, panes,
		       (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - told) / 1e9, other > 100 ? "opened" : "NOTHING", other);
		result("  and", NO);
	}
	for (int i = 0; i < 6; i++) printf("== %s: %d of %d\n", kinds[i], came[i], tried[i]);
	fflush(stdout);
}

// The first click in a pane of a System Settings that has just been opened.
static void firsts(void) {
	NSURL *general = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.systempreferences.GeneralSettings"];
	const char *const kinds[] = { "straight to the pane", "by the pointer", "the pane told that it is active too", "moved over it for a second", "6 s later" };
	int came[5] = { 0 }, tried[5] = { 0 };
	const uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	for (int n = 0; clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start < 290 * NSEC_PER_SEC; n++) {
		const int kind = n % 5;
		for (NSRunningApplication *old in [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.systempreferences"]) [old terminate];
		usleep(1500000);
		[NSWorkspace.sharedWorkspace openURL:general];
		App *t = [App new], *d = nil;
		CGRect f = CGRectZero;
		for (int i = 0; i < 40 && !d; i++) {
			usleep(250000);
			spin(0.01);
			t.pid = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.systempreferences"].firstObject.processIdentifier;
			t.window = t.pid ? main_window(t.pid) : 0;
			if (!t.window) continue;
			f = frame_of(t.window);
			for (NSDictionary *o in CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID))) {
				CGRect r;
				CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)o[(__bridge NSString *)kCGWindowBounds], &r);
				char path[4096] = { 0 };
				const pid_t p = [o[(__bridge NSString *)kCGWindowOwnerPID] intValue];
				proc_pidpath(p, path, sizeof(path));
				if (d || !strstr(path, ".appex/") || !CGRectContainsRect(f, r) || r.size.height < 200) continue;
				d = [App new];
				d.pid = p;
				d.window = [o[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
			}
		}
		if (!d) { printf("no pane\n"); continue; }
		g_target = t;
		usleep(2000000);
		[[NSRunningApplication runningApplicationWithProcessIdentifier:g_front.pid] activateWithOptions:NSApplicationActivateAllWindows];
		usleep(kind == 4 ? 6000000 : 700000);
		rest();
		const CGRect g = frame_of(d.window);
		const CGPoint at = CGPointMake(f.origin.x + f.size.width * 0.6 - g.origin.x, 250);
		if (kind == 1) [[NSRunningApplication runningApplicationWithProcessIdentifier:t.pid] activateWithOptions:NSApplicationActivateAllWindows];
		else activate(t);
		if (kind == 2) activate(d);
		usleep(600000);
		void (^all)(void) = ^{
			for (int i = 0; kind == 3 && i < 30; i++) move(d, CGPointMake(at.x - 30 + i, at.y)), usleep(12000);
			move(d, at);
			usleep(200000);
			g_time = NSEC_PER_SEC;
			mouse_in(d, d.window, kCGEventLeftMouseDown, at, 0, 1);
			usleep(80000);
			g_time += 80 * NSEC_PER_MSEC;
			mouse_in(d, d.window, kCGEventLeftMouseUp, at, 0, 1);
			g_time = 0;
		};
		int opened = 0;
		for (int click = 1; click <= 3 && !opened; click++) {
			NSData *was = look(t.window);
			if (kind == 1) hid(all);
			else all();
			usleep(2000000);
			if (differs(was, look(t.window)) > 100) opened = click;
		}
		tried[kind]++;
		came[kind] += opened == 1;
		printf("%s: %s\n", kinds[kind], opened == 1 ? "opened" : opened == 2 ? "opened by the 2nd click" : opened ? "opened by the 3rd click" : "NOTHING");
		result("  and", NO);
	}
	for (int i = 0; i < 5; i++) printf("== first click, %s: %d of %d\n", kinds[i], came[i], tried[i]);
	fflush(stdout);
}

int main(int argc, char **argv) {
	@autoreleasepool {
		if (argc < 3) return 2;
		NSString *mode = @(argv[1]);
		g_dir = @(argv[argc - 1]);
		g_source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
		CGEventSourceSetLocalEventsSuppressionInterval(g_source, 0);
		g_front = load(@"front");
		if (![mode isEqual:@"browser"]) g_target = load(@"target");
		printf("trusted %d, target pid %d, front pid %d\n", AXIsProcessTrusted(), g_target.pid, g_front.pid);
		if ([mode isEqual:@"ways"]) ways();
		else if ([mode isEqual:@"states"]) states();
		else if ([mode isEqual:@"parts"]) parts();
		else if ([mode isEqual:@"keys"]) keys();
		else if ([mode isEqual:@"menus"]) menus();
		else if ([mode isEqual:@"hover"]) hover();
		else if ([mode isEqual:@"tips"]) tips();
		else if ([mode isEqual:@"regions"]) regions();
		else if ([mode isEqual:@"held"]) held();
		else if ([mode isEqual:@"switching"]) switching();
		else if ([mode isEqual:@"raising"]) raising();
		else if ([mode isEqual:@"panels"]) panels();
		else if ([mode isEqual:@"settings"]) settings();
		else if ([mode isEqual:@"rows"]) rows();
		else if ([mode isEqual:@"firsts"]) firsts();
		else if ([mode isEqual:@"latency"]) latency();
		else if ([mode isEqual:@"browser"]) browser(@(argv[2]));
	}
	return 0;
}
