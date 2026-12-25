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
#include <sys/time.h>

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

void mrdp_direct_enter(pid_t pid, uint32_t window, const uint64_t* regions, size_t n, CGPoint at, CGPoint local, double height)
{
	for (size_t i = 0; i < n; i++)
		@autoreleasepool
		{
			NSEvent* entered = [NSEvent enterExitEventWithType:NSEventTypeMouseEntered
			                                          location:NSMakePoint(local.x, height - local.y)
			                                     modifierFlags:0
			                                         timestamp:NSProcessInfo.processInfo.systemUptime
			                                      windowNumber:window
			                                           context:nil
			                                       eventNumber:0
			                                    trackingNumber:(NSInteger)regions[i]
			                                          userData:NULL];
			CGEventRef event = CGEventCreateCopy(entered.CGEvent);
			if (!event)
				return;
			CGEventSetLocation(event, at);
			mrdp_direct_post_mouse(event, pid, window, local);
			CFRelease(event);
		}
}

// ---- The numbers of windows' regions ----

// The window server numbers the regions that it watches the pointer for with
// one counter for the whole Mac. A program that connects to it gets the next
// 1000 numbers for its own, in order, one for each window that it makes; now
// and then a number is given out alone. So the numbers that an app got are
// known from those that we get just before and after it starts.

#define BLOCK 1000
#define TO_CONNECT 3.0 // seconds

typedef struct
{
	uint64_t block; // where the numbers of a program that connects now begin
	uint32_t window;
	double time;
} sample;

static os_unfair_lock g_samplesLock = OS_UNFAIR_LOCK_INIT;
static NSMutableData* g_samples;

static double now_wall(void)
{
	struct timeval t;
	gettimeofday(&t, NULL);
	return (double)t.tv_sec + (double)t.tv_usec / 1e6;
}

static bool take_sample(sample* out)
{
	typedef CGError (*connect_fn)(int, int*);
	typedef CGError (*disconnect_fn)(int);
	typedef CGError (*make_fn)(int, int, float, float, CFTypeRef, uint32_t*);
	typedef uint64_t (*add_fn)(int, uint32_t, int, CFTypeRef);
	typedef CGError (*release_fn)(int, uint32_t);
	typedef CGError (*rect_fn)(const CGRect*, CFTypeRef*);
	static connect_fn connect;
	static disconnect_fn disconnect;
	static make_fn make;
	static add_fn add;
	static release_fn release;
	static rect_fn area;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		connect = mrdp_skylight("SLSNewConnection");
		disconnect = mrdp_skylight("SLSReleaseConnection");
		make = mrdp_skylight("SLSNewWindow");
		add = mrdp_skylight("SLSAddTrackingRegion");
		release = mrdp_skylight("SLSReleaseWindow");
		area = mrdp_skylight("CGSNewRegionWithRect") ?: dlsym(RTLD_DEFAULT, "CGSNewRegionWithRect");
	});
	const int buffered = 2;
	const CGRect dot = CGRectMake(0, 0, 1, 1);
	CFTypeRef shape = NULL;
	int connection = 0;
	*out = (sample){ .time = now_wall() };
	if (!connect || !disconnect || !make || !add || !release || !area || area(&dot, &shape) != kCGErrorSuccess || !shape)
		return false;
	if (connect(0, &connection) == kCGErrorSuccess && connection)
	{
		if (make(connection, buffered, 0, 0, shape, &out->window) == kCGErrorSuccess && out->window)
		{
			out->block = add(connection, out->window, 0, shape);
			release(connection, out->window);
		}
		disconnect(connection);
	}
	CFRelease(shape);
	return out->block > 0;
}

void mrdp_direct_sample(void)
{
	os_unfair_lock_lock(&g_samplesLock);
	sample now;
	if (take_sample(&now))
	{
		if (!g_samples)
			g_samples = [NSMutableData data];
		[g_samples appendBytes:&now length:sizeof(now)];
	}
	os_unfair_lock_unlock(&g_samplesLock);
}

static double start_of(pid_t pid)
{
	struct proc_bsdinfo info;
	if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) < (int)sizeof(info))
		return 0;
	return (double)info.pbi_start_tvsec + (double)info.pbi_start_tvusec / 1e6;
}

size_t mrdp_direct_regions(pid_t pid, uint32_t window, uint64_t also, uint64_t* out, size_t max)
{
	const double start = start_of(pid);
	sample before = { 0 }, after = { 0 };
	for (int tries = 0; tries < 2 && after.time < start + TO_CONNECT; tries++)
	{
		if (tries > 0)
			mrdp_direct_sample();
		os_unfair_lock_lock(&g_samplesLock);
		const sample* all = g_samples.bytes;
		const size_t n = g_samples.length / sizeof(sample);
		for (size_t i = 0; i < n && after.time < start + TO_CONNECT; i++)
			if (all[i].time < start)
				before = all[i];
			else
				after = all[i];
		os_unfair_lock_unlock(&g_samplesLock);
	}
	if (start <= 0 || !after.block)
		return 0;
	// An app older than us can have got any that were given out before.
	const uint64_t apart = after.block - before.block, blocks = apart / BLOCK, alone = apart % BLOCK;
	const uint64_t made = window > before.window ? window - before.window : 0;
	const uint64_t most = alone + MIN(made, before.block ? 300ull : 40ull) + MIN(also, 600ull);
	MRDP_DBG("window %u: its region is one of %llu, in %lld blocks from %llu", window, (unsigned long long)most + 1, (long long)blocks - 1,
	         (unsigned long long)before.block);
	size_t found = 0;
	for (uint64_t i = 0; i <= most; i++)
		for (uint64_t b = 1; b < blocks && found < max; b++)
			out[found++] = before.block + b * BLOCK + i;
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
