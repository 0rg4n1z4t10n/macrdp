// press: reads macrdp's panels (server/ask.m) and presses their buttons, in each way a program can.
//
//   press read PID                 what is on them
//   press count PID                how many there are
//   press TITLE HOW PID            HOW: post, forged, topid, hid or ax
//   press lock                     locks the screen
//
// hid posts through the HID system, below the window server: the nearest a
// program without Apple's entitlement for virtual devices gets to a real mouse.

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#import <IOKit/hidsystem/IOHIDShared.h>

#include <dlfcn.h>

static id ax(id e, NSString* name)
{
	CFTypeRef v = NULL;
	AXUIElementCopyAttributeValue((__bridge AXUIElementRef)e, (__bridge CFStringRef)name, &v);
	return CFBridgingRelease(v);
}

static NSString* words(id e)
{
	NSMutableArray* all = [NSMutableArray array];
	for (NSString* k in @[ @"AXTitle", @"AXDescription", @"AXValue" ])
	{
		id v = ax(e, k);
		if ([v isKindOfClass:NSString.class] && [v length])
			[all addObject:v];
	}
	return [all componentsJoinedByString:@" | "];
}

static void read_all(id e)
{
	NSString* w = words(e);
	if (w.length)
		printf("%s: %s%s\n", [ax(e, @"AXRole") UTF8String], w.UTF8String,
		       [ax(e, @"AXEnabled") isEqual:@NO] ? " (off)" : "");
	for (id c in ax(e, @"AXChildren"))
		read_all(c);
}

static id find(id e, NSString* title)
{
	if (![ax(e, @"AXRole") isEqual:@"AXStaticText"] && [[words(e) componentsSeparatedByString:@" | "] containsObject:title])
		return e;
	for (id c in ax(e, @"AXChildren"))
	{
		id f = find(c, title);
		if (f)
			return f;
	}
	return nil;
}

static BOOL hid(CGPoint at)
{
	io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass));
	io_connect_t c = 0;
	const kern_return_t opened = IOServiceOpen(s, mach_task_self(), kIOHIDParamConnectType, &c);
	IOObjectRelease(s);
	if (opened != KERN_SUCCESS)
	{
		printf("the HID system did not open: %x\n", opened);
		return NO;
	}
	const IOGPoint p = { (SInt16)at.x, (SInt16)at.y };
	const int types[] = { NX_MOUSEMOVED, NX_LMOUSEDOWN, NX_LMOUSEUP };
	kern_return_t rc = 0;
	for (int i = 0; i < 3; i++)
	{
		NXEventData d;
		memset(&d, 0, sizeof(d));
		if (i)
		{
			d.mouse.click = 1;
			d.mouse.pressure = i == 1 ? 255 : 0;
			d.mouse.eventNum = 77;
		}
		rc |= IOHIDPostEvent(c, types[i], p, &d, kNXEventDataVersion, 0, i ? 0 : kIOHIDSetCursorPosition);
		usleep(120000);
	}
	IOServiceClose(c);
	if (rc)
		printf("the HID system refused: %x\n", rc);
	return rc == 0;
}

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		if (argc == 2 && !strcmp(argv[1], "lock"))
		{
			void* login = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY);
			int (*lock)(void) = login ? dlsym(login, "SACLockScreenImmediate") : NULL;
			printf("lock: %d\n", lock ? lock() : -1);
			return 0;
		}
		if (argc < 3)
			return 2;
		const pid_t pid = atoi(argv[argc - 1]);
		id app = CFBridgingRelease(AXUIElementCreateApplication(pid));
		NSArray* windows = ax(app, @"AXWindows");
		if (!strcmp(argv[1], "read"))
		{
			for (id w in windows)
				read_all(w);
			return windows.count ? 0 : 1;
		}
		if (!strcmp(argv[1], "count"))
		{
			printf("%lu\n", (unsigned long)windows.count);
			return 0;
		}
		if (argc < 4)
			return 2;
		id b = nil;
		for (id w in windows)
			b = b ?: find(w, @(argv[1]));
		if (!b)
		{
			printf("no %s\n", argv[1]);
			return 1;
		}
		CGPoint p = CGPointZero;
		CGSize size = CGSizeZero;
		id place = ax(b, @"AXPosition"), extent = ax(b, @"AXSize");
		if (place)
			AXValueGetValue((__bridge AXValueRef)place, kAXValueTypeCGPoint, &p);
		if (extent)
			AXValueGetValue((__bridge AXValueRef)extent, kAXValueTypeCGSize, &size);
		p.x += size.width / 2;
		p.y += size.height / 2;
		const char* how = argv[2];
		printf("%s by %s at %.0f,%.0f\n", argv[1], how, p.x, p.y);
		if (!strcmp(how, "ax"))
			return AXUIElementPerformAction((__bridge AXUIElementRef)b, kAXPressAction) == kAXErrorSuccess ? 0 : 1;
		if (!strcmp(how, "hid"))
			return hid(p) ? 0 : 1;
		const CGEventType types[] = { kCGEventMouseMoved, kCGEventLeftMouseDown, kCGEventLeftMouseUp };
		for (int i = 0; i < 3; i++)
		{
			CGEventRef e = CGEventCreateMouseEvent(NULL, types[i], p, kCGMouseButtonLeft);
			CGEventSetIntegerValueField(e, kCGMouseEventClickState, i ? 1 : 0);
			if (!strcmp(how, "forged"))
			{
				CGEventSetIntegerValueField(e, kCGEventSourceUnixProcessID, 0);
				CGEventSetIntegerValueField(e, kCGEventSourceStateID, kCGEventSourceStateHIDSystemState);
			}
			if (!strcmp(how, "topid"))
				CGEventPostToPid(pid, e);
			else
				CGEventPost(kCGHIDEventTap, e);
			CFRelease(e);
			usleep(120000);
		}
	}
	return 0;
}
