// macrdp: what a connection may do on this Mac: only watch, point things out
// (guide.h), or work it.
//
// Each connection has an MRDPPermission. Its client asks for a mode; the
// person at this Mac sets the most it may do, before it starts or at any time
// while it is connected. The lower of the two is in force, and everything
// that would change something here asks for it first.
#pragma once

#import <Foundation/Foundation.h>

typedef NS_ENUM(uint8_t, mrdp_mode) {
	MRDP_WATCH = 1,
	MRDP_GUIDE = 2,
	MRDP_CONTROL = 3,
};

@interface MRDPPermission : NSObject

// A new connection's: it may do what mrdp_modes_most says and wants to
// control. It is listed until end. who: what the menu calls it.
- (instancetype)initWithName:(NSString*)who;
@property(nonatomic, readonly) NSString* who;
@property(copy) NSString* called; // the name the client gave, if any
// NO for RDP, which has no way to point things out: guiding is then watching.
@property(nonatomic) BOOL canGuide;

// All of these from any thread.
@property(nonatomic) mrdp_mode most;   // set by the person at this Mac
@property(nonatomic) mrdp_mode wanted; // set by the client
@property(nonatomic, readonly) mrdp_mode mode;
@property(nonatomic, readonly) BOOL controls;

// Let in by the person at this Mac (ask.h) for this much at most: a change of mrdp_modes_most then only
// lowers what it may do.
- (void)letIn:(mrdp_mode)most;

// The mode in force or the most allowed changed. On the thread that changed it.
@property(copy) void (^onChange)(void);
- (void)end; // onChange is not called once this returns

+ (NSArray<MRDPPermission*>*)all;

@end

// The most that new connections may do. Setting it also applies to those there are.
mrdp_mode mrdp_modes_most(void);
void mrdp_modes_set_most(mrdp_mode most);
