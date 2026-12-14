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
#import "capture.h"
#import "log.h"

static NSString* const kVirtualDisplay = @"VirtualDisplay";
static NSString* const kAVC444 = @"AVC444";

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
		config->avc444 = [d boolForKey:kAVC444];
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
@end

@implementation MRDPAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification*)note
{
	self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
	NSImage* image = [NSImage imageWithSystemSymbolName:@"display" accessibilityDescription:@"macrdp"];
	image.template = YES;
	self.item.button.image = image;
	self.item.button.toolTip = @"macrdp";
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

- (NSMenuItem*)add:(NSMenu*)menu title:(NSString*)title action:(SEL)action
{
	NSMenuItem* mi = [menu addItemWithTitle:title action:action keyEquivalent:@""];
	mi.target = self;
	mi.enabled = action != NULL;
	return mi;
}

- (void)menuNeedsUpdate:(NSMenu*)menu
{
	[menu removeAllItems];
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
	}
	[menu addItem:NSMenuItem.separatorItem];

	NSMenuItem* vd = [self add:menu
	                     title:@"Resize the Mac's Screen to the Client Window"
	                    action:@selector(toggleVirtualDisplay:)];
	vd.state = self.config->virtualDisplay ? NSControlStateValueOn : NSControlStateValueOff;
	vd.toolTip = @"Gives each session a virtual screen the size of the client's window, "
	             @"which the Mac's own screens mirror. Applies to new connections.";
	NSMenuItem* c = [self add:menu title:@"Full Colour Detail (AVC444)" action:@selector(toggleAVC444:)];
	c.state = self.config->avc444 ? NSControlStateValueOn : NSControlStateValueOff;
	c.toolTip = @"Sharper coloured text for clients that support it; about twice the encoding work. "
	            @"Applies to new connections.";
	[menu addItem:NSMenuItem.separatorItem];

	const BOOL screen = mrdp_capture_has_access();
	const BOOL input = AXIsProcessTrusted();
	[self add:menu
	     title:screen ? @"Screen Recording: allowed" : @"Screen Recording: not allowed. Open Settings…"
	    action:screen ? NULL : @selector(openScreenSettings:)];
	[self add:menu
	     title:input ? @"Accessibility: allowed" : @"Accessibility: not allowed. Open Settings…"
	    action:input ? NULL : @selector(openAccessibilitySettings:)];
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

- (void)toggleVirtualDisplay:(NSMenuItem*)sender
{
	self.config->virtualDisplay = !self.config->virtualDisplay;
	[NSUserDefaults.standardUserDefaults setBool:self.config->virtualDisplay forKey:kVirtualDisplay];
}

- (void)toggleAVC444:(NSMenuItem*)sender
{
	self.config->avc444 = !self.config->avc444;
	[NSUserDefaults.standardUserDefaults setBool:self.config->avc444 forKey:kAVC444];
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
