// macrdp: the windows of one app on this Mac, each sent as a picture of its
// own, so that the viewer can show them as windows of the Mac it runs on.
//
// This side knows no network: it takes messages and gives messages back
// (types 32 to 63 and 96 to 127 in docs/viewer-protocol.md). It needs the
// Screen Recording and Accessibility permissions, and input.h to post events.
#pragma once

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#import "modes.h"
#include "wire.h"

typedef struct
{
	int codec; // viewer_codec, the best one the viewer takes
	int fps;
	int inflight;    // pictures of one window on their way at once
	int bitrateKbps; // for each window; 0 picks one from its size
	BOOL sound;      // send what the app plays
	BOOL ownDisplay; // apps get a virtual display of the viewer's screen size
	BOOL direct;     // events go past this Mac's pointer, straight to the app
	MRDPPermission* permission;
} mrdp_remoteapps_options;

@interface MRDPRemoteApps : NSObject
// send may be called on any thread; it takes whole messages (wire.h).
- (instancetype)initWithOptions:(mrdp_remoteapps_options)options
                           name:(NSString*)name
                           send:(void (^)(NSData* message))send;
// One message from the viewer. NO when it is not one of ours.
- (BOOL)handle:(uint8_t)type reader:(reader*)r;
// The permission's mode in force changed.
- (void)modeChanged;
// Where a point of a window is on this Mac, in global points. NO when it isn't
// to be seen there. besides: a window of ours that is over everything.
- (BOOL)place:(CGPoint*)out in:(uint32_t)window x:(double)x y:(double)y besides:(uint32_t)ours;
// What the network carries, for each window; 0: no limit.
- (void)limitKbps:(int)kbps;
- (void)stop; // waits; nothing is sent after it returns
@end

typedef void (^MRDPAppsReply)(BOOL ok, NSString* error, NSDictionary* result, NSData* bytes);

// The requests apps.list, apps.icon, menu and menu.press. NO for any other.
BOOL mrdp_remoteapps_request(NSString* method, NSDictionary* args, MRDPAppsReply reply);
NSArray<NSString*>* mrdp_remoteapps_methods(void);
