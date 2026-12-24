// macrdp: events to one app's window. See direct.h.
//
// How apps are told that they are active is known from yabai
// (window_manager_focus_window_without_raise, MIT, Copyright 2019 Åsmund
// Vikane) and that telling the target alone is enough from Cua's driver
// (MIT, Copyright 2026 Cua AI, Inc.), as is which toolkits don't take such
// events.

#import "direct.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>

#include <dlfcn.h>
#include <libproc.h>
#include <os/lock.h>
#include <time.h>

#include "log.h"
#import "windowstream.h"

// Fields of a CGEvent that CGEventTypes.h doesn't have, or names otherwise.
enum
{
	FIELD_PROCESS = kCGEventTargetUnixProcessID,
	FIELD_WINDOW = 51,
	FIELD_WINDOW_UNDER = kCGMouseEventWindowUnderMousePointer,
	FIELD_WINDOW_TAKING = kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent,
};

enum
{
	RECORD_LENGTH = 0xf8,
	RECORD_KEY_BEGIN = 0x01,
	RECORD_KEY_END = 0x02,
	RECORD_APP = 0x0d, // NSEventTypeAppKitDefined
	APP_ACTIVATED = 1,
	APP_DEACTIVATED = 2,
};

static void (*g_post)(pid_t, CGEventRef);
static void (*g_setPlace)(CGEventRef, CGPoint);
static OSStatus (*g_getPSN)(pid_t, ProcessSerialNumber*);
static CGError (*g_postRecord)(ProcessSerialNumber*, uint8_t*);

bool mrdp_direct_available(void)
{
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		g_post = mrdp_skylight("SLEventPostToPid");
		g_setPlace = mrdp_skylight("CGEventSetWindowLocation") ?: dlsym(RTLD_DEFAULT, "CGEventSetWindowLocation");
		g_getPSN = dlsym(RTLD_DEFAULT, "GetProcessForPID");
		g_postRecord = mrdp_skylight("SLPSPostEventRecordTo");
	});
	return g_post && g_setPlace && g_getPSN && g_postRecord;
}

static const char* toolkit_of(const char* path)
{
	if (strstr(path, "/Tk.framework/"))
		return "Tk";
	const char* slash = strrchr(path, '/');
	const char* file = slash ? slash + 1 : path;
	static const struct
	{
		const char* start;
		const char* name;
	} known[] = {
		{ "_tkinter", "Tk" },  { "libtk8", "Tk" },   { "libtk9", "Tk" },
		{ "libtcl9tk", "Tk" }, { "libgdk-3", "GTK 3" }, { "libvclplug_osx", "LibreOffice" },
	};
	for (size_t i = 0; i < sizeof(known) / sizeof(known[0]); i++)
		if (strncasecmp(file, known[i].start, strlen(known[i].start)) == 0)
			return known[i].name;
	return NULL;
}

const char* mrdp_direct_refused_by(pid_t pid)
{
	const int mappedFiles = 22; // PROC_PIDREGIONPATHINFO2
	struct proc_regionwithpathinfo region;
	uint64_t at = 0;
	for (int i = 0; i < 65536; i++)
	{
		if (proc_pidinfo(pid, mappedFiles, at, &region, sizeof(region)) < (int)sizeof(region))
			break;
		const char* name = toolkit_of(region.prp_vip.vip_path);
		if (name)
			return name;
		const uint64_t next = region.prp_prinfo.pri_address + region.prp_prinfo.pri_size;
		if (next <= at)
			break;
		at = next;
	}
	return NULL;
}

void mrdp_direct_post_mouse(CGEventRef event, pid_t pid, uint32_t window, CGPoint local)
{
	if (!mrdp_direct_available())
		return;
	CGEventSetIntegerValueField(event, FIELD_PROCESS, pid);
	CGEventSetIntegerValueField(event, FIELD_WINDOW, window);
	CGEventSetIntegerValueField(event, FIELD_WINDOW_UNDER, window);
	CGEventSetIntegerValueField(event, FIELD_WINDOW_TAKING, window);
	g_setPlace(event, local);
	g_post(pid, event);
}

void mrdp_direct_post_key(CGEventRef event, pid_t pid)
{
	if (mrdp_direct_available())
		g_post(pid, event);
}

void mrdp_direct_cross(pid_t pid, uint32_t window, uint64_t region, bool in, CGPoint at, CGPoint local, double height)
{
	@autoreleasepool
	{
		NSEvent* crossing = [NSEvent enterExitEventWithType:in ? NSEventTypeMouseEntered : NSEventTypeMouseExited
		                                           location:NSMakePoint(local.x, height - local.y)
		                                      modifierFlags:0
		                                          timestamp:NSProcessInfo.processInfo.systemUptime
		                                       windowNumber:window
		                                            context:nil
		                                        eventNumber:0
		                                     trackingNumber:(NSInteger)region
		                                           userData:NULL];
		CGEventRef event = CGEventCreateCopy(crossing.CGEvent);
		if (!event)
			return;
		CGEventSetLocation(event, at);
		mrdp_direct_post_mouse(event, pid, window, local);
		CFRelease(event);
	}
}

// ---- The numbers of windows' regions ----

// The window server numbers windows, and the regions in them that it watches
// the pointer for, each with one counter for the whole Mac. Each region adds 1
// to its counter, and each program that connects to it 1000. A window's region
// is made with it or as it is first shown, so its number is between those
// counted before the window and shortly after.

#define FOR_A_PROGRAM 1000
#define SHORTLY_NS 400000000ull

typedef struct
{
	uint32_t window;
	uint64_t region;
	uint64_t ns;
} count;

static os_unfair_lock g_countLock = OS_UNFAIR_LOCK_INIT;
static NSMutableData* g_counts;

static bool count_now(count* out)
{
	typedef CGError (*make_fn)(int, int, float, float, CFTypeRef, uint32_t*);
	typedef CGError (*release_fn)(int, uint32_t);
	typedef uint64_t (*add_fn)(int, uint32_t, int, CFTypeRef);
	typedef CGError (*remove_fn)(int, uint64_t);
	typedef CGError (*rect_fn)(const CGRect*, CFTypeRef*);
	static make_fn make;
	static release_fn release;
	static add_fn add;
	static remove_fn drop;
	static rect_fn area;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		make = mrdp_skylight("SLSNewWindow");
		release = mrdp_skylight("SLSReleaseWindow");
		add = mrdp_skylight("SLSAddTrackingRegion");
		drop = mrdp_skylight("SLSRemoveStructuralRegion");
		area = mrdp_skylight("CGSNewRegionWithRect") ?: dlsym(RTLD_DEFAULT, "CGSNewRegionWithRect");
	});
	if (!make || !release || !add || !drop || !area)
		return false;
	out->ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	const int connection = mrdp_skylight_connection(), buffered = 2;
	const CGRect dot = CGRectMake(0, 0, 1, 1);
	CFTypeRef shape = NULL;
	if (area(&dot, &shape) != kCGErrorSuccess || !shape)
		return false;
	out->window = 0;
	out->region = 0;
	if (make(connection, buffered, 0, 0, shape, &out->window) == kCGErrorSuccess && out->window)
	{
		out->region = add(connection, out->window, 0, shape);
		if (out->region)
			drop(connection, out->region);
		release(connection, out->window);
	}
	CFRelease(shape);
	return out->window && out->region;
}

void mrdp_direct_count(void)
{
	os_unfair_lock_lock(&g_countLock);
	count now = { 0 };
	if (!count_now(&now))
		MRDP_DBG("the window server's counters aren't known: window %u, region %llu", now.window, (unsigned long long)now.region);
	else
	{
		if (!g_counts)
			g_counts = [NSMutableData data];
		count* all = g_counts.mutableBytes;
		const size_t n = g_counts.length / sizeof(count);
		// Nothing but this has happened since the last one.
		if (n > 1 && all[n - 1].window + 1 == now.window && all[n - 1].region + 1 == now.region)
			all[n - 1] = now;
		else
			[g_counts appendBytes:&now length:sizeof(now)];
	}
	os_unfair_lock_unlock(&g_countLock);
}

size_t mrdp_direct_regions(uint32_t window, uint64_t* out, size_t max)
{
	count before = { 0 }, after = { 0 };
	mrdp_direct_count();
	os_unfair_lock_lock(&g_countLock);
	const count* all = g_counts.bytes;
	const size_t n = g_counts.length / sizeof(count);
	uint64_t seen = 0;
	for (size_t i = 0; i < n; i++)
	{
		if (all[i].window < window)
		{
			before = all[i];
			continue;
		}
		seen = seen ?: all[i].ns;
		after = all[i];
		if (after.ns >= seen + SHORTLY_NS)
			break;
	}
	os_unfair_lock_unlock(&g_countLock);
	MRDP_DBG("window %u: between window %u, region %llu and window %u, region %llu", window, before.window,
	         (unsigned long long)before.region, after.window, (unsigned long long)after.region);
	if (!before.window || !after.window || after.region <= before.region)
		return 0;
	const uint64_t apart = after.region - before.region - 1;
	const uint64_t programs = apart / FOR_A_PROGRAM, regions = apart % FOR_A_PROGRAM;
	if ((programs + 1) * regions > max)
		return 0;
	size_t found = 0;
	for (uint64_t p = 0; p <= programs; p++)
		for (uint64_t r = 1; r <= regions; r++)
			out[found++] = before.region + p * FOR_A_PROGRAM + r;
	return found;
}

static void post_record(pid_t pid, uint32_t window, uint8_t kind, uint8_t what)
{
	ProcessSerialNumber psn = { 0 };
	if (!mrdp_direct_available() || g_getPSN(pid, &psn) != noErr)
		return;
	uint8_t record[RECORD_LENGTH] = { 0 };
	record[0x04] = RECORD_LENGTH;
	record[0x08] = kind;
	memcpy(record + 0x3c, &window, sizeof(window));
	if (kind == RECORD_APP)
		record[0x8a] = what;
	else
	{
		record[0x3a] = 0x10;
		memset(record + 0x20, 0xff, 0x10);
	}
	g_postRecord(&psn, record);
}

void mrdp_direct_set_active(pid_t pid, uint32_t window, bool active)
{
	post_record(pid, window, RECORD_APP, active ? APP_ACTIVATED : APP_DEACTIVATED);
}

void mrdp_direct_make_key(pid_t pid, uint32_t window)
{
	post_record(pid, window, RECORD_KEY_BEGIN, 0);
	post_record(pid, window, RECORD_KEY_END, 0);
}
