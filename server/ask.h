// macrdp: being let in by the person at this Mac instead of with a password.
//
// A viewer that asks gets a popup shown here, with its name, address and the
// digits it shows too (askcode.h). The person accepts, and says how much it may
// do (modes.h), or declines; no answer is a no. Whoever is let in is a visitor:
// a small panel says so, changes what it may do and ends it, for as long as it
// is connected. See docs/asking.md.
#pragma once

#import <Foundation/Foundation.h>

#import "modes.h"

// ---- The popup ----

@interface MRDPAsk : NSObject

// answered: once, on any thread, unless withdrawn before. name is what the viewer calls itself.
- (instancetype)initWithName:(NSString*)name
                     address:(NSString*)address
                        code:(uint32_t)code
                    answered:(void (^)(void))answered;
// Shows the popup. Not nil: why nobody can be asked now, in words for the viewer.
- (NSString*)begin;
// The viewer left.
- (void)withdraw;

@property(atomic, readonly) BOOL isAnswered;
// Once answered:
@property(readonly) mrdp_mode mode; // what it may do, or 0: not let in
@property(readonly) NSString* why;  // it was not let in, for the viewer
@property(readonly) NSString* name; // cleaned up
@end

// How long the person has.
extern int mrdp_ask_seconds;

// Whether viewers may ask at all: off until set. Turning it off takes back the popup there is.
void mrdp_ask_allow(BOOL allow);
BOOL mrdp_ask_allowed(void);
extern NSString* const mrdp_ask_not_allowed; // for the viewer

// Set when nobody can answer: the Mac is locked or another user is on its screen.
NSString* mrdp_ask_nobody_there(void);

// No requests for a while (seconds), or 0: take them again. How long is left.
void mrdp_ask_pause(double seconds);
double mrdp_ask_paused(void);

// ---- A visitor ----

@interface MRDPVisit : NSObject

// permission: the connection's. stop: ends the connection, called once at most, on the main thread; why
// is for the viewer.
- (instancetype)initWithName:(NSString*)name
                     address:(NSString*)address
                  permission:(MRDPPermission*)permission
                        stop:(void (^)(NSString* why))stop;
@property(readonly) NSString* name;
- (void)stop;
- (void)ended; // the connection is gone

+ (NSArray<MRDPVisit*>*)all; // main thread
@end
