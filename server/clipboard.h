// macrdp: clipboard sharing over the RDP clipboard channel (MS-RDPECLIP).
//
// Text copied on either side can be pasted on the other. Both sides only
// announce what they hold, and the text crosses when someone pastes: text
// copied on the client goes on the Mac's clipboard as a promise, fetched
// when a Mac app reads it; text copied on the Mac is announced to the client
// and sent when the client pastes it. Fetching the client's clipboard as
// soon as it is announced makes iPhones and iPads ask "Allow Paste?" over
// and over (they announce it again whenever the app comes to the front).
#pragma once

#import <Foundation/Foundation.h>

#import "modes.h"

#include <freerdp/freerdp.h>
#include <winpr/wtypes.h>

@interface MRDPClipboard : NSObject

// vcm: the connection's virtual channel manager. wake: an event the peer
// thread waits on, set when the Mac's clipboard changes.
- (instancetype)initWithChannelManager:(HANDLE)vcm context:(rdpContext*)context wake:(HANDLE)wake;

// Set before open: while it does not control, neither side gets the other's.
@property(nonatomic) MRDPPermission* permission;

// Peer thread only, from here on.

// Opens the channel once the client has joined it. Returns NO on failure.
- (BOOL)open;
@property(nonatomic, readonly) BOOL isOpen;

// The channel's event handle while open, else NULL.
- (HANDLE)eventHandle;

// Reads the client's messages and announces Mac clipboard changes. Returns NO
// when the channel failed.
- (BOOL)check;

// Closes the channel and stops watching the Mac's clipboard. Waits for the
// main queue.
- (void)close;

@end
