// macrdp: one app's windows, each on its own. See remoteapps.h.

#import "remoteapps.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>

#include <dlfcn.h>
#include <libproc.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>

#import "appaudio.h"
#import "cursor.h"
#import "direct.h"
#include "encoder.h"
#import "guide.h"
#include "input.h"
#include "log.h"
#import "slider.h"
#import "vdisplay.h"
#import "windowstream.h"

enum
{
	// viewer -> macrdp
	MSG_KEY = 7,
	MSG_TEXT = 8,
	MSG_RELEASE_ALL = 11,
	MSG_APP_OPEN = 32,
	MSG_WINDOW_FOCUS = 33,
	MSG_WINDOW_SIZE = 34,
	MSG_WINDOW_ACTION = 35,
	MSG_WINDOW_ACK = 36,
	MSG_WINDOW_MOVE = 37,
	MSG_WINDOW_BUTTON = 38,
	MSG_WINDOW_SCROLL = 39,
	MSG_WINDOW_KEYFRAME = 40,
	MSG_APP_ACTION = 41,
	MSG_CLIPBOARD = 42,
	MSG_WINDOW_GESTURE = 43,
	MSG_WINDOW_LEAVE = 44,
	// macrdp -> viewer
	MSG_CURSOR_SHAPE = 68,
	MSG_APP = 96,
	MSG_WINDOW = 97,
	MSG_WINDOW_GONE = 98,
	MSG_WINDOW_DRAG = 102,
	MSG_WINDOW_FRONT = 103,
	MSG_CLIPBOARD_CHANGED = 104,
	MSG_SOUND = 105,
};

enum
{
	APP_RUNNING = 1,
	APP_GONE = 2,
	APP_FAILED = 3,
	APP_HIDDEN = 4,
	APP_SHOWN = 5,
};

enum
{
	KIND_WINDOW = 0,   // stands on its own
	KIND_ATTACHED = 1, // a sheet, popover, menu or tooltip: goes with its parent
};

enum
{
	WINDOW_RESIZABLE = 1,
	WINDOW_MINIMISABLE = 2,
	WINDOW_CLOSABLE = 4,
	WINDOW_MINIMISED = 8,
	WINDOW_FULL_SCREEN = 16,
	WINDOW_ON_TOP = 32,   // above ordinary windows (a menu, a floating panel)
	WINDOW_OUR_DOING = 64, // its frame changed because the viewer asked
};

enum
{
	ACTION_CLOSE = 1,
	ACTION_MINIMISE = 2,
	ACTION_RESTORE = 3,
	ACTION_ZOOM = 4,
	ACTION_FULL_SCREEN = 5,
	ACTION_LEAVE_FULL_SCREEN = 6,
};

#define CLIPBOARD_MAX (12u << 20)
#define TITLE_ZONE 90.0
#define TOOLBAR_HEIGHT 52.0
#define TOOLTIP_LAYER 103
#define SIDEBAR_WIDTH 220.0
#define DOUBLE_CLICK_NS 500000000ull
#define MOST_REGIONS 8000
#define FEW_REGIONS 400

// ---- Accessibility ----

static id ax_value(AXUIElementRef el, CFStringRef name)
{
	CFTypeRef v = NULL;
	if (!el || AXUIElementCopyAttributeValue(el, name, &v) != kAXErrorSuccess || !v)
		return nil;
	return CFBridgingRelease(v);
}

static BOOL ax_flag(AXUIElementRef el, CFStringRef name)
{
	id v = ax_value(el, name);
	return [v isKindOfClass:NSNumber.class] && [v boolValue];
}

static BOOL ax_frame(AXUIElementRef el, CGRect* out)
{
	id p = ax_value(el, kAXPositionAttribute), s = ax_value(el, kAXSizeAttribute);
	return p && s && CFGetTypeID((__bridge CFTypeRef)p) == AXValueGetTypeID() &&
	       CFGetTypeID((__bridge CFTypeRef)s) == AXValueGetTypeID() &&
	       AXValueGetValue((__bridge AXValueRef)p, kAXValueTypeCGPoint, &out->origin) &&
	       AXValueGetValue((__bridge AXValueRef)s, kAXValueTypeCGSize, &out->size);
}

static void ax_set_position(AXUIElementRef el, CGPoint p)
{
	AXValueRef v = AXValueCreate(kAXValueTypeCGPoint, &p);
	AXUIElementSetAttributeValue(el, kAXPositionAttribute, v);
	CFRelease(v);
}

static void ax_set_size(AXUIElementRef el, CGSize s)
{
	AXValueRef v = AXValueCreate(kAXValueTypeCGSize, &s);
	AXUIElementSetAttributeValue(el, kAXSizeAttribute, v);
	CFRelease(v);
}

// The WindowServer number of an accessibility window (0: none).
static uint32_t ax_window_number(AXUIElementRef el)
{
	static AXError (*get)(AXUIElementRef, CGWindowID*);
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		get = dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
	});
	CGWindowID n = 0;
	return el && get && get(el, &n) == kAXErrorSuccess ? n : 0;
}

// ---- The screen ----

// Every display, in global points.
static CGRect desktop(void)
{
	CGDirectDisplayID ids[32];
	uint32_t n = 0;
	CGRect all = CGRectNull;
	if (CGGetActiveDisplayList(32, ids, &n) == kCGErrorSuccess)
		for (uint32_t i = 0; i < n; i++)
			all = CGRectUnion(all, CGDisplayBounds(ids[i]));
	return CGRectIsNull(all) ? CGRectMake(0, 0, 1024, 768) : all;
}

static CGDirectDisplayID display_at(CGPoint p)
{
	CGDirectDisplayID d = 0;
	uint32_t n = 0;
	return CGGetDisplaysWithPoint(p, 1, &d, &n) == kCGErrorSuccess && n ? d : CGMainDisplayID();
}

static CGPoint own_pointer(void)
{
	CGEventRef now = CGEventCreate(NULL);
	const CGPoint at = now ? CGEventGetLocation(now) : CGPointZero;
	if (now)
		CFRelease(now);
	return at;
}

// Pixels a point.
static double display_scale(CGDirectDisplayID d)
{
	CGDisplayModeRef mode = CGDisplayCopyDisplayMode(d);
	if (!mode)
		return 1;
	const double k = (double)CGDisplayModeGetPixelWidth(mode) / MAX(CGDisplayModeGetWidth(mode), (size_t)1);
	CGDisplayModeRelease(mode);
	return k >= 1 ? k : 1;
}

// ---- WindowServer's notes about windows ----

// Every session's block, run (on any thread) when WindowServer reports a
// window opened, closed, moved, resized or reordered.
static os_unfair_lock g_watchLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSNumber*, void (^)(void)>* g_watchers;
static atomic_bool g_noted; // macOS 26 sends none

static void window_note(uint32_t type, void* data, size_t length, void* context, int connection)
{
	atomic_store(&g_noted, true);
	os_unfair_lock_lock(&g_watchLock);
	NSArray* blocks = g_watchers.allValues;
	os_unfair_lock_unlock(&g_watchLock);
	for (void (^block)(void) in blocks)
		block();
}

static NSNumber* watch_windows(void (^block)(void))
{
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		g_watchers = [NSMutableDictionary dictionary];
		typedef CGError (*reg)(int, void (*)(uint32_t, void*, size_t, void*, int), uint32_t, void*);
		reg add = mrdp_skylight("SLSRegisterConnectionNotifyProc");
		// 804 to 808 and 815, 816: a window closed, moved, resized, changed
		// order, shown, hidden. 1325 to 1327: created, destroyed, on a space.
		static const uint32_t types[] = { 804, 806, 807, 808, 815, 816, 1325, 1326, 1327 };
		for (size_t i = 0; add && i < sizeof(types) / sizeof(types[0]); i++)
			add(mrdp_skylight_connection(), window_note, types[i], NULL);
	});
	static int next;
	os_unfair_lock_lock(&g_watchLock);
	NSNumber* key = @(++next);
	g_watchers[key] = [block copy];
	os_unfair_lock_unlock(&g_watchLock);
	return key;
}

static void unwatch_windows(NSNumber* key)
{
	os_unfair_lock_lock(&g_watchLock);
	[g_watchers removeObjectForKey:key];
	os_unfair_lock_unlock(&g_watchLock);
}

// WindowServer sends notes about moves and sizes only for windows asked for.
static void ask_for_notes(NSArray<NSNumber*>* windows)
{
	typedef CGError (*ask)(int, const uint32_t*, int);
	ask request = mrdp_skylight("SLSRequestNotificationsForWindows");
	if (!request || !windows.count)
		return;
	uint32_t* list = calloc(windows.count, sizeof(uint32_t));
	for (NSUInteger i = 0; i < windows.count; i++)
		list[i] = windows[i].unsignedIntValue;
	request(mrdp_skylight_connection(), list, (int)windows.count);
	free(list);
}

// ---- One window ----

@interface MRDPRemoteWindow : NSObject
@property(nonatomic) uint32_t number;
@property(nonatomic) uint32_t parent;
@property(nonatomic) uint32_t instead; // the window it took the place of (a tab), or 0
@property(nonatomic) CGRect frame;
@property(nonatomic) double scale;
@property(nonatomic) CGPoint corner; // the top left of the display it is on
@property(nonatomic) int layer;
@property(nonatomic) CGVector shift; // from where macOS put it
@property(nonatomic) CGPoint at;     // of a tooltip: where the pointer was
@property(nonatomic) int kind;
@property(nonatomic) int flags;
@property(nonatomic) NSString* title;
@property(nonatomic) id ax; // an AXUIElementRef, once found
@property(nonatomic) BOOL looked;
@property(nonatomic) uint64_t openedNs;
@property(nonatomic) uint64_t missingNs;
@property(nonatomic) uint64_t askedNs; // when the viewer last asked for a size
@property(nonatomic) uint64_t checkedNs;
@property(nonatomic) NSData* told; // the last window message
@property(nonatomic) MRDPWindowStream* stream;
@end
@implementation MRDPRemoteWindow
@end

// ---- A session ----

static BOOL front_process(pid_t* out)
{
	typedef OSStatus (*front_fn)(ProcessSerialNumber*);
	typedef OSStatus (*pid_fn)(const ProcessSerialNumber*, pid_t*);
	static front_fn front;
	static pid_fn pidOf;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		front = dlsym(RTLD_DEFAULT, "GetFrontProcess");
		pidOf = dlsym(RTLD_DEFAULT, "GetProcessPID");
	});
	ProcessSerialNumber psn = { 0 };
	return front && pidOf && front(&psn) == noErr && pidOf(&psn, out) == noErr;
}

static NSInteger drag_count(void)
{
	return [NSPasteboard pasteboardWithName:NSPasteboardNameDrag].changeCount;
}

static BOOL on_macos_27(void)
{
	return [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){ 27, 0, 0 }];
}

static BOOL dragging_window(void)
{
	NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
	for (NSDictionary* w in list)
		if ([w[(__bridge NSString*)kCGWindowLayer] intValue] == kCGDraggingWindowLevel)
			return YES;
	return NO;
}

static uint32_t top_window(pid_t pid)
{
	NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(
	    kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
	for (NSDictionary* w in list)
		if ([w[(__bridge NSString*)kCGWindowOwnerPID] intValue] == pid && [w[(__bridge NSString*)kCGWindowLayer] intValue] == 0)
			return [w[(__bridge NSString*)kCGWindowNumber] unsignedIntValue];
	return 0;
}

// Where the events for a window go.
typedef struct
{
	uint32_t host;
	pid_t pid;
	uint32_t window;
	CGRect frame;
} aim;

@implementation MRDPRemoteApps
{
	mrdp_remoteapps_options _options;
	int _limitKbps;
	NSString* _name;
	void (^_send)(NSData*);
	atomic_bool _stopped;

	dispatch_queue_t _queue; // the state below
	pid_t _pid;
	id _app; // its AXUIElementRef
	NSRunningApplication* _running;
	NSMutableDictionary<NSNumber*, MRDPRemoteWindow*>* _windows;
	uint32_t _front;
	uint64_t _lookedNs;
	uint32_t _lastMain; // the window a menu or sheet that opens belongs to
	BOOL _hidden;
	dispatch_source_t _timer;
	NSNumber* _watch;
	atomic_bool _refreshing;
	atomic_ullong _busyUntilNs; // something was done to the app: its windows may change
	BOOL _quick;
	MRDPVirtualDisplay* _display;
	MRDPAppAudio* _sound;
	CGSize _viewerScreen;
	double _viewerScale;

	// A copy of what input needs, for its queue.
	os_unfair_lock _frameLock;
	NSMutableDictionary<NSNumber*, NSValue*>* _frames;
	NSMutableDictionary<NSNumber*, id>* _elements;
	NSMutableDictionary<NSNumber*, NSNumber*>* _attached; // to which window
	NSMutableSet<NSNumber*>* _menus;
	NSMutableDictionary<NSNumber*, MRDPWindowStream*>* _streams;
	uint32_t _key;     // the app's key window, or the last one
	uint32_t _focused; // the one it says has the keys now, or 0

	dispatch_queue_t _inputQueue; // events, in order
	mrdp_input* _input;
	BOOL _swallow; // the press went to a title bar: the viewer moves the window
	uint64_t _titlePressNs;
	CGPoint _titlePress;
	BOOL _buttonDown;
	atomic_uint _lentTo; // the window made key only to be scrolled, or 0
	uint32_t _lender;    // the window that was key before, or 0: another app was in front
	uint64_t _loan;
	uint32_t _raised;
	uint64_t _raisedNs;
	uint32_t _stuck;
	uint64_t _stuckNs;

	// Events go straight to the app's windows; this Mac's pointer, its front
	// app and the order of its windows are left alone (direct.h).
	BOOL _direct;
	BOOL _canDirect;
	uint8_t _wayChosen;  // by the user, for this app: 6 with the pointer, 7 without, 0 not said
	BOOL _pointerNeeded; // by the app's toolkit
	BOOL _looked;        // for that, queue
	BOOL _told;         // the app was told that it is active
	BOOL _steppedBack;  // and then that it no longer is
	uint32_t _toldKey;  // and that this window is key
	uint64_t _toldNs;
	atomic_bool _active; // it says that it is
	id _lit;             // the menu item that the pointer is over
	aim _aim;            // where events go now
	aim _inside;         // what was told that the pointer is in it
	BOOL _hasPanes;      // other processes draw parts of its windows
	aim _typing;         // the one last clicked, which takes what is typed
	BOOL _command;       // that key is held
	aim _panes[8];
	int _paneCount;
	CGRect _panesOf;
	CGRect _sidebarOf;
	double _sidebar;
	uint64_t _panesNs;
	NSMutableDictionary<NSNumber*, NSValue*>* _entered; // and where this Mac's own pointer was then
	NSInteger _dragCount; // of the drag pasteboard, at the press
	BOOL _borrowed;       // this Mac's pointer is in use, for a drag and drop or Look Up
	uint64_t _errand;
	atomic_bool _ordering; // the order of this Mac's windows is looked after
	atomic_ullong _orderUntil;
	CGPoint _home;        // where it was
	pid_t _homeFront;     // what was in front
	uint32_t _homeWindow;
	CGPoint _press;
	uint64_t _pressNs;
	int _pressButton;
	BOOL _pressInMenu;
	NSMutableDictionary<NSNumber*, NSNumber*>* _panels; // see drawn_in
	NSMutableDictionary<NSNumber*, NSNumber*>* _panelChecks;
	uint32_t _panelLooked;
	uint64_t _panelNs;
	MRDPSlider* _slider; // that the press took hold of

	dispatch_queue_t _sizeQueue; // apps can take long to resize
	NSMutableDictionary<NSNumber*, NSValue*>* _wanted;

	MRDPCursor* _cursor;
	dispatch_queue_t _shapeQueue;
	dispatch_queue_t _orderQueue;
	CGPoint _shapeAt;      // under _frameLock
	NSMutableDictionary<NSNumber*, NSValue*>* _pastTips; // tooltips that stay though the pointer left: where it was, and their sizes
	BOOL _shapeWaiting;    // under _frameLock
	uint64_t _shapeSerial;

	dispatch_source_t _clipboardTimer; // main queue
	NSInteger _clipboardCount;
	int _clipboardTries;
}

- (instancetype)initWithOptions:(mrdp_remoteapps_options)options
                           name:(NSString*)name
                           send:(void (^)(NSData* message))send
{
	if (!(self = [super init]))
		return nil;
	_options = options;
	_name = [name copy];
	_send = [send copy];
	_queue = dispatch_queue_create("macrdp.apps", DISPATCH_QUEUE_SERIAL);
	_inputQueue = dispatch_queue_create("macrdp.apps.input", dispatch_queue_attr_make_with_qos_class(
	                                                             DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
	_sizeQueue = dispatch_queue_create("macrdp.apps.size", DISPATCH_QUEUE_SERIAL);
	_shapeQueue = dispatch_queue_create("macrdp.apps.shape", DISPATCH_QUEUE_SERIAL);
	_orderQueue = dispatch_queue_create("macrdp.apps.order", DISPATCH_QUEUE_SERIAL);
	_windows = [NSMutableDictionary dictionary];
	_frames = [NSMutableDictionary dictionary];
	_elements = [NSMutableDictionary dictionary];
	_attached = [NSMutableDictionary dictionary];
	_menus = [NSMutableSet set];
	_entered = [NSMutableDictionary dictionary];
	_pastTips = [NSMutableDictionary dictionary];
	_panels = [NSMutableDictionary dictionary];
	_panelChecks = [NSMutableDictionary dictionary];
	_streams = [NSMutableDictionary dictionary];
	_wanted = [NSMutableDictionary dictionary];
	_frameLock = OS_UNFAIR_LOCK_INIT;
	_viewerScale = 2;
	const CGRect all = desktop();
	_input = mrdp_input_new(all, (uint32_t)all.size.width, (uint32_t)all.size.height);
	_canDirect = _direct = options.direct && mrdp_direct_available();
	return self;
}

- (void)tell:(NSData*)m
{
	if (!atomic_load(&_stopped))
		_send(m);
}

// ---- Messages ----

static BOOL works_the_app(uint8_t type, const reader* r)
{
	switch (type)
	{
		case MSG_KEY:
		case MSG_TEXT:
		case MSG_WINDOW_FOCUS:
		case MSG_WINDOW_SIZE:
		case MSG_WINDOW_ACTION:
		case MSG_WINDOW_MOVE:
		case MSG_WINDOW_BUTTON:
		case MSG_WINDOW_SCROLL:
		case MSG_WINDOW_GESTURE:
		case MSG_CLIPBOARD:
			return YES;
		case MSG_APP_ACTION:
			return r->n && r->p[0] <= 4;
		default:
			return NO;
	}
}

- (BOOL)handle:(uint8_t)type reader:(reader*)r
{
	if (!_options.permission.controls && works_the_app(type, r))
		return YES;
	if (type == MSG_KEY || type == MSG_WINDOW_FOCUS || type == MSG_WINDOW_SIZE || type == MSG_WINDOW_ACTION ||
	    type == MSG_WINDOW_BUTTON)
	{
		[self stir];
		if (_direct)
			[self keepOrder];
	}
	switch (type)
	{
		case MSG_APP_OPEN:
		{
			char* what = getstr(r);
			const double w = getf(r), h = getf(r), scale = getf(r);
			NSString* app = what ? [NSString stringWithUTF8String:what] : nil;
			free(what);
			if (!r->bad && app.length)
				[self open:app screen:CGSizeMake(w, h) scale:scale];
			return YES;
		}
		case MSG_WINDOW_FOCUS:
		{
			const uint32_t n = get32(r);
			dispatch_async(_inputQueue, ^{
				[self keep];
				if (self->_direct)
					[self wake:n];
				else
					[self focus:n];
			});
			return YES;
		}
		case MSG_WINDOW_SIZE:
		{
			const uint32_t n = get32(r);
			const CGSize size = CGSizeMake(getf(r), getf(r));
			if (!r->bad && size.width >= 1 && size.height >= 1)
				[self want:n size:size];
			return YES;
		}
		case MSG_WINDOW_ACTION:
		{
			const uint32_t n = get32(r);
			const uint8_t action = get8(r);
			dispatch_async(_inputQueue, ^{
				[self act:action on:n];
			});
			return YES;
		}
		case MSG_WINDOW_ACK:
		{
			const uint32_t n = get32(r), number = get32(r), us = get32(r);
			[[self streamOf:n] acknowledged:number decodeUs:us];
			return YES;
		}
		case MSG_WINDOW_KEYFRAME:
		{
			const uint32_t n = get32(r);
			[[self streamOf:n] needKeyframe];
			return YES;
		}
		case MSG_WINDOW_MOVE:
		{
			const uint32_t n = get32(r);
			const double x = getf(r), y = getf(r);
			if (!r->bad)
				dispatch_async(_inputQueue, ^{
					[self move:n x:x y:y];
				});
			return YES;
		}
		case MSG_WINDOW_LEAVE:
		{
			const uint32_t n = get32(r);
			if (!r->bad)
				dispatch_async(_inputQueue, ^{
					if (self->_inside.host == n)
						[self leave];
				});
			return YES;
		}
		case MSG_WINDOW_BUTTON:
		{
			const uint32_t n = get32(r);
			const uint8_t button = get8(r), down = get8(r);
			const double x = getf(r), y = getf(r);
			if (!r->bad)
				dispatch_async(_inputQueue, ^{
					[self button:button down:down != 0 on:n x:x y:y];
				});
			return YES;
		}
		case MSG_WINDOW_SCROLL:
		{
			const uint32_t n = get32(r);
			const double x = getf(r), y = getf(r), dx = getf(r), dy = getf(r);
			const uint8_t phase = get8(r), momentum = get8(r);
			if (!r->bad)
				dispatch_async(_inputQueue, ^{
					CGPoint p;
					if ([self point:&p in:n x:x y:y])
					{
						if (!self->_direct)
							[self uncover:n at:p];
						else if (!self->_borrowed)
							[self enter:n at:p];
						mrdp_input_move_to(self->_input, p.x, p.y);
						mrdp_input_scroll_pixels_there(self->_input, dx, dy, phase, momentum);
						[self giveBackSoon];
					}
				});
			return YES;
		}
		case MSG_WINDOW_GESTURE:
		{
			const uint32_t n = get32(r);
			const double x = getf(r), y = getf(r);
			const mrdp_gesture g = get_gesture(r);
			if (!r->bad && g.kind < MRDP_GESTURE_DOCK_SIDEWAYS)
				dispatch_async(_inputQueue, ^{
					CGPoint p;
					if (self->_swallow || ![self point:&p in:n x:x y:y])
						return;
					if (g.kind == MRDP_GESTURE_PRESSURE)
					{
						mrdp_input_gesture(self->_input, &g);
						return;
					}
					if (self->_direct && !self->_borrowed)
					{
						// Look Up takes the word at this Mac's own pointer.
						const BOOL word = g.kind == MRDP_GESTURE_LOOK_UP;
						if (word)
						{
							[self releaseButtons];
							[self borrow:n at:p];
						}
						else if (![self attached:n])
							[self wake:n];
						if (!word)
							[self enter:n at:p];
						mrdp_input_move_to(self->_input, p.x, p.y);
						mrdp_input_gesture(self->_input, &g);
						if (word)
							[self returnPointerAfter:600];
						return;
					}
					// macOS gives gestures to the app in front, wherever the pointer is.
					pid_t front = 0;
					if (g.kind == MRDP_GESTURE_LOOK_UP || !front_process(&front) || front != self->_pid)
						[self hold];
					[self uncover:n at:p];
					mrdp_input_move_to(self->_input, p.x, p.y);
					mrdp_input_gesture(self->_input, &g);
					[self giveBackSoon];
				});
			return YES;
		}
		case MSG_KEY:
		{
			const uint16_t key = get16(r);
			const uint8_t down = get8(r);
			if (!r->bad)
				dispatch_async(_inputQueue, ^{
					if (down)
						[self hold];
					if (key == 0x36 || key == 0x37)
						self->_command = down != 0;
					[self aimAt:[self keyWindow]];
					mrdp_input_mac_key(self->_input, key, down != 0);
				});
			return YES;
		}
		case MSG_TEXT:
		{
			char* text = getstr(r);
			NSString* s = text ? [NSString stringWithUTF8String:text] : nil;
			free(text);
			const NSUInteger n = MIN(s.length, (NSUInteger)4096);
			if (n)
				dispatch_async(_inputQueue, ^{
					[self hold];
					[self aimAt:[self keyWindow]];
					unichar* u = malloc(n * sizeof(unichar));
					[s getCharacters:u range:NSMakeRange(0, n)];
					mrdp_input_text(self->_input, u, n);
					free(u);
				});
			return YES;
		}
		case MSG_RELEASE_ALL:
		{
			dispatch_async(_inputQueue, ^{
				[self releaseAll];
				[self returnPointer];
			});
			return YES;
		}
		case MSG_APP_ACTION:
		{
			const uint8_t action = get8(r);
			if (action == 5)
			{
				dispatch_async(_inputQueue, ^{
					[self stepBack];
				});
				return YES;
			}
			if (action == 6 || action == 7)
			{
				dispatch_async(_inputQueue, ^{
					self->_wayChosen = action;
					[self chooseWay];
				});
				return YES;
			}
			dispatch_async(_queue, ^{
				NSRunningApplication* app = self->_running;
				dispatch_async(dispatch_get_main_queue(), ^{
					if (action == 1 && !self->_direct)
						[app activateWithOptions:0];
					else if (action == 2)
						[app hide];
					else if (action == 3)
						[app unhide];
					else if (action == 4)
						[app terminate];
				});
			});
			return YES;
		}
		case MSG_CLIPBOARD:
			[self setClipboard:[NSData dataWithBytes:r->p length:r->n]];
			return YES;
		default:
			return NO;
	}
}

// ---- The app ----

- (void)appState:(uint8_t)state why:(NSString*)why
{
	NSMutableData* m = message(MSG_APP);
	put8(m, state);
	put32(m, (uint32_t)_pid);
	putstr(m, _running.localizedName.UTF8String);
	putstr(m, _running.bundleIdentifier.UTF8String);
	putstr(m, why.UTF8String);
	[self tell:finish(m)];
}

- (void)open:(NSString*)what screen:(CGSize)screen scale:(double)scale
{
	dispatch_async(_queue, ^{
		if (screen.width >= 320 && screen.height >= 240)
			self->_viewerScreen = screen;
		if (scale >= 1 && scale <= 4)
			self->_viewerScale = scale;
		const BOOL controls = self->_options.permission.controls;
		if (self->_options.ownDisplay && !self->_display && controls)
			[self makeDisplay];
		if (!AXIsProcessTrusted())
			return [self appState:APP_FAILED
			                  why:@"macrdp has no Accessibility permission on that Mac, which it needs to work apps."];
		dispatch_async(dispatch_get_main_queue(), ^{
			NSWorkspace* ws = NSWorkspace.sharedWorkspace;
			NSURL* url = [what hasPrefix:@"/"] || [what hasPrefix:@"~"]
			                 ? [NSURL fileURLWithPath:what.stringByExpandingTildeInPath]
			                 : [ws URLForApplicationWithBundleIdentifier:what];
			if (!url)
			{
				dispatch_async(self->_queue, ^{
					[self appState:APP_FAILED why:[NSString stringWithFormat:@"%@ is not on that Mac.", what]];
				});
				return;
			}
			if (!controls)
			{
				NSRunningApplication* open = nil;
				for (NSRunningApplication* a in ws.runningApplications)
					if ([a.bundleURL.URLByStandardizingPath isEqual:url.URLByStandardizingPath])
						open = a;
				dispatch_async(self->_queue, ^{
					if (open)
						[self attach:open];
					else
						[self appState:APP_FAILED
						           why:[NSString stringWithFormat:@"%@ isn't open on that Mac, and this connection is "
						                                          @"only watching or guiding, so it can't open it.",
						                                          url.lastPathComponent.stringByDeletingPathExtension]];
				});
				return;
			}
			NSWorkspaceOpenConfiguration* c = [NSWorkspaceOpenConfiguration configuration];
			c.activates = !self->_direct;
			if (self->_direct)
			{
				mrdp_direct_sample();
			}
			c.addsToRecentItems = NO;
			[ws openApplicationAtURL:url
			           configuration:c
			       completionHandler:^(NSRunningApplication* app, NSError* error) {
				       dispatch_async(self->_queue, ^{
					       if (app)
						       [self attach:app];
					       else
						       [self appState:APP_FAILED why:error.localizedDescription ?: @"It did not open."];
				       });
			       }];
		});
	});
}

// Queue. A display of the viewer's screen size, so that windows have the same
// room and sharpness as on the viewer.
- (void)makeDisplay
{
	if (_viewerScreen.width < 320)
		return;
	const BOOL sharp = _viewerScale > 1.25;
	const int k = sharp ? 2 : 1;
	const int w = ((int)MIN(_viewerScreen.width, 4096) * k) & ~1, h = ((int)MIN(_viewerScreen.height, 4096) * k) & ~1;
	_display = [[MRDPVirtualDisplay alloc] initWithWidth:w height:h hiDPI:sharp refreshRate:_options.fps];
	if (_display)
		MRDP_INFO("%s: the app's windows go on a display of their own, %dx%d%s", _name.UTF8String, _display.pixelWidth,
		          _display.pixelHeight, _display.hiDPI ? " (HiDPI)" : "");
	else
		MRDP_INFO("%s: no virtual display here: the app stays on the Mac's own screen", _name.UTF8String);
}

// Queue.
- (void)attach:(NSRunningApplication*)app
{
	if (atomic_load(&_stopped))
		return;
	_running = app;
	_pid = app.processIdentifier;
	_looked = NO;
	AXUIElementRef ax = AXUIElementCreateApplication(_pid);
	AXUIElementSetMessagingTimeout(ax, 0.5f);
	_app = CFBridgingRelease(ax);
	MRDP_INFO("%s: showing the windows of %s (pid %d)", _name.UTF8String, app.localizedName.UTF8String, _pid);
	[self appState:APP_RUNNING why:nil];

	__weak MRDPRemoteApps* weak = self;
	if (!_watch)
		_watch = watch_windows(^{
			[weak soon];
		});
	if (!_timer)
	{
		_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
		dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
		dispatch_source_set_event_handler(_timer, ^{
			[weak pace];
			[weak refresh];
		});
		dispatch_resume(_timer);
	}
	if (!_cursor)
	{
		const CGRect all = desktop();
		_cursor = [[MRDPCursor alloc] initWithDisplayBounds:all
		                                       desktopWidth:(uint32_t)(all.size.width * _viewerScale)
		                                      desktopHeight:(uint32_t)(all.size.height * _viewerScale)
		                                            maxSize:256
		                                           onChange:^{
			                                           [weak cursorChanged];
		                                           }];
	}
	[self watchClipboard];
	[_sound stop];
	_sound = nil;
	if (_options.sound)
	{
		_sound = [[MRDPAppAudio alloc] initWithProcess:_pid
		                                       display:_display ? _display.displayID : 0
		                                       onSound:^(const int16_t* samples, size_t frames) {
			                                       NSMutableData* m = message(MSG_SOUND);
			                                       [m appendBytes:samples length:frames * 4];
			                                       [weak tell:finish(m)];
		                                       }];
		[_sound start];
	}
}

// Main queue.
- (void)cursorChanged
{
	MRDPCursorShape* shape = [_cursor shapeNewerThan:&_shapeSerial];
	if (!shape)
		return;
	NSMutableData* m = message(MSG_CURSOR_SHAPE);
	put16(m, (uint16_t)shape.width);
	put16(m, (uint16_t)shape.height);
	put16(m, (uint16_t)shape.xHot);
	put16(m, (uint16_t)shape.yHot);
	[m appendData:shape.pixels];
	[self tell:finish(m)];
}

// ---- Which windows there are ----

// Any thread: something was sent to the app.
- (void)stir
{
	if (!atomic_load(&g_noted))
		atomic_store(&_busyUntilNs, mrdp_now_ns() + 700000000ull);
}

// Queue. Without notes from WindowServer, looks more often while the app is used.
- (void)pace
{
	const BOOL quick = mrdp_now_ns() < atomic_load(&_busyUntilNs);
	if (!_timer || quick == _quick)
		return;
	_quick = quick;
	const uint64_t ms = quick ? 12 : 50;
	dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * NSEC_PER_MSEC)), ms * NSEC_PER_MSEC,
	                          ms * NSEC_PER_MSEC / 10);
}

// Any thread: look again soon, once however many notes come.
- (void)soon
{
	if (atomic_exchange(&_refreshing, true))
		return;
	dispatch_async(_queue, ^{
		atomic_store(&self->_refreshing, false);
		[self refresh];
	});
}

// Queue. Finds the accessibility elements of windows that have none yet.
- (void)findElements
{
	NSArray* elements = ax_value((__bridge AXUIElementRef)_app, kAXWindowsAttribute);
	if (![elements isKindOfClass:NSArray.class])
		return;
	for (id el in elements)
	{
		const uint32_t n = ax_window_number((__bridge AXUIElementRef)el);
		MRDPRemoteWindow* w = _windows[@(n)];
		if (!w || w.ax)
			continue;
		AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)el, 0.5f);
		w.ax = el;
	}
}

// Queue. What the window can do.
- (void)inspect:(MRDPRemoteWindow*)w
{
	AXUIElementRef el = (__bridge AXUIElementRef)w.ax;
	int flags = 0;
	Boolean settable = false;
	if (AXUIElementIsAttributeSettable(el, kAXSizeAttribute, &settable) == kAXErrorSuccess && settable)
		flags |= WINDOW_RESIZABLE;
	if (ax_value(el, kAXMinimizeButtonAttribute))
		flags |= WINDOW_MINIMISABLE;
	if (ax_value(el, kAXCloseButtonAttribute))
		flags |= WINDOW_CLOSABLE;
	if (ax_flag(el, CFSTR("AXFullScreen")))
		flags |= WINDOW_FULL_SCREEN;
	if (w.layer > 0)
		flags |= WINDOW_ON_TOP;
	w.flags = (w.flags & WINDOW_MINIMISED) | flags;
	w.checkedNs = mrdp_now_ns();
}

// The badge that macOS puts over the title-bar buttons of a window that is
// captured is a window too, though the captured one's picture has it.
static NSArray* without_badges(NSArray* list, pid_t pid)
{
	NSMutableArray* out = [NSMutableArray array];
	NSMutableArray<NSValue*>* frames = [NSMutableArray array];
	for (NSDictionary* info in list)
	{
		if ([info[(__bridge NSString*)kCGWindowOwnerPID] intValue] != pid)
			continue;
		CGRect r = CGRectZero;
		CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(__bridge NSString*)kCGWindowBounds], &r);
		[out addObject:info];
		[frames addObject:[NSValue valueWithRect:NSRectFromCGRect(r)]];
	}
	NSMutableIndexSet* badges = [NSMutableIndexSet indexSet];
	for (NSUInteger i = 0; i < frames.count; i++)
	{
		const NSRect b = frames[i].rectValue;
		if (b.size.height < 16 || b.size.height > 24 || b.size.width < 44 || b.size.width > 80)
			continue;
		for (NSUInteger j = 0; j < frames.count; j++)
		{
			const NSRect w = frames[j].rectValue;
			const double dx = b.origin.x - w.origin.x, dy = b.origin.y - w.origin.y;
			if (i != j && w.size.width > 100 && dx >= 4 && dx <= 24 && dy >= 2 && dy <= 24 &&
			    [out[i][(__bridge NSString*)kCGWindowLayer] isEqual:out[j][(__bridge NSString*)kCGWindowLayer]] &&
			    [out[i][(__bridge NSString*)kCGWindowName] isEqual:@"Window"])
				[badges addIndex:i];
		}
	}
	[out removeObjectsAtIndexes:badges];
	return out;
}

// Queue.
- (void)refresh
{
	if (atomic_load(&_stopped) || !_running)
		return;
	if (_running.terminated)
	{
		[self dropAll];
		[self appState:APP_GONE why:nil];
		_running = nil;
		return;
	}
	const uint64_t now = mrdp_now_ns();
	const BOOL hidden = _running.hidden;
	if (hidden != _hidden)
	{
		_hidden = hidden;
		[self appState:hidden ? APP_HIDDEN : APP_SHOWN why:nil];
	}
	if (hidden)
		return;

	NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(
	    kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
	NSMutableSet<NSNumber*>* seen = [NSMutableSet set];
	NSMutableArray<MRDPRemoteWindow*>* opened = [NSMutableArray array];
	NSMutableArray<MRDPRemoteWindow*>* order = [NSMutableArray array]; // front to back
	NSArray* everything = list;
	list = without_badges(list, _pid);
	NSMutableSet<NSNumber*>* tips = [NSMutableSet set];
	for (NSDictionary* info in list)
	{
		if ([info[(__bridge NSString*)kCGWindowOwnerPID] intValue] != _pid)
			continue;
		const int layer = [info[(__bridge NSString*)kCGWindowLayer] intValue];
		// 24 and 25 are the menu bar and what is in it.
		if (layer < 0 || layer == 24 || layer == 25 || layer > 1500)
			continue;
		if ([info[(__bridge NSString*)kCGWindowAlpha] doubleValue] < 0.02)
			continue;
		CGRect frame = CGRectZero;
		CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(__bridge NSString*)kCGWindowBounds], &frame);
		if (frame.size.width < 2 || frame.size.height < 2)
			continue;
		NSNumber* number = info[(__bridge NSString*)kCGWindowNumber];
		MRDPRemoteWindow* w = _windows[number];
		if (layer == TOOLTIP_LAYER && [self past:number of:w size:frame.size])
		{
			[tips addObject:number];
			continue;
		}
		[seen addObject:number];
		if (!w)
		{
			w = [MRDPRemoteWindow new];
			w.number = number.unsignedIntValue;
			w.kind = KIND_ATTACHED;
			w.openedNs = now;
			_windows[number] = w;
			[opened addObject:w];
			// It comes by this Mac's own pointer.
			if (layer == TOOLTIP_LAYER && _direct && !_borrowed)
			{
				const CGPoint own = own_pointer();
				os_unfair_lock_lock(&_frameLock);
				w.at = _shapeAt;
				w.shift = CGVectorMake(_shapeAt.x - own.x, _shapeAt.y - own.y);
				os_unfair_lock_unlock(&_frameLock);
			}
		}
		w.missingNs = 0;
		w.frame = CGRectOffset(frame, w.shift.dx, w.shift.dy);
		w.layer = layer;
		w.title = info[(__bridge NSString*)kCGWindowName] ?: @"";
		const CGDirectDisplayID on = display_at(CGPointMake(CGRectGetMidX(w.frame), CGRectGetMidY(w.frame)));
		w.scale = display_scale(display_at(CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame))));
		w.corner = CGDisplayBounds(on).origin;
		[order addObject:w];
	}

	BOOL look = NO;
	for (MRDPRemoteWindow* w in order)
		// An app can take a moment to tell accessibility about a new window.
		look = look || (!w.ax && w.layer < 100 &&
		                (!w.looked || now - w.openedNs < 1500000000ull || now - _lookedNs > 1000000000ull));
	if (look)
	{
		_lookedNs = now;
		[self findElements];
	}

	if (_direct)
		atomic_store(&_active, ax_flag((__bridge AXUIElementRef)_app, kAXFrontmostAttribute));
	id focused = ax_value((__bridge AXUIElementRef)_app, kAXFocusedWindowAttribute);
	const uint32_t front = focused ? ax_window_number((__bridge AXUIElementRef)focused) : 0;

	for (MRDPRemoteWindow* w in order)
	{
		w.looked = YES;
		if (w.ax)
		{
			w.kind = KIND_WINDOW;
			w.parent = 0;
			if (now - w.checkedNs > 500000000ull)
				[self inspect:w];
			w.flags &= ~WINDOW_MINIMISED;
		}
		else
			w.flags = w.layer > 0 ? WINDOW_ON_TOP : 0;
	}
	for (MRDPRemoteWindow* w in order)
		if (w.kind == KIND_WINDOW && (w.number == front || !_windows[@(_lastMain)] || !_lastMain))
			_lastMain = w.number;
	for (MRDPRemoteWindow* w in order)
		if (w.kind == KIND_ATTACHED && (!w.parent || !_windows[@(w.parent)]))
			w.parent = _lastMain;
	for (MRDPRemoteWindow* w in order)
		if (w.kind == KIND_ATTACHED && _windows[@(w.parent)])
			w.corner = _windows[@(w.parent)].corner;

	[self missing:seen now:now opened:opened];
	[self arrange:order];
	[self drawHidden:everything];

	for (NSNumber* n in _pastTips.allKeys)
		if (![tips containsObject:n])
			[_pastTips removeObjectForKey:n];
	os_unfair_lock_lock(&_frameLock);
	[_frames removeAllObjects];
	[_elements removeAllObjects];
	[_attached removeAllObjects];
	[_menus removeAllObjects];
	for (MRDPRemoteWindow* w in order)
	{
		if (w.kind == KIND_ATTACHED && w.layer == kCGPopUpMenuWindowLevel)
			[_menus addObject:@(w.number)];
		_frames[@(w.number)] = [NSValue valueWithRect:NSRectFromCGRect(w.frame)];
		if (w.ax)
			_elements[@(w.number)] = w.ax;
		if (w.kind == KIND_ATTACHED)
			_attached[@(w.number)] = @(w.parent);
	}
	for (MRDPRemoteWindow* w in _windows.allValues)
		if (w.ax)
			_elements[@(w.number)] = w.ax;
	_focused = front;
	const BOOL lent = front && front == atomic_load(&_lentTo);
	if (!lent)
		_key = _windows[@(front)] ? front : _lastMain;
	os_unfair_lock_unlock(&_frameLock);

	// Back to front, so that a window is there before what is attached to it.
	for (MRDPRemoteWindow* w in order.reverseObjectEnumerator)
		if (w.kind == KIND_WINDOW)
			[self announce:w];
	for (MRDPRemoteWindow* w in order.reverseObjectEnumerator)
		if (w.kind == KIND_ATTACHED)
			[self announce:w];
	os_unfair_lock_lock(&_frameLock);
	[_streams removeAllObjects];
	for (MRDPRemoteWindow* w in _windows.allValues)
		if (w.stream)
			_streams[@(w.number)] = w.stream;
	os_unfair_lock_unlock(&_frameLock);
	if (opened.count)
	{
		if (!_looked)
			[self lookAtToolkit];
		NSMutableArray* numbers = [NSMutableArray array];
		for (NSNumber* n in _windows)
			[numbers addObject:n];
		ask_for_notes(numbers);
	}
	if (front && !lent && front != _front && _windows[@(front)])
	{
		_front = front;
		NSMutableData* m = message(MSG_WINDOW_FRONT);
		put32(m, front);
		[self tell:finish(m)];
	}
}

// Whether a window that is not on the screen is on another space of it.
static BOOL on_a_space(uint32_t number)
{
	typedef CFArrayRef (*spaces)(int, int, CFArrayRef);
	static spaces copy;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		copy = mrdp_skylight("SLSCopySpacesForWindows");
	});
	if (!copy)
		return NO;
	const int allSpaces = 7;
	NSArray* found = CFBridgingRelease(copy(mrdp_skylight_connection(), allSpaces, (__bridge CFArrayRef) @[ @(number) ]));
	return found.count > 0;
}

// Queue. Windows that are no longer on the screen: closed, minimised, on
// another space, or (a tab) replaced by another in the same place.
- (void)missing:(NSSet<NSNumber*>*)seen now:(uint64_t)now opened:(NSArray<MRDPRemoteWindow*>*)opened
{
	for (NSNumber* n in _windows.allKeys)
	{
		MRDPRemoteWindow* w = _windows[n];
		if ([seen containsObject:n])
			continue;
		if (w.kind == KIND_WINDOW && w.ax && ax_flag((__bridge AXUIElementRef)w.ax, kAXMinimizedAttribute))
		{
			if (!(w.flags & WINDOW_MINIMISED))
			{
				w.flags |= WINDOW_MINIMISED;
				[self announce:w];
			}
			continue;
		}
		if (w.kind == KIND_WINDOW && on_a_space(w.number))
			continue;
		if (!w.missingNs)
		{
			w.missingNs = now;
			for (MRDPRemoteWindow* o in opened)
				if (w.kind == KIND_WINDOW && o.kind == KIND_WINDOW && !o.instead && CGRectEqualToRect(o.frame, w.frame))
				{
					o.instead = w.number;
					break;
				}
		}
		// Its successor, when it is a tab, comes at once.
		if (w.kind == KIND_WINDOW && now - w.missingNs < 80000000ull)
			continue;
		[self drop:w];
	}
}

- (void)drop:(MRDPRemoteWindow*)w
{
	[w.stream stop];
	[_windows removeObjectForKey:@(w.number)];
	if (_front == w.number)
		_front = 0;
	if (_lastMain == w.number)
		_lastMain = 0;
	const uint32_t number = w.number;
	const BOOL attached = w.kind == KIND_ATTACHED;
	dispatch_async(_inputQueue, ^{
		// A sheet or a menu can end the hovering of the window under it.
		if (attached && on_macos_27())
			self->_inside = (aim){ 0 };
		if (self->_input && self->_buttonDown && !self->_borrowed && self->_aim.host == number)
			[self releaseButtons];
	});
	if (!w.told)
		return;
	NSMutableData* m = message(MSG_WINDOW_GONE);
	put32(m, w.number);
	[self tell:finish(m)];
}

- (void)dropAll
{
	for (MRDPRemoteWindow* w in _windows.allValues)
		[self drop:w];
}

// Queue. New windows go on the app's own display, when it has one.
- (void)arrange:(NSArray<MRDPRemoteWindow*>*)order
{
	if (!_display)
		return;
	const CGRect d = CGDisplayBounds(_display.displayID);
	if (CGRectIsEmpty(d))
		return;
	int place = 0;
	for (MRDPRemoteWindow* w in order)
	{
		if (w.kind != KIND_WINDOW || !w.ax || (w.flags & WINDOW_FULL_SCREEN))
			continue;
		place++;
		if (CGRectContainsPoint(d, CGPointMake(CGRectGetMidX(w.frame), w.frame.origin.y + 10)))
			continue;
		const CGPoint p = CGPointMake(d.origin.x + 40 + 30 * (place % 8), d.origin.y + 50 + 30 * (place % 8));
		w.askedNs = mrdp_now_ns();
		ax_set_position((__bridge AXUIElementRef)w.ax, p);
		CGRect f;
		if (ax_frame((__bridge AXUIElementRef)w.ax, &f))
			w.frame = f;
		w.corner = d.origin;
		w.scale = display_scale(_display.displayID);
	}
}

// Whether rects cover all of r.
static BOOL all_covered(CGRect r, const CGRect* rects, size_t n)
{
	for (size_t i = 0; i < n; i++)
	{
		const CGRect c = CGRectIntersection(r, rects[i]);
		if (CGRectIsNull(c) || c.size.width <= 0 || c.size.height <= 0)
			continue;
		const CGFloat right = CGRectGetMaxX(r), bottom = CGRectGetMaxY(r);
		const CGRect left[4] = {
			{ r.origin, { r.size.width, c.origin.y - r.origin.y } },
			{ { r.origin.x, CGRectGetMaxY(c) }, { r.size.width, bottom - CGRectGetMaxY(c) } },
			{ { r.origin.x, c.origin.y }, { c.origin.x - r.origin.x, c.size.height } },
			{ { CGRectGetMaxX(c), c.origin.y }, { right - CGRectGetMaxX(c), c.size.height } },
		};
		for (int k = 0; k < 4; k++)
			if (left[k].size.width > 0 && left[k].size.height > 0 && !all_covered(left[k], rects + i + 1, n - i - 1))
				return NO;
		return YES;
	}
	return NO;
}

// Queue. macOS stops drawing a window that others cover completely, unless it
// is also captured as part of the screen.
- (void)drawHidden:(NSArray*)list
{
	CGRect* above = calloc(list.count + 1, sizeof(CGRect));
	size_t n = 0;
	for (NSDictionary* info in list)
	{
		CGRect f = CGRectZero;
		CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(__bridge NSString*)kCGWindowBounds], &f);
		MRDPRemoteWindow* w = _windows[info[(__bridge NSString*)kCGWindowNumber]];
		if (w.kind == KIND_WINDOW)
			w.stream.hidden = all_covered(f, above, n);
		// The Dock's window (20) spans the screen, and is clear but for the Dock.
		const int layer = [info[(__bridge NSString*)kCGWindowLayer] intValue];
		if (layer >= 0 && layer < 20 && [info[(__bridge NSString*)kCGWindowAlpha] doubleValue] > 0.99)
			above[n++] = f;
	}
	free(above);
}

- (NSData*)describe:(MRDPRemoteWindow*)w flags:(int)flags
{
	NSMutableData* m = message(MSG_WINDOW);
	put32(m, w.number);
	put32(m, w.parent);
	put32(m, w.instead);
	put8(m, (uint8_t)w.kind);
	put16(m, (uint16_t)flags);
	putf(m, (float)(w.frame.origin.x - w.corner.x));
	putf(m, (float)(w.frame.origin.y - w.corner.y));
	putf(m, (float)w.frame.size.width);
	putf(m, (float)w.frame.size.height);
	putf(m, (float)w.scale);
	putstr(m, w.title.UTF8String);
	return finish(m);
}

// Queue. Tells the viewer about a window when anything about it changed.
- (void)announce:(MRDPRemoteWindow*)w
{
	const BOOL minimised = (w.flags & WINDOW_MINIMISED) != 0;
	NSData* now = [self describe:w flags:w.flags];
	if (![now isEqualToData:w.told])
	{
		if (!w.told)
			MRDP_DBG("%s: window %u '%s' %gx%g at %g,%g layer %d%s", _name.UTF8String, w.number, w.title.UTF8String,
			         w.frame.size.width, w.frame.size.height, w.frame.origin.x, w.frame.origin.y, w.layer,
			         w.kind == KIND_ATTACHED ? ", attached" : "");
		w.told = now;
		const BOOL ours = mrdp_now_ns() - w.askedNs < 600000000ull;
		[self tell:ours ? [self describe:w flags:w.flags | WINDOW_OUR_DOING] : now];
	}
	if (minimised)
	{
		[w.stream stop];
		w.stream = nil;
		return;
	}
	if (!w.stream)
	{
		w.stream = [[MRDPWindowStream alloc] initWithWindow:w.number
		                                              codec:_options.codec
		                                                fps:_options.fps
		                                           inflight:_options.inflight
		                                            bitrate:_options.bitrateKbps
		                                               send:^(NSData* data) {
			                                               [self tell:data];
		                                               }];
		w.stream.showsPointer = !_options.permission.controls;
		[w.stream setSize:w.frame.size scale:w.scale];
		[w.stream limitKbps:_limitKbps];
		[w.stream start];
	}
	else
		[w.stream setSize:w.frame.size scale:w.scale];
}

// ---- Input (its queue) ----

// A window's point, in the coordinates _input speaks (the whole desktop's).
- (BOOL)point:(CGPoint*)out in:(uint32_t)number x:(double)x y:(double)y
{
	os_unfair_lock_lock(&_frameLock);
	NSValue* v = _frames[@(number)];
	os_unfair_lock_unlock(&_frameLock);
	if (!v)
		return NO;
	const CGRect all = desktop();
	mrdp_input_set_geometry(_input, all, (uint32_t)all.size.width, (uint32_t)all.size.height);
	const CGRect f = NSRectToCGRect(v.rectValue);
	*out = CGPointMake(f.origin.x + x - all.origin.x, f.origin.y + y - all.origin.y);
	if (_direct)
	{
		// A drag stays with what was pressed.
		if (!_buttonDown || _aim.host != number)
		{
			_aim = (aim){ number, _pid, number, f };
			if (_hasPanes && ([self attached:number] || y > TOOLBAR_HEIGHT))
				[self aimAtPane:CGPointMake(f.origin.x + x, f.origin.y + y)];
			const uint64_t panel = [self panel:number];
			if (panel)
			{
				_aim.pid = (pid_t)(panel >> 32);
				_aim.window = (uint32_t)panel;
			}
		}
		else if (_aim.window == number)
			_aim.frame = f;
		if (!_borrowed)
			mrdp_input_aim(_input, _aim.pid, _aim.window, _aim.frame.origin);
	}
	return YES;
}

// Queue. By its first window an app has loaded its toolkit.
- (void)lookAtToolkit
{
	_looked = YES;
	const char* toolkit = _canDirect ? mrdp_direct_refused_by(_pid) : NULL;
	if (toolkit)
		MRDP_INFO("%s: %s apps follow this Mac's own pointer, so it is used for this one", _name.UTF8String, toolkit);
	const BOOL panes = [_running.bundleIdentifier isEqual:@"com.apple.systempreferences"];
	dispatch_async(_inputQueue, ^{
		self->_hasPanes = panes;
		self->_pointerNeeded = toolkit != NULL;
		self->_told = NO;
		self->_toldKey = 0;
		[self chooseWay];
	});
}

- (void)chooseWay
{
	// A pane of System Settings can lose a click that goes past the pointer.
	const BOOL pointer = _wayChosen ? _wayChosen == 6 : _hasPanes;
	const BOOL direct = _canDirect && !pointer && !_pointerNeeded;
	if (direct == _direct)
		return;
	[self releaseAll];
	[self returnPointer];
	[self stepBack];
	mrdp_input_aim(_input, 0, 0, CGPointZero);
	_cursor.instead = nil;
	_direct = direct;
}

// Where they were pressed, though a key may have come since.
- (void)releaseButtons
{
	if (_direct && !_borrowed && _buttonDown)
		mrdp_input_aim(_input, _aim.pid, _aim.window, _aim.frame.origin);
	mrdp_input_release_buttons(_input);
	_buttonDown = NO;
	_slider = nil;
}

- (void)releaseAll
{
	[self releaseButtons];
	mrdp_input_release_all(_input);
	_swallow = NO;
	_command = NO;
}

// For keys: which window matters only to the app.
- (void)aimAt:(uint32_t)number
{
	if (!_direct || _borrowed)
		return;
	if ([self typesInPane:number])
		mrdp_input_aim(_input, _typing.pid, _typing.window, CGPointZero);
	else
	{
		const uint64_t panel = [self panel:number];
		mrdp_input_aim(_input, panel ? (pid_t)(panel >> 32) : _pid, panel ? (uint32_t)panel : number, CGPointZero);
	}
}

// ---- Open and save panels ----

// Their frame is the app's and what is in it another process's, in a window of
// the same size that is not on screen and takes the events. That process is in
// the upper half of the answer, that window in the lower. 0: no such panel.
static uint64_t drawn_in(CGRect frame)
{
	NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID));
	for (NSDictionary* w in list)
	{
		CGRect r;
		char path[4096] = { 0 };
		const pid_t pid = [w[(__bridge NSString*)kCGWindowOwnerPID] intValue];
		if (CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString*)kCGWindowBounds], &r) &&
		    CGRectEqualToRect(r, frame) && proc_pidpath(pid, path, sizeof(path)) > 0 && strstr(path, "/com.apple.appkit.xpc.openAndSavePanelService"))
			return (uint64_t)pid << 32 | [w[(__bridge NSString*)kCGWindowNumber] unsignedIntValue];
	}
	return 0;
}

- (uint64_t)panel:(uint32_t)number
{
	NSNumber* known = _panels[@(number)];
	if (known)
		return known.unsignedLongLongValue;
	os_unfair_lock_lock(&_frameLock);
	NSValue* v = _frames[@(number)];
	os_unfair_lock_unlock(&_frameLock);
	if (!number || !v)
		return 0;
	const uint64_t now = mrdp_now_ns();
	if (number == _panelLooked && now - _panelNs < 50 * NSEC_PER_MSEC)
		return 0;
	_panelLooked = number;
	_panelNs = now;
	const uint64_t panel = drawn_in(NSRectToCGRect(v.rectValue));
	NSNumber* first = _panelChecks[@(number)];
	if (!first)
		_panelChecks[@(number)] = @(now);
	// The other process can take a moment to come.
	if (panel || (first && now - first.unsignedLongLongValue > 3 * NSEC_PER_SEC))
		_panels[@(number)] = @(panel);
	return panel;
}

// System Settings' panes are other processes', each in a window of its own that
// is not on screen. Events sent to the app reach only what it draws itself.
- (void)lookForPanesIn:(CGRect)host
{
	const uint64_t now = mrdp_now_ns();
	if (CGRectEqualToRect(_panesOf, host) && now - _panesNs < 250 * NSEC_PER_MSEC)
		return;
	_panesOf = host;
	_panesNs = now;
	_paneCount = 0;
	NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID));
	for (NSDictionary* w in list)
	{
		CGRect r;
		char path[4096] = { 0 };
		const pid_t pid = [w[(__bridge NSString*)kCGWindowOwnerPID] intValue];
		if (_paneCount < 8 && ![w[(__bridge NSString*)kCGWindowIsOnscreen] boolValue] &&
		    [w[(__bridge NSString*)kCGWindowLayer] intValue] == 0 &&
		    CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString*)kCGWindowBounds], &r) &&
		    CGRectContainsRect(host, r) && proc_pidpath(pid, path, sizeof(path)) > 0 && strstr(path, ".appex/"))
			_panes[_paneCount++] = (aim){ 0, pid, [w[(__bridge NSString*)kCGWindowNumber] unsignedIntValue], r };
	}
	if (_paneCount && _panes[0].frame.size.width == host.size.width && !CGRectEqualToRect(_sidebarOf, host))
	{
		_sidebar = [self sidebarOf:host];
		_sidebarOf = host;
	}
}

// On macOS 27 a pane reaches under the sidebar, which the app draws itself.
- (double)sidebarOf:(CGRect)host
{
	id window = [self elementOf:_aim.host];
	NSMutableArray* look = window ? [NSMutableArray arrayWithObject:window] : nil;
	for (NSUInteger i = 0; i < look.count && i < 40; i++)
	{
		AXUIElementRef el = (__bridge AXUIElementRef)look[i];
		CGRect f;
		if ([ax_value(el, kAXRoleAttribute) isEqual:(__bridge NSString*)kAXSplitterRole] && ax_frame(el, &f))
			return f.origin.x - host.origin.x;
		NSArray* children = ax_value(el, kAXChildrenAttribute);
		if ([children isKindOfClass:NSArray.class])
			[look addObjectsFromArray:children];
	}
	return SIDEBAR_WIDTH;
}

- (void)aimAtPane:(CGPoint)p
{
	const CGRect host = _aim.frame;
	[self lookForPanesIn:host];
	if (_paneCount && _panes[0].frame.size.width == host.size.width && p.x < host.origin.x + _sidebar && ![self attached:_aim.host])
		return;
	for (int i = 0; i < _paneCount; i++)
		if (CGRectContainsPoint(_panes[i].frame, p))
		{
			const uint32_t number = _aim.host;
			_aim = _panes[i];
			_aim.host = number;
			return;
		}
}

// Shortcuts are the app's all the same.
- (BOOL)typesInPane:(uint32_t)number
{
	if (!_typing.pid || _command || _typing.host != number)
		return NO;
	os_unfair_lock_lock(&_frameLock);
	NSValue* v = _frames[@(number)];
	os_unfair_lock_unlock(&_frameLock);
	[self lookForPanesIn:NSRectToCGRect(v.rectValue)];
	for (int i = 0; i < _paneCount; i++)
		if (_panes[i].window == _typing.window)
			return YES;
	return NO;
}

// The window's hovering begins, and that of the last one ends. Before macOS 27
// an entered window stays so until this Mac's own pointer passes over it.
- (void)enter:(uint32_t)number at:(CGPoint)p
{
	const aim to = _aim;
	if (_inside.window == to.window)
		return;
	[self leave];
	mrdp_input_aim(_input, to.pid, to.window, to.frame.origin);
	_inside = to;
	const CGPoint own = own_pointer();
	NSValue* then = _entered[@(to.window)];
	if (then && !on_macos_27() && CGPointEqualToPoint(NSPointToCGPoint(then.pointValue), own))
		return;
	_entered[@(to.window)] = [NSValue valueWithPoint:NSPointFromCGPoint(own)];
	const CGRect all = desktop();
	const CGPoint at = CGPointMake(p.x + all.origin.x, p.y + all.origin.y);
	NSMutableData* regions = [NSMutableData dataWithLength:MOST_REGIONS * sizeof(uint64_t)];
	const size_t n = mrdp_direct_regions(to.pid, to.window, regions.mutableBytes, MOST_REGIONS);
	void (^tell)(void) = ^{
		mrdp_direct_enter(to.pid, to.window, regions.bytes, n, at, CGPointMake(at.x - to.frame.origin.x, at.y - to.frame.origin.y), to.frame.size.height);
	};
	if (n > FEW_REGIONS)
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), tell);
	else
		tell();
}

- (void)leave
{
	if (_inside.window && !_buttonDown)
	{
		const CGRect all = desktop(), f = _inside.frame;
		mrdp_input_aim(_input, _inside.pid, _inside.window, f.origin);
		mrdp_input_move_to(_input, f.origin.x - 20 - all.origin.x, f.origin.y - 20 - all.origin.y);
	}
	_inside = (aim){ 0 };
}

// ---- The pointer's shape ----

// The window server lets only the app in front choose the pointer, so what it
// would be is told by what it is over.
static NSCursor* cursor_over(AXUIElementRef app, CGPoint p)
{
	AXUIElementRef raw = NULL;
	if (AXUIElementCopyElementAtPosition(app, (float)p.x, (float)p.y, &raw) != kAXErrorSuccess || !raw)
		return NSCursor.arrowCursor;
	id el = CFBridgingRelease(raw);
	BOOL text = NO;
	for (int up = 0; el && up < 12; up++)
	{
		AXUIElementRef e = (__bridge AXUIElementRef)el;
		NSString* role = ax_value(e, kAXRoleAttribute);
		if ([role isEqual:@"AXLink"])
			return NSCursor.pointingHandCursor;
		if ([role isEqual:@"AXWebArea"])
			return text ? NSCursor.IBeamCursor : NSCursor.arrowCursor;
		if (up == 0)
		{
			if ([@[ @"AXTextField", @"AXTextArea", @"AXComboBox" ] containsObject:role ?: @""])
				return NSCursor.IBeamCursor;
			if ([role isEqual:@"AXSplitter"])
				return [ax_value(e, kAXOrientationAttribute) isEqual:(__bridge NSString*)kAXVerticalOrientationValue]
				           ? NSCursor.resizeLeftRightCursor
				           : NSCursor.resizeUpDownCursor;
			text = [role isEqual:@"AXStaticText"];
		}
		if ([role isEqual:@"AXWindow"])
			break;
		el = ax_value(e, kAXParentAttribute);
	}
	return NSCursor.arrowCursor;
}

- (void)shapeAt:(CGPoint)p
{
	const CGRect all = desktop();
	os_unfair_lock_lock(&_frameLock);
	_shapeAt = CGPointMake(p.x + all.origin.x, p.y + all.origin.y);
	const BOOL waiting = _shapeWaiting;
	_shapeWaiting = YES;
	os_unfair_lock_unlock(&_frameLock);
	if (waiting)
		return;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), _shapeQueue, ^{
		os_unfair_lock_lock(&self->_frameLock);
		const CGPoint at = self->_shapeAt;
		self->_shapeWaiting = NO;
		os_unfair_lock_unlock(&self->_frameLock);
		self->_cursor.instead = cursor_over((__bridge AXUIElementRef)self->_app, at);
	});
}

// The app believes that it is active and this window key, whatever is in front
// at that Mac.
- (void)wake:(uint32_t)number
{
	if (_pid <= 0 || !number || ![self elementOf:number])
		return;
	pid_t front = 0;
	const BOOL inFront = front_process(&front) && front == _pid;
	const uint32_t key = [self keyWindow];
	if (_steppedBack || (!inFront && (!_told || !atomic_load(&_active))))
	{
		mrdp_direct_set_active(_pid, number, true);
		atomic_store(&_active, true);
	}
	else if (key == number || [self owner:key] == number)
		return;
	else
	{
		// AppKit only takes another key window with a new start, and some apps
		// miss one that comes at once.
		mrdp_direct_set_active(_pid, key ?: number, false);
		usleep(40000);
		mrdp_direct_set_active(_pid, number, true);
	}
	mrdp_direct_make_key(_pid, number);
	_steppedBack = NO;
	_told = YES;
	_toldKey = number;
	_toldNs = mrdp_now_ns();
}

- (uint32_t)owner:(uint32_t)number
{
	os_unfair_lock_lock(&_frameLock);
	const uint32_t owner = _attached[@(number)].unsignedIntValue;
	os_unfair_lock_unlock(&_frameLock);
	return owner;
}

// The app's own word for it is some 50 ms old.
- (uint32_t)keyWindow
{
	if (_toldKey && mrdp_now_ns() - _toldNs < 300 * NSEC_PER_MSEC)
		return _toldKey;
	os_unfair_lock_lock(&_frameLock);
	const uint32_t key = _focused;
	os_unfair_lock_unlock(&_frameLock);
	return key;
}

- (id)elementOf:(uint32_t)number
{
	os_unfair_lock_lock(&_frameLock);
	id el = _elements[@(number)];
	os_unfair_lock_unlock(&_frameLock);
	return el;
}

- (MRDPWindowStream*)streamOf:(uint32_t)number
{
	os_unfair_lock_lock(&_frameLock);
	MRDPWindowStream* s = _streams[@(number)];
	os_unfair_lock_unlock(&_frameLock);
	return s;
}

- (BOOL)attached:(uint32_t)number
{
	os_unfair_lock_lock(&_frameLock);
	const BOOL yes = _attached[@(number)] != nil;
	os_unfair_lock_unlock(&_frameLock);
	return yes;
}

- (BOOL)menuOpen
{
	os_unfair_lock_lock(&_frameLock);
	const BOOL yes = _menus.count > 0;
	os_unfair_lock_unlock(&_frameLock);
	return yes;
}

// An open menu follows this Mac's own pointer and nothing else, so events that
// go past the pointer reach its items by accessibility. NO: not over a menu.
- (BOOL)menuItem:(id*)item at:(CGPoint)p
{
	*item = nil;
	const CGRect all = desktop();
	AXUIElementRef raw = NULL;
	if (AXUIElementCopyElementAtPosition((__bridge AXUIElementRef)_app, (float)(p.x + all.origin.x), (float)(p.y + all.origin.y),
	                                     &raw) != kAXErrorSuccess ||
	    !raw)
		return NO;
	id el = CFBridgingRelease(raw);
	for (int up = 0; el && up < 8; up++)
	{
		NSString* role = ax_value((__bridge AXUIElementRef)el, kAXRoleAttribute);
		if ([role isEqual:(__bridge NSString*)kAXMenuItemRole])
		{
			*item = el;
			return YES;
		}
		if ([role isEqual:(__bridge NSString*)kAXMenuRole])
			return YES;
		el = ax_value((__bridge AXUIElementRef)el, kAXParentAttribute);
	}
	return NO;
}

- (BOOL)overMenu:(CGPoint)p
{
	id item = nil;
	if (![self menuOpen] || ![self menuItem:&item at:p])
	{
		_lit = nil;
		return NO;
	}
	if (item && ![item isEqual:_lit])
		AXUIElementSetAttributeValue((__bridge AXUIElementRef)item, kAXSelectedAttribute, kCFBooleanTrue);
	_lit = item;
	return YES;
}

// The window under a point of the desktop (0: not known).
static uint32_t window_under(CGPoint p)
{
	typedef CGError (*find)(int, int, int, int, CGPoint*, CGPoint*, uint32_t*, int*);
	static find call;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		call = mrdp_skylight("SLSFindWindowAndOwner");
	});
	uint32_t number = 0;
	int owner = 0;
	CGPoint inside;
	const int me = mrdp_skylight_connection();
	if (!call || call(me, 0, 1, 0, &p, &inside, &number, &owner) != kCGErrorSuccess)
		return 0;
	for (int i = 0; i < 16 && mrdp_guide_window(number); i++)
		if (call(me, (int)number, -1, 0, &p, &inside, &number, &owner) != kCGErrorSuccess)
			return 0;
	return mrdp_guide_window(number) ? 0 : number;
}

static void raise_focused(pid_t pid, uint32_t number)
{
	id app = CFBridgingRelease(AXUIElementCreateApplication(pid));
	AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)app, 0.5f);
	id window = ax_value((__bridge AXUIElementRef)app, kAXFocusedWindowAttribute);
	if (window && ax_window_number((__bridge AXUIElementRef)window) == number)
		AXUIElementPerformAction((__bridge AXUIElementRef)window, kAXRaiseAction);
}

static BOOL bring_front(pid_t pid, uint32_t window)
{
	typedef OSStatus (*psn_fn)(pid_t, ProcessSerialNumber*);
	typedef CGError (*front_fn)(ProcessSerialNumber*, uint32_t, uint32_t);
	static psn_fn getPSN;
	static front_fn setFront;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		getPSN = dlsym(RTLD_DEFAULT, "GetProcessForPID");
		setFront = mrdp_skylight("_SLPSSetFrontProcessWithOptions");
	});
	ProcessSerialNumber psn = { 0 };
	if (!getPSN || !setFront || !mrdp_direct_available() || getPSN(pid, &psn) != noErr)
		return NO;
	const uint32_t userGenerated = 0x200;
	setFront(&psn, window, userGenerated);
	mrdp_direct_make_key(pid, window);
	return YES;
}

// Makes a window the key one of the app in front, without the app's other
// windows coming along.
- (void)focus:(uint32_t)number
{
	id el = [self elementOf:number];
	if (!el || _pid <= 0)
		return;
	if (!bring_front(_pid, number))
		[_running activateWithOptions:0];
	AXUIElementPerformAction((__bridge AXUIElementRef)el, kAXRaiseAction);
	[self raised:number];
}

// Whether a window of the app is in front of this one of another.
- (BOOL)isOver:(uint32_t)other
{
	NSArray* list = CFBridgingRelease(CGWindowListCopyWindowInfo(
	    kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
	for (NSDictionary* w in list)
	{
		if ([w[(__bridge NSString*)kCGWindowLayer] intValue] != 0)
			continue;
		if ([w[(__bridge NSString*)kCGWindowNumber] unsignedIntValue] == other)
			return NO;
		if ([w[(__bridge NSString*)kCGWindowOwnerPID] intValue] == _pid)
			return YES;
	}
	return NO;
}

// Queue. macOS takes a tooltip away when its own pointer moves, so one can
// still be there when the pointer comes back to its button.
- (BOOL)past:(NSNumber*)number of:(MRDPRemoteWindow*)w size:(CGSize)size
{
	os_unfair_lock_lock(&_frameLock);
	const CGPoint now = _shapeAt;
	os_unfair_lock_unlock(&_frameLock);
	NSValue* before = _pastTips[number];
	if (before)
	{
		const CGRect r = NSRectToCGRect(before.rectValue);
		if (CGSizeEqualToSize(r.size, size) && hypot(now.x - r.origin.x, now.y - r.origin.y) > 20)
			return YES;
		[_pastTips removeObjectForKey:number];
	}
	if (!w || !_direct || _borrowed)
		return NO;
	if (hypot(now.x - w.at.x, now.y - w.at.y) < 50)
		return NO;
	_pastTips[number] = [NSValue valueWithRect:NSMakeRect(w.at.x, w.at.y, size.width, size.height)];
	return YES;
}

// Now and then macOS brings a window up over the app in use at this Mac, though
// the app was only told of a click. It goes back under.
- (void)keepOrder
{
	atomic_store(&_orderUntil, mrdp_now_ns() + 3 * NSEC_PER_SEC);
	if (atomic_exchange(&_ordering, true))
		return;
	pid_t front = 0;
	const uint32_t top = front_process(&front) && front != _pid ? top_window(front) : 0;
	if (top && ![self isOver:top])
		[self keep:top of:front];
	else
		atomic_store(&_ordering, false);
}

- (void)keep:(uint32_t)top of:(pid_t)front
{
	const BOOL late = mrdp_now_ns() + 2 * NSEC_PER_SEC > atomic_load(&_orderUntil);
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (late ? 120 : 40) * (int64_t)NSEC_PER_MSEC), _orderQueue, ^{
		pid_t now = 0;
		const uint32_t there = front_process(&now) && now != self->_pid ? top_window(now) : 0;
		const BOOL changed = there && (there != top || now != front);
		const BOOL over = there && [self isOver:there];
		if (over && !changed)
		{
			const uint64_t begun = mrdp_now_ns();
			raise_focused(front, top);
			MRDP_DBG("%s: window %u goes back on top, %s, in %.0f ms", self->_name.UTF8String, top, [self isOver:top] ? "not yet" : "done",
			         (mrdp_now_ns() - begun) / 1e6);
		}
		if (mrdp_now_ns() < atomic_load(&self->_orderUntil) && !atomic_load(&self->_stopped))
			[self keep:changed && !over ? there : top of:changed && !over ? now : front];
		else
			atomic_store(&self->_ordering, false);
	});
}

- (void)raised:(uint32_t)number
{
	_raised = number;
	_raisedNs = mrdp_now_ns();
}

// Whether another window is over this one where the event goes.
- (BOOL)covered:(uint32_t)number at:(CGPoint)p
{
	const CGRect all = desktop();
	const uint32_t under = window_under(CGPointMake(p.x + all.origin.x, p.y + all.origin.y));
	return under && under != number;
}

// The same, or about to be: a window comes up a little after it was told to.
- (BOOL)soonCovered:(uint32_t)number at:(CGPoint)p
{
	if ([self covered:number at:p])
		return YES;
	const uint64_t now = mrdp_now_ns();
	if (_raised == number || now - _raisedNs > 100 * NSEC_PER_MSEC)
		return NO;
	const CGRect all = desktop();
	os_unfair_lock_lock(&_frameLock);
	const CGRect f = NSRectToCGRect(_frames[@(_raised)].rectValue);
	os_unfair_lock_unlock(&_frameLock);
	if (!CGRectContainsPoint(f, CGPointMake(p.x + all.origin.x, p.y + all.origin.y)))
		return NO;
	while (![self covered:number at:p])
	{
		if (mrdp_now_ns() - now > 60 * NSEC_PER_MSEC)
			return NO;
		usleep(2000);
	}
	return YES;
}

// The window that was key before one was scrolled is key again.
- (void)giveBack
{
	const uint32_t number = atomic_load(&_lentTo);
	const uint64_t loan = ++_loan;
	if (!number)
		return;
	if (_lender && _lender != number)
		[self focus:_lender];
	else if (!_lender)
		[self stepBack];
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), _inputQueue, ^{
		if (self->_loan == loan)
			atomic_store(&self->_lentTo, 0);
	});
}

// After the last of a scroll's events.
- (void)giveBackSoon
{
	if (!atomic_load(&_lentTo))
		return;
	const uint64_t loan = ++_loan;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), _inputQueue, ^{
		if (self->_loan == loan)
			[self giveBack];
	});
}

// The viewer's side chose a window: nothing to give back.
- (void)keep
{
	_loan++;
	atomic_store(&_lentTo, 0);
}

// WindowServer puts a raised window in front a moment after it is asked to.
- (BOOL)wait:(int)ms forUncovered:(uint32_t)number at:(CGPoint)p
{
	const uint64_t end = mrdp_now_ns() + (uint64_t)ms * NSEC_PER_MSEC;
	while ([self covered:number at:p])
	{
		if (mrdp_now_ns() > end)
			return NO;
		usleep(2000);
	}
	return YES;
}

// The wheel turns what is under the pointer, whichever window is in use. Over
// there it has to be uncovered for that, which nobody sees.
- (void)uncover:(uint32_t)number at:(CGPoint)p
{
	if ([self attached:number] || ![self soonCovered:number at:p])
		return;
	id el = [self elementOf:number];
	if (!el)
		return;
	const uint64_t from = mrdp_now_ns();
	// Something stays above it: scroll what is there rather than wait each time.
	if (number == _stuck && from - _stuckNs < 2000000000ull)
		return;
	if (!atomic_load(&_lentTo))
	{
		pid_t pid = 0;
		os_unfair_lock_lock(&_frameLock);
		_lender = front_process(&pid) && pid == _pid ? _key : 0;
		os_unfair_lock_unlock(&_frameLock);
	}
	atomic_store(&_lentTo, number);
	AXUIElementPerformAction((__bridge AXUIElementRef)el, kAXRaiseAction);
	[self raised:number];
	BOOL done = [self wait:60 forUncovered:number at:p];
	if (!done)
	{
		[self focus:number];
		done = [self wait:100 forUncovered:number at:p];
	}
	if (!done)
	{
		_stuck = number;
		_stuckNs = mrdp_now_ns();
	}
	const uint32_t over = done ? 0 : window_under(CGPointMake(p.x + desktop().origin.x, p.y + desktop().origin.y));
	NSArray* what = over ? CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, over)) : nil;
	MRDP_DBG("%s: window %u uncovered to scroll it: %d, %.0f ms %s", _name.UTF8String, number, done,
	         (double)(mrdp_now_ns() - from) / 1e6, over ? what.firstObject ? [what.firstObject description].UTF8String : "unlisted" : "");
}

// Keys go to whichever app is in front: this one, before a key of its own.
- (void)hold
{
	if (_direct)
	{
		os_unfair_lock_lock(&_frameLock);
		const uint32_t window = _focused ?: _key;
		os_unfair_lock_unlock(&_frameLock);
		[self wake:_toldKey && [self keyWindow] == _toldKey ? _toldKey : window];
		return;
	}
	if (atomic_load(&_lentTo))
		[self giveBack];
	pid_t pid = 0;
	if (!front_process(&pid) || pid == _pid)
		return;
	os_unfair_lock_lock(&_frameLock);
	const uint32_t key = _key;
	os_unfair_lock_unlock(&_frameLock);
	if (key)
		[self focus:key];
}

// Another app is in use on the viewer's side: macrdp itself, which has no
// windows, takes the app's place here, so that its windows look inactive.
- (void)stepBack
{
	if (_direct)
	{
		[self leave];
		if (_told)
		{
			mrdp_direct_set_active(_pid, _toldKey, false);
			_steppedBack = YES;
		}
		_told = NO;
		_toldKey = 0;
		return;
	}
	pid_t pid = 0;
	if (!front_process(&pid) || pid != _pid)
		return;
	typedef OSStatus (*psn_fn)(pid_t, ProcessSerialNumber*);
	typedef CGError (*front_fn)(ProcessSerialNumber*, uint32_t, uint32_t);
	psn_fn getPSN = dlsym(RTLD_DEFAULT, "GetProcessForPID");
	front_fn setFront = mrdp_skylight("_SLPSSetFrontProcessWithOptions");
	ProcessSerialNumber psn = { 0 };
	const uint32_t noWindows = 0x400;
	if (getPSN && setFront && getPSN(getpid(), &psn) == noErr)
		setFront(&psn, 0, noWindows);
}

- (void)move:(uint32_t)number x:(double)x y:(double)y
{
	CGPoint p;
	if (_swallow || ![self point:&p in:number x:x y:y])
		return;
	// Over a covered window it would be a move over what covers it.
	if (!_direct && !_buttonDown && ![self attached:number] && [self covered:number at:p])
		return;
	if (_slider)
	{
		[self dragSliderTo:p];
		return;
	}
	if (_direct && !_borrowed)
	{
		if ([self overMenu:p])
			return;
		if (!_buttonDown)
		{
			[self enter:number at:p];
			[self shapeAt:p];
		}
		else if (_pressButton == 0 && !on_macos_27() && drag_count() != _dragCount)
		{
			[self dragAgain:number to:p];
			return;
		}
	}
	mrdp_input_move_to(_input, p.x, p.y);
}

- (void)dragSliderTo:(CGPoint)p
{
	const CGRect all = desktop();
	[_slider dragTo:CGPointMake(p.x + all.origin.x, p.y + all.origin.y)];
}

// ---- Drag and drop ----

// Before 27, macOS runs a drag and drop session by its own pointer and button, so one
// that begins in an app ends at once when only the app was told of the press.
// It is then made again with the pointer, which goes back afterwards.

- (void)borrow:(uint32_t)number at:(CGPoint)p
{
	_errand++;
	if (!_borrowed)
	{
		_home = own_pointer();
		_homeFront = 0;
		front_process(&_homeFront);
		_homeWindow = top_window(_homeFront);
		[self leave];
		_borrowed = YES;
		mrdp_input_aim(_input, 0, 0, CGPointZero);
		MRDP_DBG("%s: this Mac's pointer is in use for window %u", _name.UTF8String, number);
	}
	[self focus:number];
	[self wait:200 forUncovered:number at:p];
}

- (void)dragAgain:(uint32_t)number to:(CGPoint)p
{
	mrdp_input_button_at(_input, 0, false, p.x, p.y);
	for (int i = 0; i < 150 && dragging_window(); i++)
		usleep(10000);
	[self borrow:number at:_press];
	const NSInteger before = drag_count();
	mrdp_input_button_at(_input, 0, true, _press.x, _press.y);
	for (int i = 1; i <= 6; i++)
	{
		usleep(8000);
		mrdp_input_move_to(_input, _press.x + (p.x - _press.x) * i / 6, _press.y + (p.y - _press.y) * i / 6);
	}
	for (int i = 0; i < 150 && (drag_count() == before || !dragging_window()); i++)
		usleep(10000);
	mrdp_input_move_to(_input, p.x, p.y);
}

- (void)returnPointerAfter:(int)ms
{
	[self returnPointerAfter:ms errand:++_errand latest:mrdp_now_ns() + 3 * NSEC_PER_SEC];
}

// Not while what was dropped is still on its way.
- (void)returnPointerAfter:(int)ms errand:(uint64_t)errand latest:(uint64_t)latest
{
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * (int64_t)NSEC_PER_MSEC), _inputQueue, ^{
		if (self->_errand != errand || self->_buttonDown)
			return;
		if (dragging_window() && mrdp_now_ns() < latest)
			[self returnPointerAfter:50 errand:errand latest:latest];
		else
			[self returnPointer];
	});
}

- (void)returnPointer
{
	if (!_borrowed || !_input)
		return;
	// By an event, so that it comes after those of the drag.
	const CGRect all = desktop();
	mrdp_input_move_to(_input, _home.x - all.origin.x, _home.y - all.origin.y);
	_borrowed = NO;
	pid_t now = 0;
	if (!_homeFront || _homeFront == _pid || !front_process(&now) || now == _homeFront)
		return;
	bring_front(_homeFront, _homeWindow);
	raise_focused(_homeFront, _homeWindow);
	_told = NO;
	_toldKey = 0;
	[self hold];
}

// Whether a press there would only move the window: the title bar, or a
// toolbar's empty part.
- (BOOL)titleBarOf:(uint32_t)number at:(CGPoint)global y:(double)y
{
	if (y > TITLE_ZONE || y < 4)
		return NO;
	id window = [self elementOf:number];
	if (!window)
		return NO;
	AXUIElementRef raw = NULL;
	if (AXUIElementCopyElementAtPosition((__bridge AXUIElementRef)_app, (float)global.x, (float)global.y, &raw) !=
	        kAXErrorSuccess ||
	    !raw)
		return NO;
	id hit = CFBridgingRelease(raw);
	AXUIElementRef el = (__bridge AXUIElementRef)hit;
	NSString* role = ax_value(el, kAXRoleAttribute);
	if ([role isEqual:(__bridge NSString*)kAXWindowRole])
	{
		id bar = ax_value(el, CFSTR("AXToolbar"));
		CGRect b, w;
		double limit = 32;
		if (bar && ax_frame((__bridge AXUIElementRef)bar, &b) && ax_frame(el, &w))
			limit = MAX(limit, CGRectGetMaxY(b) - w.origin.y);
		return y <= limit;
	}
	if ([role isEqual:(__bridge NSString*)kAXToolbarRole])
		return YES;
	id parent = ax_value(el, kAXParentAttribute);
	NSString* above = parent ? ax_value((__bridge AXUIElementRef)parent, kAXRoleAttribute) : nil;
	const BOOL inBar = [above isEqual:(__bridge NSString*)kAXWindowRole] || [above isEqual:(__bridge NSString*)kAXToolbarRole];
	if ([role isEqual:(__bridge NSString*)kAXStaticTextRole])
		return inBar;
	if ([role isEqual:(__bridge NSString*)kAXGroupRole] && [above isEqual:(__bridge NSString*)kAXToolbarRole])
	{
		CFArrayRef actions = NULL;
		AXUIElementCopyActionNames(el, &actions);
		const BOOL plain = !actions || ![(__bridge NSArray*)actions containsObject:(__bridge NSString*)kAXPressAction];
		if (actions)
			CFRelease(actions);
		return plain;
	}
	return NO;
}

// What opens a dialog answers only once the dialog closes.
static void press_soon(AXUIElementRef el)
{
	AXUIElementSetMessagingTimeout(el, 0.5f);
	AXUIElementPerformAction(el, kAXPressAction);
}

- (void)button:(int)button down:(BOOL)down on:(uint32_t)number x:(double)x y:(double)y
{
	CGPoint p;
	if (![self point:&p in:number x:x y:y])
	{
		if (!down && !_swallow)
			[self releaseButtons];
		_swallow = _swallow && down;
		_buttonDown = NO;
		if (_borrowed)
			[self returnPointerAfter:150];
		return;
	}
	if (down)
		_swallow = NO;
	else
	{
		_buttonDown = NO;
		if (_swallow && button == 0)
		{
			_swallow = NO;
			return;
		}
		if (_slider && button == 0)
		{
			[self dragSliderTo:p];
			_slider = nil;
			return;
		}
		if (_borrowed)
		{
			// What is under the pointer has to hear of the drag before the drop.
			if (hypot(p.x - _press.x, p.y - _press.y) > 4)
			{
				mrdp_input_move_to(_input, p.x, p.y);
				usleep(200000);
			}
			mrdp_input_button_at(_input, button, false, p.x, p.y);
			[self returnPointerAfter:150];
			return;
		}
		// The release of the click that opened a menu, over it by now, picks nothing.
		const BOOL opened = !_pressInMenu && mrdp_now_ns() - _pressNs < DOUBLE_CLICK_NS && hypot(p.x - _press.x, p.y - _press.y) < 6;
		if (_direct && !opened && [self overMenu:p])
		{
			if (_lit)
				press_soon((__bridge AXUIElementRef)_lit);
			_lit = nil;
			mrdp_input_forget_buttons(_input);
			return;
		}
		mrdp_input_button_at(_input, button, false, p.x, p.y);
		return;
	}
	[self keep];
	if (_borrowed)
	{
		[self returnPointer];
		[self point:&p in:number x:x y:y];
	}
	_slider = nil;
	_press = p;
	_typing = _aim.pid == _pid ? (aim){ 0 } : _aim;
	_pressNs = mrdp_now_ns();
	_pressButton = button;
	_dragCount = _direct ? drag_count() : 0;
	_pressInMenu = _direct && [self overMenu:p];
	if (_pressInMenu)
		return;
	if (_direct)
	{
		if ([self panel:number])
			[self hold];
		else if (![self attached:number])
			[self wake:number];
		// Another process hears that the app is active a little after the app.
		while (_aim.pid != _pid && mrdp_now_ns() - _toldNs < 500 * NSEC_PER_MSEC)
			usleep(10000);
	}
	else if (![self attached:number] && [self soonCovered:number at:p])
	{
		[self focus:number];
		if (![self wait:200 forUncovered:number at:p])
			MRDP_DBG("%s: window %u is still covered by %u", _name.UTF8String, number,
			         window_under(CGPointMake(p.x + desktop().origin.x, p.y + desktop().origin.y)));
	}
	if (button == 0 && ![self attached:number])
	{
		const CGRect all = desktop();
		const CGPoint global = CGPointMake(p.x + all.origin.x, p.y + all.origin.y);
		if ([self titleBarOf:number at:global y:y])
		{
			const uint64_t now = mrdp_now_ns();
			const BOOL twice = now - _titlePressNs < DOUBLE_CLICK_NS && hypot(p.x - _titlePress.x, p.y - _titlePress.y) < 6;
			_titlePressNs = twice ? 0 : now;
			_titlePress = p;
			if (!twice)
			{
				_swallow = YES;
				NSMutableData* m = message(MSG_WINDOW_DRAG);
				put32(m, number);
				[self tell:finish(m)];
				return;
			}
			// The first click of the two never reached the app.
			mrdp_input_button_at(_input, 0, true, p.x, p.y);
			mrdp_input_button_at(_input, 0, false, p.x, p.y);
		}
	}
	_buttonDown = YES;
	if (_direct && button == 0 && _aim.pid == _pid)
	{
		const CGRect all = desktop();
		_slider = [MRDPSlider at:CGPointMake(p.x + all.origin.x, p.y + all.origin.y) of:(__bridge AXUIElementRef)_app];
		if (_slider)
			return;
	}
	mrdp_input_button_at(_input, button, true, p.x, p.y);
}

- (void)act:(int)action on:(uint32_t)number
{
	id found = [self elementOf:number];
	if (!found)
		return;
	AXUIElementRef el = (__bridge AXUIElementRef)found;
	switch (action)
	{
		case ACTION_CLOSE:
		{
			id b = ax_value(el, kAXCloseButtonAttribute);
			if (b)
				press_soon((__bridge AXUIElementRef)b);
			break;
		}
		case ACTION_ZOOM:
		{
			id b = ax_value(el, kAXZoomButtonAttribute);
			if (b)
				AXUIElementPerformAction((__bridge AXUIElementRef)b, CFSTR("AXZoomWindow"));
			break;
		}
		case ACTION_MINIMISE:
			AXUIElementSetAttributeValue(el, kAXMinimizedAttribute, kCFBooleanTrue);
			break;
		case ACTION_RESTORE:
			AXUIElementSetAttributeValue(el, kAXMinimizedAttribute, kCFBooleanFalse);
			if (_direct)
				[self wake:number];
			else
				[self focus:number];
			break;
		case ACTION_FULL_SCREEN:
			AXUIElementSetAttributeValue(el, CFSTR("AXFullScreen"), kCFBooleanTrue);
			break;
		case ACTION_LEAVE_FULL_SCREEN:
			AXUIElementSetAttributeValue(el, CFSTR("AXFullScreen"), kCFBooleanFalse);
			break;
		default:
			break;
	}
	[self soon];
}

// ---- Size ----

- (void)want:(uint32_t)number size:(CGSize)size
{
	@synchronized(_wanted)
	{
		const BOOL waiting = _wanted[@(number)] != nil;
		_wanted[@(number)] = [NSValue valueWithSize:NSSizeFromCGSize(size)];
		if (waiting)
			return;
	}
	dispatch_async(_sizeQueue, ^{
		CGSize s;
		@synchronized(self->_wanted)
		{
			s = NSSizeToCGSize(self->_wanted[@(number)].sizeValue);
			[self->_wanted removeObjectForKey:@(number)];
		}
		id el = [self elementOf:number];
		CGRect f;
		if (!el || !ax_frame((__bridge AXUIElementRef)el, &f))
			return;
		dispatch_async(self->_queue, ^{
			self->_windows[@(number)].askedNs = mrdp_now_ns();
		});
		// Room for it on its display, below the menu bar.
		const CGRect d = CGDisplayBounds(display_at(CGPointMake(CGRectGetMidX(f), f.origin.y + 10)));
		CGPoint o = f.origin;
		if (o.x + s.width > CGRectGetMaxX(d))
			o.x = MAX(d.origin.x, CGRectGetMaxX(d) - s.width);
		if (o.y + s.height > CGRectGetMaxY(d))
			o.y = MAX(d.origin.y + 25, CGRectGetMaxY(d) - s.height);
		if (!CGPointEqualToPoint(o, f.origin))
			ax_set_position((__bridge AXUIElementRef)el, o);
		ax_set_size((__bridge AXUIElementRef)el, s);
		[self soon];
	});
}

// ---- The clipboard ----

static BOOL carries(NSString* type)
{
	static NSArray* left;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		// Files stay on their Mac, and promises can't be kept from afar.
		left = @[
			@"dyn.", @"public.file-url", @"NSFilenamesPboardType", @"com.apple.finder.", @"com.apple.pasteboard.promised",
			@"Apple files promise", @"NSPromiseContentsPboardType", @"com.apple.NSFilePromise"
		];
	});
	for (NSString* p in left)
		if ([type hasPrefix:p])
			return NO;
	return YES;
}

// Items, each a count of types and then type, length and bytes.
NSData* mrdp_pasteboard_pack(NSPasteboard* pb)
{
	NSMutableData* out = [NSMutableData data];
	NSArray<NSPasteboardItem*>* items = pb.pasteboardItems;
	const NSUInteger n = MIN(items.count, (NSUInteger)64);
	put16(out, (uint16_t)n);
	NSUInteger total = 0;
	for (NSUInteger i = 0; i < n; i++)
	{
		NSMutableData* one = [NSMutableData data];
		uint16_t types = 0;
		for (NSString* type in items[i].types)
		{
			if (!carries(type))
				continue;
			NSData* data = [items[i] dataForType:type];
			if (!data || total + data.length > CLIPBOARD_MAX)
				continue;
			total += data.length;
			putstr(one, type.UTF8String);
			put32(one, (uint32_t)data.length);
			[one appendData:data];
			types++;
		}
		put16(out, types);
		[out appendData:one];
	}
	return total ? out : nil;
}

NSArray<NSPasteboardItem*>* mrdp_pasteboard_unpack(NSData* data)
{
	reader r = { data.bytes, data.length, false };
	NSMutableArray* items = [NSMutableArray array];
	const uint16_t n = get16(&r);
	for (uint16_t i = 0; i < n && !r.bad; i++)
	{
		NSPasteboardItem* item = [NSPasteboardItem new];
		const uint16_t types = get16(&r);
		for (uint16_t t = 0; t < types && !r.bad; t++)
		{
			char* type = getstr(&r);
			const uint32_t length = get32(&r);
			const uint8_t* bytes = take(&r, length);
			NSString* name = type ? [NSString stringWithUTF8String:type] : nil;
			if (bytes && name.length && carries(name))
				[item setData:[NSData dataWithBytes:bytes length:length] forType:name];
			free(type);
		}
		if (item.types.count)
			[items addObject:item];
	}
	return r.bad ? nil : items;
}

// Before anything that comes after it: a paste may be the next key.
- (void)setClipboard:(NSData*)data
{
	dispatch_async(_inputQueue, ^{
		dispatch_sync(dispatch_get_main_queue(), ^{
			NSArray* items = mrdp_pasteboard_unpack(data);
			if (!items.count)
				return;
			NSPasteboard* pb = NSPasteboard.generalPasteboard;
			self->_clipboardCount = [pb clearContents];
			self->_clipboardTries = 0;
			[pb writeObjects:items];
		});
	});
}

- (void)watchClipboard
{
	__weak MRDPRemoteApps* weak = self;
	dispatch_async(dispatch_get_main_queue(), ^{
		if (self->_clipboardTimer || atomic_load(&self->_stopped))
			return;
		self->_clipboardCount = NSPasteboard.generalPasteboard.changeCount;
		self->_clipboardTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
		dispatch_source_set_timer(self->_clipboardTimer, DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
		dispatch_source_set_event_handler(self->_clipboardTimer, ^{
			[weak clipboardTick];
		});
		dispatch_resume(self->_clipboardTimer);
	});
}

// Main queue.
- (void)clipboardTick
{
	NSPasteboard* pb = NSPasteboard.generalPasteboard;
	if (!_options.permission.controls)
	{
		_clipboardCount = pb.changeCount;
		_clipboardTries = 0;
		return;
	}
	// An app empties it first and fills it a moment later.
	if (pb.changeCount != _clipboardCount)
	{
		_clipboardCount = pb.changeCount;
		_clipboardTries = 40;
		return;
	}
	if (_clipboardTries <= 0)
		return;
	NSData* packed = mrdp_pasteboard_pack(pb);
	_clipboardTries = packed ? 0 : _clipboardTries - 1;
	if (!packed)
		return;
	NSMutableData* m = message(MSG_CLIPBOARD_CHANGED);
	[m appendData:packed];
	[self tell:finish(m)];
}

- (void)modeChanged
{
	const BOOL controls = _options.permission.controls;
	dispatch_async(_queue, ^{
		for (MRDPRemoteWindow* w in self->_windows.allValues)
			w.stream.showsPointer = !controls;
	});
	if (controls)
		return;
	dispatch_async(_inputQueue, ^{
		if (!self->_input)
			return;
		[self releaseAll];
		[self returnPointer];
		if (self->_direct)
			[self leave];
	});
}

- (BOOL)place:(CGPoint*)out in:(uint32_t)number x:(double)x y:(double)y
{
	os_unfair_lock_lock(&_frameLock);
	NSValue* v = _frames[@(number)];
	os_unfair_lock_unlock(&_frameLock);
	if (!v)
		return NO;
	const CGRect f = NSRectToCGRect(v.rectValue);
	*out = CGPointMake(f.origin.x + x, f.origin.y + y);
	const uint32_t under = window_under(*out);
	return !under || under == number;
}

- (void)limitKbps:(int)kbps
{
	dispatch_async(_queue, ^{
		self->_limitKbps = kbps;
		for (MRDPRemoteWindow* w in self->_windows.allValues)
			[w.stream limitKbps:kbps];
	});
}

// ---- The end ----

- (void)stop
{
	if (atomic_exchange(&_stopped, true))
		return;
	if (_watch)
		unwatch_windows(_watch);
	dispatch_sync(_queue, ^{
		if (self->_timer)
			dispatch_source_cancel(self->_timer);
		self->_timer = nil;
		for (MRDPRemoteWindow* w in self->_windows.allValues)
			[w.stream stop];
		[self->_windows removeAllObjects];
		[self->_sound stop];
		self->_sound = nil;
	});
	dispatch_sync(_inputQueue, ^{
		if (!self->_input)
			return;
		[self releaseAll];
		[self returnPointer];
		if (self->_direct)
			[self stepBack];
		mrdp_input_free(self->_input);
		self->_input = NULL;
	});
	[_cursor stop];
	dispatch_async(dispatch_get_main_queue(), ^{
		if (self->_clipboardTimer)
			dispatch_source_cancel(self->_clipboardTimer);
		self->_clipboardTimer = nil;
	});
	[_display invalidate];
	_display = nil;
}

@end

// ---- Requests ----

NSArray<NSString*>* mrdp_remoteapps_methods(void)
{
	return @[ @"apps.list", @"apps.icon", @"menu", @"menu.press" ];
}

static void add_apps(NSString* folder, int depth, NSMutableDictionary* found)
{
	NSFileManager* fm = NSFileManager.defaultManager;
	for (NSString* name in [fm contentsOfDirectoryAtPath:folder error:NULL])
	{
		if ([name hasPrefix:@"."])
			continue;
		NSString* path = [folder stringByAppendingPathComponent:name];
		if ([name.pathExtension isEqualToString:@"app"])
		{
			NSBundle* b = [NSBundle bundleWithPath:path];
			NSString* identifier = b.bundleIdentifier;
			if (!identifier || found[identifier])
				continue;
			NSString* shown = [fm displayNameAtPath:path];
			if ([shown hasSuffix:@".app"])
				shown = shown.stringByDeletingPathExtension;
			found[identifier] = [@{ @"name" : shown, @"bundleId" : identifier, @"path" : path } mutableCopy];
			continue;
		}
		BOOL isFolder = NO;
		if (depth > 0 && [fm fileExistsAtPath:path isDirectory:&isFolder] && isFolder)
			add_apps(path, depth - 1, found);
	}
}

static void apps_list(MRDPAppsReply reply)
{
	NSMutableDictionary<NSString*, NSMutableDictionary*>* found = [NSMutableDictionary dictionary];
	for (NSString* folder in @[ @"/Applications", @"/System/Applications", @"~/Applications" ])
		add_apps(folder.stringByExpandingTildeInPath, 1, found);
	found[@"com.apple.finder"] =
	    [@{ @"name" : @"Finder", @"bundleId" : @"com.apple.finder", @"path" : @"/System/Library/CoreServices/Finder.app" }
	        mutableCopy];
	dispatch_async(dispatch_get_main_queue(), ^{
		for (NSRunningApplication* a in NSWorkspace.sharedWorkspace.runningApplications)
		{
			if (a.activationPolicy != NSApplicationActivationPolicyRegular || !a.bundleIdentifier)
				continue;
			if (!found[a.bundleIdentifier])
				found[a.bundleIdentifier] = [@{
					@"name" : a.localizedName ?: a.bundleIdentifier,
					@"bundleId" : a.bundleIdentifier,
					@"path" : a.bundleURL.path ?: @"",
				} mutableCopy];
			found[a.bundleIdentifier][@"running"] = @YES;
		}
		NSArray* apps = [found.allValues sortedArrayUsingComparator:^(NSDictionary* a, NSDictionary* b) {
			return [a[@"name"] localizedStandardCompare:b[@"name"]];
		}];
		reply(YES, nil, @{ @"apps" : apps }, nil);
	});
}

static void app_icon(NSDictionary* args, MRDPAppsReply reply)
{
	NSString* path = [args[@"path"] isKindOfClass:NSString.class] ? args[@"path"] : nil;
	const NSInteger side = MIN(MAX([args[@"size"] isKindOfClass:NSNumber.class] ? [args[@"size"] integerValue] : 128, 16), 1024);
	if (!path)
		return reply(NO, @"Give the app's path.", nil, nil);
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSImage* icon = [NSWorkspace.sharedWorkspace iconForFile:path];
		NSBitmapImageRep* rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
		                                                                pixelsWide:side
		                                                                pixelsHigh:side
		                                                             bitsPerSample:8
		                                                           samplesPerPixel:4
		                                                                  hasAlpha:YES
		                                                                  isPlanar:NO
		                                                            colorSpaceName:NSDeviceRGBColorSpace
		                                                               bytesPerRow:0
		                                                              bitsPerPixel:0];
		[NSGraphicsContext saveGraphicsState];
		NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
		[icon drawInRect:NSMakeRect(0, 0, side, side)];
		[NSGraphicsContext restoreGraphicsState];
		NSData* png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
		if (png)
			reply(YES, nil, @{ @"size" : @(side) }, png);
		else
			reply(NO, @"No icon.", nil, nil);
	});
}

// A menu's items: title, whether it can be picked, its mark and shortcut,
// and its submenu, down to a number of items in all.
static NSArray* menu_items(AXUIElementRef menu, NSString* path, int depth, int* left)
{
	NSArray* children = ax_value(menu, kAXChildrenAttribute);
	NSMutableArray* out = [NSMutableArray array];
	if (![children isKindOfClass:NSArray.class])
		return out;
	NSArray* names = @[
		(__bridge NSString*)kAXTitleAttribute, (__bridge NSString*)kAXEnabledAttribute, @"AXMenuItemMarkChar",
		@"AXMenuItemCmdChar", @"AXMenuItemCmdModifiers", @"AXMenuItemCmdVirtualKey", (__bridge NSString*)kAXChildrenAttribute
	];
	NSArray* keys = @[ @"title", @"enabled", @"mark", @"char", @"modifiers", @"key" ];
	for (NSUInteger i = 0; i < children.count && *left > 0; i++)
	{
		(*left)--;
		CFArrayRef raw = NULL;
		if (AXUIElementCopyMultipleAttributeValues((__bridge AXUIElementRef)children[i], (__bridge CFArrayRef)names, 0, &raw) !=
		        kAXErrorSuccess ||
		    !raw)
			continue;
		NSArray* values = CFBridgingRelease(raw);
		NSMutableDictionary* item = [NSMutableDictionary dictionary];
		NSString* own = path.length ? [NSString stringWithFormat:@"%@/%lu", path, (unsigned long)i]
		                            : [NSString stringWithFormat:@"%lu", (unsigned long)i];
		item[@"path"] = own;
		for (NSUInteger k = 0; k < keys.count && k < values.count; k++)
			if ([values[k] isKindOfClass:NSString.class] || [values[k] isKindOfClass:NSNumber.class])
				item[keys[k]] = values[k];
		NSArray* sub = values.count > keys.count ? values[keys.count] : nil;
		if ([sub isKindOfClass:NSArray.class] && sub.count)
		{
			item[@"submenu"] = @YES;
			if (depth > 0)
				item[@"items"] = menu_items((__bridge AXUIElementRef)sub[0], own, depth - 1, left);
		}
		[out addObject:item];
	}
	return out;
}

// The menu at a path ("": the menu bar; "3": its fourth menu; "3/5"...), and,
// with item, the item there.
static id menu_at(AXUIElementRef app, NSString* path, BOOL item)
{
	id at = ax_value(app, kAXMenuBarAttribute);
	NSArray<NSString*>* parts = path.length ? [path componentsSeparatedByString:@"/"] : @[];
	for (NSUInteger i = 0; at && i < parts.count; i++)
	{
		NSArray* children = ax_value((__bridge AXUIElementRef)at, kAXChildrenAttribute);
		const NSInteger k = parts[i].integerValue;
		at = [children isKindOfClass:NSArray.class] && k >= 0 && k < (NSInteger)children.count ? children[(NSUInteger)k] : nil;
		if (at && !(item && i + 1 == parts.count))
		{
			NSArray* menus = ax_value((__bridge AXUIElementRef)at, kAXChildrenAttribute);
			at = [menus isKindOfClass:NSArray.class] ? menus.firstObject : nil;
		}
	}
	return at;
}

static void menu_request(NSDictionary* args, BOOL press, MRDPAppsReply reply)
{
	const pid_t pid = [args[@"pid"] isKindOfClass:NSNumber.class] ? [args[@"pid"] intValue] : 0;
	NSString* path = [args[@"path"] isKindOfClass:NSString.class] ? args[@"path"] : @"";
	if (pid <= 0)
		return reply(NO, @"Give the app's pid.", nil, nil);
	id app = CFBridgingRelease(AXUIElementCreateApplication(pid));
	AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)app, 1.0f);
	id at = menu_at((__bridge AXUIElementRef)app, path, press);
	if (!at)
		return reply(NO, @"There is no such menu.", nil, nil);
	if (press)
	{
		NSString* title = ax_value((__bridge AXUIElementRef)at, kAXTitleAttribute);
		if ([args[@"title"] isKindOfClass:NSString.class] && ![title isEqual:args[@"title"]])
			return reply(NO, @"The menu has changed.", nil, nil);
		const AXError e = AXUIElementPerformAction((__bridge AXUIElementRef)at, kAXPressAction);
		// An item that opens a dialog answers only once the dialog closes.
		if (e != kAXErrorSuccess && e != kAXErrorCannotComplete)
			return reply(NO, [NSString stringWithFormat:@"The app refused (accessibility error %d).", (int)e], nil, nil);
		return reply(YES, nil, @{}, nil);
	}
	int left = 4000;
	const int depth = [args[@"depth"] isKindOfClass:NSNumber.class] ? [args[@"depth"] intValue] : 4;
	reply(YES, nil, @{ @"items" : menu_items((__bridge AXUIElementRef)at, path, depth, &left), @"truncated" : @(left <= 0) }, nil);
}

BOOL mrdp_remoteapps_request(NSString* method, NSDictionary* args, MRDPAppsReply reply)
{
	if (![mrdp_remoteapps_methods() containsObject:method])
		return NO;
	static dispatch_queue_t q;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		q = dispatch_queue_create("macrdp.apps.requests", DISPATCH_QUEUE_CONCURRENT);
	});
	dispatch_async(q, ^{
		if ([method isEqualToString:@"apps.list"])
			apps_list(reply);
		else if ([method isEqualToString:@"apps.icon"])
			app_icon(args, reply);
		else
			menu_request(args, [method isEqualToString:@"menu.press"], reply);
	});
	return YES;
}
