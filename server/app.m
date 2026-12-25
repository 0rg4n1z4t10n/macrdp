// macrdp: running as a menu bar app. The server itself is the same as on the
// command line; this adds a menu bar item with its address, two settings,
// the permissions it needs and its log.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <stdio.h>
#include <stdlib.h>

#import "app.h"
#import "ask.h"
#import "capture.h"
#import "log.h"
#import "modes.h"
#include "settings.h"
#import "latencyclock.h"
#include "viewer.h"

static NSString* const kAsk = @"LetPeopleAsk";
static NSString* const kVirtualDisplay = @"VirtualDisplay";
static NSString* const kOthersMay = @"others-may"; // its own menu
static NSString* const kAVC444 = @"AVC444"; // before 0.0.8; now the codec setting

static NSString* setting_key(const mrdp_setting* setting)
{
	return [@"Setting." stringByAppendingString:@(setting->key)];
}

// The settings saved by the app, over the defaults.
static void load_settings(mrdp_config* config)
{
	NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
	for (int i = 0; i < mrdp_settings_count; i++)
	{
		const mrdp_setting* setting = &mrdp_settings[i];
		id saved = [d objectForKey:setting_key(setting)];
		if ([saved isKindOfClass:[NSNumber class]] && mrdp_setting_valid(setting, [saved intValue]))
			*mrdp_setting_field(config, setting) = [saved intValue];
	}
	if ([d boolForKey:kAVC444] && ![d objectForKey:@"Setting.codec"])
		config->codec = MRDP_CODEC_AVC444;
}

bool mrdp_app_mode(int argc)
{
	return argc == 1 && NSBundle.mainBundle.bundleIdentifier.length > 0 &&
	       [NSBundle.mainBundle.bundlePath hasSuffix:@".app"];
}

static NSString* log_path(void)
{
	return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/macrdp.log"];
}

void mrdp_app_prepare(bool appMode, mrdp_config* config)
{
	@autoreleasepool
	{
		// OpenSSL's legacy provider (MD4 and RC4, for NLA) ships inside the app.
		NSString* modules =
		    [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"ossl-modules"];
		if ([[NSFileManager defaultManager] fileExistsAtPath:modules])
			setenv("OPENSSL_MODULES", modules.fileSystemRepresentation, 0);
		if (!appMode)
			return;

		NSString* path = log_path();
		[[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
		                          withIntermediateDirectories:YES
		                                           attributes:nil
		                                                error:nil];
		if (freopen(path.fileSystemRepresentation, "a", stderr))
			setvbuf(stderr, NULL, _IOLBF, 0);
		fprintf(stderr, "\n");
		MRDP_INFO("macrdp %s starting",
		          [[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]
		              UTF8String] ?: "?");

		NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
		config->virtualDisplay = [d boolForKey:kVirtualDisplay];
		mrdp_ask_allow([d boolForKey:kAsk]);
		load_settings(config);
		char line[1024];
		mrdp_settings_describe(config, line, sizeof(line));
		MRDP_INFO("settings: %s", line);
	}
}

// The Mac's IPv4 addresses on its network interfaces.
static NSArray<NSString*>* addresses(void)
{
	NSMutableArray<NSString*>* list = [NSMutableArray array];
	struct ifaddrs* ifs = NULL;
	if (getifaddrs(&ifs) != 0)
		return list;
	for (struct ifaddrs* i = ifs; i; i = i->ifa_next)
	{
		if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET)
			continue;
		if ((i->ifa_flags & IFF_LOOPBACK) || !(i->ifa_flags & IFF_UP))
			continue;
		char buf[INET_ADDRSTRLEN];
		const struct sockaddr_in* a = (const struct sockaddr_in*)i->ifa_addr;
		if (inet_ntop(AF_INET, &a->sin_addr, buf, sizeof(buf)) && strncmp(buf, "169.254.", 8) != 0)
			[list addObject:@(buf)];
	}
	freeifaddrs(ifs);
	return list;
}

@interface MRDPAppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property(nonatomic) mrdp_config* config;
@property(nonatomic) long port;
@property(nonatomic) BOOL listening;
@property(nonatomic, strong) NSStatusItem* item;
@property(nonatomic) BOOL benchRunning;
@end

@implementation MRDPAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification*)note
{
	self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
	[self updateIcon];
	// Permissions can be given while macrdp runs; show the change.
	[NSTimer scheduledTimerWithTimeInterval:2.0
	                                repeats:YES
	                                  block:^(NSTimer* timer) {
		                                  [self updateIcon];
	                                  }];
	NSMenu* menu = [NSMenu new];
	menu.delegate = self;
	menu.autoenablesItems = NO;
	self.item.menu = menu;

	if (!self.listening)
	{
		NSAlert* alert = [NSAlert new];
		alert.messageText = @"macrdp cannot start";
		alert.informativeText = [NSString
		    stringWithFormat:@"Port %ld is in use by another program, so clients cannot connect.", self.port];
		[NSApp activateIgnoringOtherApps:YES];
		[alert runModal];
		return;
	}
	// macOS shows its own prompts for these; Screen Recording's was asked for
	// when the server started.
	NSDictionary* prompt = @{ (__bridge NSString*)kAXTrustedCheckOptionPrompt : @YES };
	AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)prompt);
}

// A warning sign in the menu bar while a permission is missing.
- (void)updateIcon
{
	const BOOL ok = mrdp_capture_has_access() && AXIsProcessTrusted();
	NSString* symbol = !ok ? @"exclamationmark.triangle" : MRDPVisit.all.count ? @"eye.fill" : @"display";
	NSImage* image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:@"macrdp"];
	image.template = YES;
	self.item.button.image = image;
	self.item.button.toolTip =
	    ok ? @"macrdp" : @"macrdp needs permission: open this menu to see which";
}

- (NSMenuItem*)add:(NSMenu*)menu title:(NSString*)title action:(SEL)action
{
	NSMenuItem* mi = [menu addItemWithTitle:title action:action keyEquivalent:@""];
	mi.target = self;
	mi.enabled = action != NULL;
	return mi;
}

- (NSMenuItem*)warn:(NSMenu*)menu title:(NSString*)title action:(SEL)action
{
	NSMenuItem* mi = [self add:menu title:title action:action];
	mi.image = [NSImage imageWithSystemSymbolName:@"exclamationmark.triangle.fill"
	                     accessibilityDescription:@"Warning"];
	mi.attributedTitle = [[NSAttributedString alloc]
	    initWithString:title
	        attributes:@{ NSFontAttributeName : [NSFont boldSystemFontOfSize:NSFont.systemFontSize] }];
	return mi;
}

- (void)menuNeedsUpdate:(NSMenu*)menu
{
	[menu removeAllItems];

	// What's missing comes first, since nothing works without it.
	const BOOL screen = mrdp_capture_has_access();
	const BOOL input = AXIsProcessTrusted();
	if (!screen)
	{
		[self warn:menu
		     title:@"Screen Recording is off: clients see nothing"
		    action:@selector(openScreenSettings:)];
		[self add:menu title:@"    Turn on macrdp in Screen & System Audio Recording…"
		       action:@selector(openScreenSettings:)];
		[self add:menu title:@"    Then reopen macrdp" action:@selector(reopen:)];
	}
	if (!input)
	{
		[self warn:menu
		     title:@"Accessibility is off: clients can't use the keyboard or mouse"
		    action:@selector(openAccessibilitySettings:)];
		[self add:menu title:@"    Turn on macrdp in Accessibility…"
		       action:@selector(openAccessibilitySettings:)];
	}
	if (!screen || !input)
	{
		// macrdp is signed ad hoc, so macOS ties each permission to one
		// build: after an update, the old switch can show as on and still
		// not count. Removing macrdp's entries lets it ask afresh.
		NSMenuItem* fix = [self add:menu
		                      title:@"    Already on? Clear macrdp's old permissions and ask again…"
		                     action:@selector(resetPermissions:)];
		fix.toolTip = @"After an update, macOS can show macrdp as allowed while the new version "
		              @"is not. This removes macrdp's own entries from Screen Recording and "
		              @"Accessibility, asks for both again and reopens macrdp.";
		[menu addItem:NSMenuItem.separatorItem];
	}
	NSArray<NSString*>* ips = addresses();
	if (!self.listening)
		[self add:menu title:[NSString stringWithFormat:@"Not running: port %ld is in use", self.port] action:NULL];
	else if (ips.count == 0)
		[self add:menu title:@"No network connection" action:NULL];
	else
	{
		[self add:menu title:@"Connect to:" action:NULL];
		for (NSString* ip in ips)
		{
			NSString* address = self.port == 3389 ? ip : [NSString stringWithFormat:@"%@:%ld", ip, self.port];
			NSMenuItem* mi = [self add:menu
			                     title:[NSString stringWithFormat:@"    %@  (click to copy)", address]
			                    action:@selector(copyAddress:)];
			mi.representedObject = address;
		}
		[self add:menu title:[NSString stringWithFormat:@"Sign in as %@ with your Mac password", NSUserName()]
		       action:NULL];
		const int viewers = mrdp_viewer_sessions();
		NSMenuItem* v = [self add:menu
		                    title:viewers > 0 ? [NSString stringWithFormat:@"macrdp Viewer: %d connected", viewers]
		                                      : @"macrdp Viewer finds this Mac by itself (port 3399)"
		                   action:NULL];
		v.toolTip = @"The macrdp Viewer app for iPhone, iPad and Mac connects over its own fast "
		            @"protocol (HEVC); other apps use RDP on the port above.";
	}
	NSMenuItem* ask = [self add:menu title:@"Let People Ask to Connect" action:@selector(toggleAsk:)];
	ask.state = mrdp_ask_allowed() ? NSControlStateValueOn : NSControlStateValueOff;
	ask.toolTip = @"Someone with macrdp Viewer can ask to connect without a password. A popup here shows who it "
	              @"is, and you accept or decline. The password still works too.";
	if (mrdp_ask_allowed() && mrdp_ask_paused() > 0)
		[self add:menu
		     title:[NSString stringWithFormat:@"    No requests for another %.0f minutes: take them again",
		                                      ceil(mrdp_ask_paused() / 60)]
		    action:@selector(resumeAsking:)];
	for (MRDPVisit* visit in MRDPVisit.all)
	{
		NSMenuItem* mi = [self add:menu
		                     title:[NSString stringWithFormat:@"    \u201c%@\u201d sees this Mac: stop", visit.name]
		                    action:@selector(stopVisit:)];
		mi.representedObject = visit;
	}
	[menu addItem:NSMenuItem.separatorItem];

	NSMenuItem* vd = [self add:menu
	                     title:@"Resize the Mac's Screen to the Client Window"
	                    action:@selector(toggleVirtualDisplay:)];
	vd.state = self.config->virtualDisplay ? NSControlStateValueOn : NSControlStateValueOff;
	vd.toolTip = @"Gives each session a virtual screen the size of the client's window, "
	             @"which the Mac's own screens mirror. Applies to new connections.";
	[self addOthers:menu];
	[self addSettings:menu];
	[menu addItem:NSMenuItem.separatorItem];

	if (screen)
		[self add:menu title:@"Screen Recording: on" action:NULL];
	if (input)
		[self add:menu title:@"Accessibility: on" action:NULL];
	NSMenuItem* bench = [self add:menu
	                        title:self.benchRunning ? @"Testing the Video Encoder\u2026"
	                                                : @"Test the Video Encoder"
	                       action:self.benchRunning ? NULL : @selector(testEncoder:)];
	bench.toolTip = @"Times H.264 and HEVC on this Mac's video encoder for about a minute and "
	                @"writes the results to the log. Best run with no one connected.";
	NSMenuItem* clock = [self add:menu title:@"Show the Latency Clock" action:@selector(toggleClock:)];
	clock.state = mrdp_latency_clock_shown() ? NSControlStateValueOn : NSControlStateValueOff;
	clock.toolTip = @"A clock to the millisecond: photograph the Mac and a client side by side to "
	                @"compare their times. The squares at the top left let the macrdp Viewer "
	                @"measure its latency by itself.";
	[self add:menu title:@"Show Log" action:@selector(showLog:)];
	[menu addItem:NSMenuItem.separatorItem];
	NSMenuItem* quit = [menu addItemWithTitle:@"Quit macrdp" action:@selector(terminate:) keyEquivalent:@"q"];
	quit.target = NSApp;
}

- (void)copyAddress:(NSMenuItem*)sender
{
	[NSPasteboard.generalPasteboard clearContents];
	[NSPasteboard.generalPasteboard setString:sender.representedObject forType:NSPasteboardTypeString];
}

- (void)toggleAsk:(NSMenuItem*)sender
{
	const BOOL allow = !mrdp_ask_allowed();
	mrdp_ask_allow(allow);
	[NSUserDefaults.standardUserDefaults setBool:allow forKey:kAsk];
	MRDP_INFO("macrdp Viewer %s ask to be let in", allow ? "can now" : "can no longer");
}

- (void)resumeAsking:(id)sender
{
	mrdp_ask_pause(0);
}

- (void)stopVisit:(NSMenuItem*)sender
{
	[(MRDPVisit*)sender.representedObject stop];
}

- (void)toggleVirtualDisplay:(NSMenuItem*)sender
{
	self.config->virtualDisplay = !self.config->virtualDisplay;
	[NSUserDefaults.standardUserDefaults setBool:self.config->virtualDisplay forKey:kVirtualDisplay];
}

// "Picture and Speed": every quality and speed setting, each a submenu of
// its choices, so they can be tried without a new build.
- (void)addSettings:(NSMenu*)menu
{
	NSMenuItem* top = [self add:menu title:@"Picture and Speed" action:NULL];
	top.enabled = YES;
	NSMenu* sub = [NSMenu new];
	sub.autoenablesItems = NO;
	top.submenu = sub;
	[self add:sub title:@"Changes apply to the next connection" action:NULL];
	[sub addItem:NSMenuItem.separatorItem];
	BOOL changed = NO;
	for (int i = 0; i < mrdp_settings_count; i++)
	{
		const mrdp_setting* setting = &mrdp_settings[i];
		if ([kOthersMay isEqual:@(setting->key)])
			continue;
		changed |= *mrdp_setting_field(self.config, setting) != setting->defaultValue;
		[self add:sub setting:i];
	}
	[sub addItem:NSMenuItem.separatorItem];
	[self add:sub title:@"Restore the Defaults" action:changed ? @selector(restoreSettings:) : NULL];
}

- (void)add:(NSMenu*)sub setting:(int)i
{
	const mrdp_setting* setting = &mrdp_settings[i];
	const int value = *mrdp_setting_field(self.config, setting);
	const mrdp_choice* current = mrdp_setting_choice(setting, value);
	NSString* now = current ? @(current->label) : [NSString stringWithFormat:@"%d", value];
	NSMenuItem* item = [self add:sub
	                       title:[NSString stringWithFormat:@"%s: %@", setting->title, now]
	                      action:NULL];
	item.enabled = YES;
	item.toolTip = @(setting->help);
	NSMenu* choices = [NSMenu new];
	choices.autoenablesItems = NO;
	for (int c = 0; c < setting->count; c++)
	{
		const mrdp_choice* choice = &setting->choices[c];
		NSString* label = @(choice->label);
		if (choice->value == setting->defaultValue)
			label = [label stringByAppendingString:@" (default)"];
		NSMenuItem* mi = [self add:choices title:label action:@selector(chooseSetting:)];
		mi.tag = i * 100 + c;
		mi.state = choice->value == value ? NSControlStateValueOn : NSControlStateValueOff;
		mi.toolTip = @(setting->help);
	}
	item.submenu = choices;
}

// What those who connect may do, for all and for each of them.
- (void)addOthers:(NSMenu*)menu
{
	for (int i = 0; i < mrdp_settings_count; i++)
		if ([kOthersMay isEqual:@(mrdp_settings[i].key)])
			[self add:menu setting:i];
	for (MRDPPermission* p in MRDPPermission.all)
	{
		static NSString* const doing[] = { nil, @"Watching", @"Pointing Things Out", @"In Control" };
		NSString* who = p.called.length ? [NSString stringWithFormat:@"%@ (%@)", p.called, p.who] : p.who;
		NSMenuItem* item = [self add:menu title:[NSString stringWithFormat:@"    %@: %@", who, doing[p.mode]] action:NULL];
		item.enabled = YES;
		NSMenu* sub = [NSMenu new];
		sub.autoenablesItems = NO;
		[self add:sub title:@"May" action:NULL];
		static NSString* const may[] = { nil, @"Only Watch", @"Point Things Out", @"Control This Mac" };
		for (mrdp_mode m = MRDP_CONTROL; m >= MRDP_WATCH; m--)
		{
			if (m == MRDP_GUIDE && !p.canGuide)
				continue;
			NSMenuItem* mi = [self add:sub title:may[m] action:@selector(choosePermission:)];
			mi.tag = m;
			mi.representedObject = p;
			mi.state = p.most == m || (!p.canGuide && m == MRDP_WATCH && p.most == MRDP_GUIDE) ? NSControlStateValueOn
			                                                                                   : NSControlStateValueOff;
		}
		item.submenu = sub;
	}
}

- (void)choosePermission:(NSMenuItem*)sender
{
	((MRDPPermission*)sender.representedObject).most = (mrdp_mode)sender.tag;
}

- (void)chooseSetting:(NSMenuItem*)sender
{
	const int i = (int)(sender.tag / 100), c = (int)(sender.tag % 100);
	if (i < 0 || i >= mrdp_settings_count || c < 0 || c >= mrdp_settings[i].count)
		return;
	const mrdp_setting* setting = &mrdp_settings[i];
	const int value = setting->choices[c].value;
	*mrdp_setting_field(self.config, setting) = value;
	const BOOL others = [kOthersMay isEqual:@(setting->key)];
	if (others)
		mrdp_modes_set_most((mrdp_mode)value);
	[NSUserDefaults.standardUserDefaults setInteger:value forKey:setting_key(setting)];
	[NSUserDefaults.standardUserDefaults removeObjectForKey:kAVC444];
	MRDP_INFO("setting %s is now %s%s", setting->key, setting->choices[c].name,
	          others ? "" : " (for the next connection)");
}

- (void)restoreSettings:(id)sender
{
	for (int i = 0; i < mrdp_settings_count; i++)
	{
		const mrdp_setting* setting = &mrdp_settings[i];
		if ([kOthersMay isEqual:@(setting->key)])
			continue;
		*mrdp_setting_field(self.config, setting) = setting->defaultValue;
		[NSUserDefaults.standardUserDefaults removeObjectForKey:setting_key(setting)];
	}
	[NSUserDefaults.standardUserDefaults removeObjectForKey:kAVC444];
	MRDP_INFO("settings restored to the defaults");
}

- (void)openScreenSettings:(id)sender
{
	CGRequestScreenCaptureAccess();
	[NSWorkspace.sharedWorkspace
	    openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"]];
}

- (void)openAccessibilitySettings:(id)sender
{
	[NSWorkspace.sharedWorkspace
	    openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

// Removes this app's own Screen Recording and Accessibility entries, which
// an earlier build left, then asks for both again and reopens macrdp.
- (void)resetPermissions:(id)sender
{
	NSString* bundleId = NSBundle.mainBundle.bundleIdentifier;
	if (!bundleId)
		return;
	for (NSString* service in @[ @"ScreenCapture", @"Accessibility" ])
	{
		NSTask* task = [NSTask new];
		task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/tccutil"];
		task.arguments = @[ @"reset", service, bundleId ];
		if ([task launchAndReturnError:nil])
			[task waitUntilExit];
		MRDP_INFO("cleared macrdp's %s permission (tccutil exit %d)", service.UTF8String,
		          task.terminationStatus);
	}
	CGRequestScreenCaptureAccess();
	NSDictionary* prompt = @{ (__bridge NSString*)kAXTrustedCheckOptionPrompt : @YES };
	AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)prompt);
	NSAlert* alert = [NSAlert new];
	alert.messageText = @"Turn macrdp on again";
	alert.informativeText = @"Turn on macrdp in Screen & System Audio Recording and in "
	                        @"Accessibility, then click Reopen.";
	[alert addButtonWithTitle:@"Reopen macrdp"];
	[NSApp activateIgnoringOtherApps:YES];
	[alert runModal];
	[self reopen:nil];
}

// Screen Recording given while running only counts after a restart.
- (void)reopen:(id)sender
{
	NSString* app = NSBundle.mainBundle.bundlePath;
	NSTask* task = [NSTask new];
	task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
	task.arguments = @[ @"-c", @"sleep 1; /usr/bin/open \"$0\"", app ];
	[task launchAndReturnError:nil];
	[NSApp terminate:nil];
}

// Runs vtbench, shipped beside macrdp, and appends what it prints to the log:
// the encoder numbers GitHub's virtual Macs can't give.
- (void)testEncoder:(id)sender
{
	NSString* tool = [NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent
	    stringByAppendingPathComponent:@"vtbench"];
	if (![NSFileManager.defaultManager isExecutableFileAtPath:tool])
	{
		MRDP_ERR("the encoder test is missing from the app (%s)", tool.UTF8String);
		return;
	}
	NSFileHandle* log = [NSFileHandle fileHandleForWritingAtPath:log_path()];
	if (!log)
		return;
	[log seekToEndOfFile];
	MRDP_INFO("encoder test started");
	NSTask* task = [NSTask new];
	task.executableURL = [NSURL fileURLWithPath:tool];
	task.arguments = @[];
	task.standardOutput = log;
	task.standardError = log;
	self.benchRunning = YES;
	task.terminationHandler = ^(NSTask* t) {
		dispatch_async(dispatch_get_main_queue(), ^{
			self.benchRunning = NO;
			MRDP_INFO("encoder test finished (exit %d)", t.terminationStatus);
		});
	};
	NSError* error = nil;
	if (![task launchAndReturnError:&error])
	{
		self.benchRunning = NO;
		MRDP_ERR("could not start the encoder test: %s", error.localizedDescription.UTF8String);
	}
}

- (void)toggleClock:(id)sender
{
	mrdp_latency_clock_show(!mrdp_latency_clock_shown(), self.config->display);
}

- (void)showLog:(id)sender
{
	[NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:log_path()]];
}

@end

void mrdp_app_run(mrdp_config* config, long port, bool listening)
{
	@autoreleasepool
	{
		NSApplication* app = NSApplication.sharedApplication;
		app.activationPolicy = NSApplicationActivationPolicyAccessory;
		MRDPAppDelegate* delegate = [MRDPAppDelegate new];
		delegate.config = config;
		delegate.port = port;
		delegate.listening = listening;
		app.delegate = delegate;
		[app run];
	}
}
