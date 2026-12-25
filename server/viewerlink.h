// macrdp: a viewer's messages by UDP, beside its TLS connection (transport/,
// docs/viewer-transport.md).
#pragma once

#import <Foundation/Foundation.h>

#include <stdbool.h>
#include <sys/socket.h>

#include "wire.h"

// Opens the UDP port that all viewers share. Without it they get everything by TCP.
bool mrdp_viewer_link_listen(const struct sockaddr* address, socklen_t size, uint16_t port);

@interface MRDPViewerLink : NSObject
// nil when there is no port. received gets the viewer's messages (type and
// fields) in order, on any thread; tcp gets whole messages to send by TCP.
- (instancetype)initWithReceived:(void (^)(NSData* message))received tcp:(void (^)(NSData* message))tcp;
// The message that tells the viewer how: to send before anything else.
@property(nonatomic, readonly) NSData* offer;
// Any thread. NO: this message is not one of the link's, send it by TCP.
- (BOOL)send:(NSData*)message;
// A numbered message that came by TCP.
- (void)receive:(reader*)r;
// What the network carries, or 0 when that is not known.
@property(nonatomic, readonly) int kbps;
// What has happened, for the log; nil when nothing went by UDP.
@property(nonatomic, readonly) NSString* summary;
- (void)stop;
@end
