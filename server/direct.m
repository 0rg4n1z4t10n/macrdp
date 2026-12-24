// macrdp: events to one app's window. See direct.h.
//
// How apps are told that they are active is known from yabai
// (window_manager_focus_window_without_raise, MIT, Copyright 2019 Åsmund
// Vikane) and that telling the target alone is enough from Cua's driver
// (MIT, Copyright 2026 Cua AI, Inc.).

#import "direct.h"

#import <ApplicationServices/ApplicationServices.h>

#include <dlfcn.h>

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
