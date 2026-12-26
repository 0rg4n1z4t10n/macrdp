// macrdp: being let in by the person at this Mac. See ask.h.

#import "ask.h"

#import <AppKit/AppKit.h>

#include <arpa/inet.h>
#include <os/lock.h>

#include "askcode.h"
#include "input.h"
#include "log.h"

int mrdp_ask_seconds = 120;

static const double kAcceptAfter = 1.0; // a click meant for what was there before is not an answer

static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static mrdp_ask_limits g_limits;
static __weak MRDPAsk* g_asking;
static BOOL g_allowed;

NSString* const mrdp_ask_not_allowed =
    @"That Mac takes no requests. The person there can allow them in macrdp's menu, with Let People Ask to "
    @"Connect. Or sign in with the Mac's password.";

@interface MRDPAsk ()
@property(atomic) BOOL isAnswered;
- (void)finish:(mrdp_mode)mode why:(NSString*)why;
@end

static double now_s(void)
{
	return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9;
}

void mrdp_ask_pause(double seconds)
{
	os_unfair_lock_lock(&g_lock);
	if (seconds > 0)
		g_limits.pausedUntil = now_s() + seconds;
	else
		memset(&g_limits, 0, sizeof(g_limits));
	os_unfair_lock_unlock(&g_lock);
	MRDP_INFO("ask: %s", seconds > 0 ? "no requests for a while" : "taking requests again");
}

void mrdp_ask_allow(BOOL allow)
{
	os_unfair_lock_lock(&g_lock);
	g_allowed = allow;
	MRDPAsk* asking = allow ? nil : g_asking;
	os_unfair_lock_unlock(&g_lock);
	[asking finish:0 why:mrdp_ask_not_allowed];
}

BOOL mrdp_ask_allowed(void)
{
	os_unfair_lock_lock(&g_lock);
	const BOOL allowed = g_allowed;
	os_unfair_lock_unlock(&g_lock);
	return allowed;
}

double mrdp_ask_paused(void)
{
	os_unfair_lock_lock(&g_lock);
	const double left = g_limits.pausedUntil - now_s();
	os_unfair_lock_unlock(&g_lock);
	return MAX(left, 0);
}

NSString* mrdp_ask_nobody_there(void)
{
	NSDictionary* s = CFBridgingRelease(CGSessionCopyCurrentDictionary());
	if (![s[(__bridge NSString*)kCGSessionOnConsoleKey] boolValue])
		return @"Nobody can accept: another user is on that Mac's screen. Sign in with its password instead.";
	if ([s[@"CGSSessionScreenIsLocked"] boolValue])
		return @"Nobody can accept: that Mac is locked. Sign in with its password instead.";
	return nil;
}

// A name as someone else typed it: one line, nothing invisible or that turns the text around, not long.
static NSString* clean(NSString* name)
{
	NSMutableCharacterSet* bad = [NSCharacterSet.controlCharacterSet mutableCopy]; // Cc and Cf
	[bad formUnionWithCharacterSet:NSCharacterSet.newlineCharacterSet];
	[bad formUnionWithCharacterSet:NSCharacterSet.illegalCharacterSet];
	[bad addCharactersInString:@"\"\u201c\u201d\u201e\u201f\u00ab\u00bb"];
	NSString* s = [[name componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@" "];
	NSMutableArray* words = [NSMutableArray array];
	for (NSString* w in [s componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet])
		if (w.length)
			[words addObject:w];
	s = [words componentsJoinedByString:@" "];
	if (s.length > 40)
		s = [[s substringToIndex:[s rangeOfComposedCharacterSequenceAtIndex:39].location] stringByAppendingString:@"\u2026"];
	return s.length ? s : @"Someone";
}

static NSString* place_of(NSString* address)
{
	struct in_addr v4;
	struct in6_addr v6;
	BOOL near = NO;
	if (inet_pton(AF_INET, address.UTF8String, &v4) == 1)
	{
		const uint32_t a = ntohl(v4.s_addr);
		if (a >> 24 == 127)
			return @"this Mac itself";
		near = a >> 24 == 10 || a >> 20 == 0xac1 || a >> 16 == 0xc0a8 || a >> 16 == 0xa9fe;
	}
	else if (inet_pton(AF_INET6, address.UTF8String, &v6) == 1)
	{
		if (IN6_IS_ADDR_LOOPBACK(&v6))
			return @"this Mac itself";
		near = IN6_IS_ADDR_LINKLOCAL(&v6) || (v6.s6_addr[0] & 0xfe) == 0xfc;
	}
	return near ? [NSString stringWithFormat:@"%@, on a local network", address] : address;
}

static NSString* what_it_may(mrdp_mode m)
{
	return m == MRDP_CONTROL ? @"They can use this Mac as if they sat at it, until you stop them."
	       : m == MRDP_GUIDE ? @"They see this Mac\u2019s screen and can point at things on it."
	                         : @"They see this Mac\u2019s screen, and can\u2019t click or type.";
}

// ---- Panels that only this Mac's own mouse and keyboard work ----

// An event some program made, such as macrdp for whoever is connected, and not this Mac's own devices.
static BOOL made_by_a_program(NSEvent* event)
{
	CGEventRef e = event.CGEvent;
	if (!e)
		return YES;
	const int64_t pid = CGEventGetIntegerValueField(e, kCGEventSourceUnixProcessID);
	const int64_t mark = CGEventGetIntegerValueField(e, kCGEventSourceUserData);
	MRDP_DBG("ask: an event of type %d from process %lld, mark %llx", (int)event.type, pid, mark);
	return pid != 0 || mark == MRDP_INPUT_MARK;
}

@interface MRDPOwnPanel : NSPanel
@property(nonatomic) BOOL handlingOwn; // while one of this Mac's own events is handled
@property(copy) void (^onRefused)(void);
@end

@implementation MRDPOwnPanel

- (instancetype)initTitled:(BOOL)titled
{
	const NSWindowStyleMask style = NSWindowStyleMaskNonactivatingPanel | NSWindowStyleMaskFullSizeContentView |
	                                NSWindowStyleMaskTitled;
	if (!(self = [super initWithContentRect:NSMakeRect(0, 0, 100, 100) styleMask:style
	                                backing:NSBackingStoreBuffered defer:NO]))
		return nil;
	self.title = @"macrdp";
	self.titleVisibility = titled ? NSWindowTitleVisible : NSWindowTitleHidden;
	self.titlebarAppearsTransparent = YES;
	self.movableByWindowBackground = YES;
	self.releasedWhenClosed = NO;
	self.hidesOnDeactivate = NO;
	self.canHide = NO;
	self.becomesKeyOnlyIfNeeded = YES;
	self.level = NSStatusWindowLevel;
	self.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
	                          NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
	return self;
}

- (void)sendEvent:(NSEvent*)event
{
	switch (event.type)
	{
		case NSEventTypeLeftMouseDown:
		case NSEventTypeRightMouseDown:
		case NSEventTypeOtherMouseDown:
		case NSEventTypeLeftMouseUp:
		case NSEventTypeKeyDown:
		case NSEventTypeKeyUp:
		{
			if (made_by_a_program(event))
			{
				if (event.type != NSEventTypeLeftMouseUp && event.type != NSEventTypeKeyUp && self.onRefused)
					self.onRefused();
				return;
			}
			const BOOL before = self.handlingOwn;
			self.handlingOwn = YES;
			[super sendEvent:event];
			self.handlingOwn = before;
			return;
		}
		default:
			[super sendEvent:event];
	}
}

// Whether what is happening is this person's doing. Accessibility (VoiceOver, Voice Control) presses
// buttons with no event of its own; that is only taken while nobody is connected who could be doing it.
- (BOOL)byPersonHere
{
	return self.handlingOwn || MRDPPermission.all.count == 0;
}

@end

static NSTextField* text(NSString* s, NSFont* font, NSColor* colour)
{
	NSTextField* t = [NSTextField wrappingLabelWithString:s];
	t.font = font;
	t.textColor = colour;
	t.selectable = NO;
	[t setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
	return t;
}

static NSArray<NSString*>* mode_names(void)
{
	return @[ @"Only Watch", @"Point Things Out", @"Control" ];
}

static NSScreen* menu_bar_screen(void)
{
	return NSScreen.screens.firstObject ?: NSScreen.mainScreen;
}

// ---- The popup ----

@implementation MRDPAsk
{
	NSString* _address;
	uint32_t _code;
	void (^_answered)(void);

	// Main thread
	MRDPOwnPanel* _panel;
	NSTextField* _countdown;
	NSTextField* _may;
	BOOL _refused;
	NSSegmentedControl* _modes;
	NSButton* _accept;
	NSTimer* _timer;
	double _shownAt;
	mrdp_mode _picked;
	NSTextField* _title;
	NSStackView* _buttons;
	id _lockWatch;
	id _switchWatch;
	MRDPAsk* _self; // stays until answered or withdrawn
}

- (instancetype)initWithName:(NSString*)name
                     address:(NSString*)address
                        code:(uint32_t)code
                    answered:(void (^)(void))answered
{
	if (!(self = [super init]))
		return nil;
	_name = clean(name);
	_address = [address copy];
	_code = code;
	_answered = [answered copy];
	return self;
}

- (NSString*)begin
{
	NSString* why = mrdp_ask_nobody_there();
	if (why)
		return why;
	const double now = now_s();
	os_unfair_lock_lock(&g_lock);
	const BOOL allowed = g_allowed, busy = g_asking != nil;
	const double wait = busy ? 0 : mrdp_ask_wait(&g_limits, _address.UTF8String, now);
	if (allowed && !busy && wait <= 0)
	{
		g_asking = self;
		mrdp_ask_began(&g_limits, _address.UTF8String, now);
	}
	os_unfair_lock_unlock(&g_lock);
	if (!allowed)
		return mrdp_ask_not_allowed;
	if (busy)
		return @"Someone else is asking to connect to that Mac right now. Try again in a minute or two.";
	if (wait > 0)
	{
		MRDP_INFO("ask: %s has to wait %.0f s", _address.UTF8String, ceil(wait));
		return wait < 90 ? [NSString stringWithFormat:@"That Mac takes no requests for another %.0f seconds.", ceil(wait)]
		                 : [NSString stringWithFormat:@"That Mac takes no requests for another %.0f minutes.", ceil(wait / 60)];
	}
	MRDP_INFO("ask: \"%s\" at %s asks to be let in, code %06u", _name.UTF8String, _address.UTF8String, _code);
	dispatch_async(dispatch_get_main_queue(), ^{
		if (!self.isAnswered)
			[self show];
	});
	return nil;
}

- (void)withdraw
{
	[self finish:0 why:nil];
}

// Any thread; the first one counts.
- (void)finish:(mrdp_mode)mode why:(NSString*)why
{
	@synchronized(self)
	{
		if (self.isAnswered)
			return;
		_mode = mode;
		_why = why;
		self.isAnswered = YES;
	}
	os_unfair_lock_lock(&g_lock);
	g_asking = nil;
	mrdp_ask_ended(&g_limits, _address.UTF8String, mode != 0, now_s());
	os_unfair_lock_unlock(&g_lock);
	MRDP_INFO("ask: \"%s\" %s", _name.UTF8String,
	          mode ? [NSString stringWithFormat:@"was let in: %@", mode_names()[mode - 1]].UTF8String
	               : (why ? why.UTF8String : "left"));
	if (mode || why)
		_answered();
	dispatch_async(dispatch_get_main_queue(), ^{
		if (mode || why)
			return [self close];
		// Say so, rather than leave the place to whoever asks next.
		[self->_timer invalidate];
		self->_title.stringValue = [NSString stringWithFormat:@"\u201c%@\u201d is no longer asking", self->_name];
		self->_countdown.stringValue = @"The connection closed before you answered.";
		self->_modes.hidden = self->_may.hidden = self->_buttons.hidden = YES;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
			[self close];
		});
	});
}

- (void)close
{
	[_timer invalidate];
	_timer = nil;
	_countdown = _may = _title = nil;
	_modes = nil;
	_accept = nil;
	_buttons = nil;
	if (_lockWatch)
		[NSDistributedNotificationCenter.defaultCenter removeObserver:_lockWatch];
	if (_switchWatch)
		[NSWorkspace.sharedWorkspace.notificationCenter removeObserver:_switchWatch];
	_lockWatch = _switchWatch = nil;
	[_panel orderOut:nil];
	_panel = nil;
	_self = nil;
}

- (void)show
{
	_self = self;
	_panel = [[MRDPOwnPanel alloc] initTitled:NO];
	__weak MRDPAsk* weak = self;
	_panel.onRefused = ^{
		[weak refused];
	};

	NSTextField* title = _title = text([NSString stringWithFormat:@"\u201c%@\u201d wants to connect to this Mac", _name],
	                          [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold], NSColor.labelColor);
	NSTextField* body = text([NSString stringWithFormat:@"The request comes from %@. Anyone can type any name, so have them "
	                                                    @"read you the code on their screen. Accept only if it is this one:",
	                                                    place_of(_address)],
	                         [NSFont systemFontOfSize:13], NSColor.secondaryLabelColor);
	NSTextField* code = text([NSString stringWithFormat:@"%03u %03u", _code / 1000, _code % 1000],
	                         [NSFont monospacedDigitSystemFontOfSize:34 weight:NSFontWeightMedium], NSColor.labelColor);
	code.accessibilityIdentifier = @"macrdp.ask.code";

	const mrdp_mode most = mrdp_modes_most();
	_modes = [NSSegmentedControl segmentedControlWithLabels:[mode_names() subarrayWithRange:NSMakeRange(0, most)]
	                                           trackingMode:NSSegmentSwitchTrackingSelectOne
	                                                 target:self
	                                                 action:@selector(modeChosen:)];
	_picked = MRDP_WATCH;
	_modes.selectedSegment = _picked - 1;
	_modes.accessibilityLabel = @"What they may do";
	_may = text(what_it_may(MRDP_WATCH), [NSFont systemFontOfSize:12], NSColor.secondaryLabelColor);

	_countdown = text(@"", [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular], NSColor.tertiaryLabelColor);

	NSButton* hour = [NSButton buttonWithTitle:@"Decline, and No Requests for an Hour" target:self action:@selector(declineForAnHour:)];
	hour.controlSize = NSControlSizeSmall;
	hour.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
	NSButton* decline = [NSButton buttonWithTitle:@"Decline" target:self action:@selector(decline:)];
	_accept = [NSButton buttonWithTitle:@"Accept" target:self action:@selector(accept:)];
	_accept.enabled = NO;
	decline.controlSize = _accept.controlSize = NSControlSizeLarge;
	NSView* space = [NSView new];
	[space setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
	NSStackView* buttons = _buttons = [NSStackView stackViewWithViews:@[ hour, space, decline, _accept ]];

	NSStackView* all = [NSStackView stackViewWithViews:@[ title, body, code, _modes, _may, _countdown, buttons ]];
	all.orientation = NSUserInterfaceLayoutOrientationVertical;
	all.alignment = NSLayoutAttributeLeading;
	all.spacing = 10;
	all.edgeInsets = NSEdgeInsetsMake(22, 22, 18, 22);
	[all setCustomSpacing:4 afterView:body];
	[all setCustomSpacing:6 afterView:_modes];
	[all setCustomSpacing:14 afterView:_countdown];
	all.translatesAutoresizingMaskIntoConstraints = NO;
	[all.widthAnchor constraintEqualToConstant:440].active = YES;
	[buttons.widthAnchor constraintEqualToAnchor:all.widthAnchor constant:-44].active = YES;
	for (NSTextField* t in @[ title, body, _may, _countdown ])
		t.preferredMaxLayoutWidth = 396;
	_panel.contentView = all;
	[_panel setContentSize:all.fittingSize];
	const NSRect s = menu_bar_screen().visibleFrame;
	[_panel setFrameOrigin:NSMakePoint(NSMidX(s) - _panel.frame.size.width / 2,
	                                   NSMaxY(s) - _panel.frame.size.height - s.size.height * 0.12)];

	_shownAt = now_s();
	_timer = [NSTimer timerWithTimeInterval:0.25 repeats:YES block:^(NSTimer* t) {
		[weak tick];
	}];
	[NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
	void (^gone)(NSNotification*) = ^(NSNotification* n) {
		[weak finish:0 why:mrdp_ask_nobody_there() ?: @"Nobody can accept: that Mac was just locked."];
	};
	_lockWatch = [NSDistributedNotificationCenter.defaultCenter addObserverForName:@"com.apple.screenIsLocked" object:nil
	                                                                         queue:NSOperationQueue.mainQueue usingBlock:gone];
	_switchWatch = [NSWorkspace.sharedWorkspace.notificationCenter
	    addObserverForName:NSWorkspaceSessionDidResignActiveNotification object:nil queue:NSOperationQueue.mainQueue
	            usingBlock:gone];
	[self tick];
	[_panel orderFrontRegardless];
	[[NSSound soundNamed:@"Ping"] play];
	NSAccessibilityPostNotificationWithUserInfo(
	    NSApp, NSAccessibilityAnnouncementRequestedNotification,
	    @{ NSAccessibilityAnnouncementKey : [NSString stringWithFormat:@"%@ wants to connect to this Mac", _name],
	       NSAccessibilityPriorityKey : @(NSAccessibilityPriorityHigh) });
}

- (void)tick
{
	NSString* nobody = mrdp_ask_nobody_there();
	if (nobody)
		return [self finish:0 why:nobody];
	const double passed = now_s() - _shownAt;
	_accept.enabled = passed >= kAcceptAfter;
	const int left = MAX(0, mrdp_ask_seconds - (int)passed);
	_countdown.stringValue = [NSString stringWithFormat:@"%@Declines by itself in %d:%02d",
	                                                    _refused ? @"Use this Mac\u2019s own mouse or trackpad to answer. " : @"",
	                                                    left / 60, left % 60];
	if (left == 0)
		[self finish:0 why:@"Nobody answered at that Mac."];
}

- (void)refused
{
	MRDP_INFO("ask: ignored a click or key that this Mac's own mouse or keyboard did not make");
	_refused = YES;
	_countdown.textColor = NSColor.systemRedColor;
	[self tick];
}

- (void)modeChosen:(id)sender
{
	const mrdp_mode m = (mrdp_mode)(_modes.selectedSegment + 1);
	if (m > _picked && ![_panel byPersonHere])
	{
		_modes.selectedSegment = _picked - 1;
		return [self refused];
	}
	_picked = m;
	_may.stringValue = what_it_may(m);
}

- (void)accept:(id)sender
{
	if (![_panel byPersonHere])
		return [self refused];
	[self finish:MIN(_picked, mrdp_modes_most()) why:nil];
}

- (void)decline:(id)sender
{
	[self finish:0 why:@"The person at that Mac declined."];
}

- (void)declineForAnHour:(id)sender
{
	mrdp_ask_pause(3600);
	[self decline:sender];
}

@end

// ---- A visitor ----

@implementation MRDPVisit
{
	NSString* _address;
	MRDPPermission* _permission;
	BOOL _opened; // the menu of modes, by the person here
	id _openWatch;
	void (^_stop)(NSString*);
	MRDPOwnPanel* _panel;
	NSPopUpButton* _modes;
	NSTimer* _timer;
	id _lockWatch;
	id _switchWatch;
}

static NSMutableArray<MRDPVisit*>* g_visits; // main thread

+ (NSArray<MRDPVisit*>*)all
{
	return [g_visits copy] ?: @[];
}

- (instancetype)initWithName:(NSString*)name
                     address:(NSString*)address
                  permission:(MRDPPermission*)permission
                        stop:(void (^)(NSString*))stop
{
	if (!(self = [super init]))
		return nil;
	_name = [name copy];
	_address = [address copy];
	_permission = permission;
	_stop = [stop copy];
	dispatch_async(dispatch_get_main_queue(), ^{
		if (self->_stop)
			[self show];
	});
	return self;
}

- (void)show
{
	if (!g_visits)
		g_visits = [NSMutableArray array];
	[g_visits addObject:self];
	_panel = [[MRDPOwnPanel alloc] initTitled:NO];
	NSImageView* icon = [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:@"eye.fill"
	                                                              accessibilityDescription:@"Connected"]];
	icon.contentTintColor = NSColor.systemRedColor;
	NSTextField* who = [NSTextField labelWithString:[NSString stringWithFormat:@"\u201c%@\u201d sees this Mac", _name]];
	who.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
	_modes = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
	[_modes addItemsWithTitles:mode_names()];
	_modes.autoenablesItems = NO;
	_modes.target = self;
	_modes.action = @selector(modeChosen:);
	_modes.accessibilityLabel = @"What they may do";
	NSButton* stop = [NSButton buttonWithTitle:@"Stop" target:self action:@selector(stopPressed:)];
	stop.hasDestructiveAction = YES;
	NSStackView* all = [NSStackView stackViewWithViews:@[ icon, who, _modes, stop ]];
	all.edgeInsets = NSEdgeInsetsMake(8, 14, 8, 12);
	all.spacing = 10;
	_panel.contentView = all;
	[_panel setContentSize:all.fittingSize];
	const NSRect s = menu_bar_screen().visibleFrame;
	const CGFloat below = (CGFloat)(g_visits.count - 1) * (_panel.frame.size.height + 6);
	[_panel setFrameOrigin:NSMakePoint(NSMaxX(s) - _panel.frame.size.width - 12,
	                                   NSMaxY(s) - _panel.frame.size.height - 12 - below)];
	__weak MRDPVisit* weak = self;
	_openWatch = [NSNotificationCenter.defaultCenter addObserverForName:NSPopUpButtonWillPopUpNotification object:_modes
	                                                              queue:nil usingBlock:^(NSNotification* n) {
		MRDPVisit* v = weak;
		if (v)
			v->_opened = v->_panel.handlingOwn;
	}];
	_timer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer* t) {
		[weak update];
	}];
	[NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
	void (^gone)(NSNotification*) = ^(NSNotification* n) {
		[weak stop:@"The connection ended because that Mac was locked."];
	};
	_lockWatch = [NSDistributedNotificationCenter.defaultCenter addObserverForName:@"com.apple.screenIsLocked" object:nil
	                                                                         queue:NSOperationQueue.mainQueue usingBlock:gone];
	_switchWatch = [NSWorkspace.sharedWorkspace.notificationCenter
	    addObserverForName:NSWorkspaceSessionDidResignActiveNotification object:nil queue:NSOperationQueue.mainQueue
	            usingBlock:gone];
	[self update];
	[_panel orderFrontRegardless];
}

- (void)update
{
	if (mrdp_ask_nobody_there())
		return [self stop:@"The connection ended because that Mac was locked."];
	const mrdp_mode most = mrdp_modes_most();
	for (NSInteger i = 0; i < _modes.numberOfItems; i++)
		[_modes itemAtIndex:i].enabled = i < most;
	if (_modes.indexOfSelectedItem != _permission.most - 1)
		[_modes selectItemAtIndex:_permission.most - 1];
}

- (void)modeChosen:(id)sender
{
	const mrdp_mode m = (mrdp_mode)(_modes.indexOfSelectedItem + 1);
	const BOOL opened = _opened;
	_opened = NO;
	if (m > _permission.most && !opened)
		MRDP_INFO("ask: only this Mac's own mouse can let \"%s\" do more", _name.UTF8String);
	else
		_permission.most = MIN(m, mrdp_modes_most());
	[self update];
}

- (void)stopPressed:(id)sender
{
	[self stop];
}

- (void)stop
{
	// Asking again at once is not on.
	const double now = now_s();
	os_unfair_lock_lock(&g_lock);
	mrdp_ask_began(&g_limits, _address.UTF8String, now);
	mrdp_ask_ended(&g_limits, _address.UTF8String, false, now);
	os_unfair_lock_unlock(&g_lock);
	[self stop:@"The person at that Mac ended the connection."];
}

- (void)stop:(NSString*)why
{
	void (^stop)(NSString*) = _stop;
	_stop = nil;
	if (stop)
	{
		MRDP_INFO("ask: \"%s\": %s", _name.UTF8String, why.UTF8String);
		stop(why);
	}
	// Not at once: this may be the panel's own button.
	dispatch_async(dispatch_get_main_queue(), ^{
		[self close];
	});
}

- (void)ended
{
	dispatch_async(dispatch_get_main_queue(), ^{
		self->_stop = nil;
		[self close];
	});
}

- (void)close
{
	[_timer invalidate];
	_timer = nil;
	if (_lockWatch)
		[NSDistributedNotificationCenter.defaultCenter removeObserver:_lockWatch];
	if (_switchWatch)
		[NSWorkspace.sharedWorkspace.notificationCenter removeObserver:_switchWatch];
	_lockWatch = _switchWatch = nil;
	[_panel orderOut:nil];
	_panel = nil;
	_modes = nil;
	if (_openWatch)
		[NSNotificationCenter.defaultCenter removeObserver:_openWatch];
	_openWatch = nil;
	[g_visits removeObjectIdenticalTo:self];
}

@end
