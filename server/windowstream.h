// macrdp: one window, captured on its own (whatever covers it) and encoded.
#pragma once

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

@interface MRDPWindowStream : NSObject
// codec and bitrateKbps as in mrdp_remoteapps_options. send takes whole
// messages and may be called on any thread.
- (instancetype)initWithWindow:(uint32_t)window
                         codec:(int)codec
                           fps:(int)fps
                      inflight:(int)inflight
                       bitrate:(int)kbps
                          send:(void (^)(NSData* message))send;
@property(nonatomic, readonly) uint32_t window;
// The window's size in points and its pixels a point; call again when it changes.
- (void)setSize:(CGSize)size scale:(double)scale;
- (void)start;
// Whether other windows cover all of it: macOS would then stop drawing it.
@property(nonatomic) BOOL hidden;
// Whether the Mac's pointer is part of the picture.
@property(nonatomic) BOOL showsPointer;
- (void)acknowledged:(uint32_t)number decodeUs:(uint32_t)us;
- (void)needKeyframe;
// As the encoder's: at most this many kbit/s from now on; 0: no limit.
- (void)limitKbps:(int)kbps;
- (void)stop;
@end

// Keeps macOS from putting its sharing badge over the title-bar buttons of the
// windows a stream captures. After the stream's outputs, before it starts.
@class SCStream;
void mrdp_stream_without_badge(SCStream* stream);

// Functions WindowServer has for a single window, not in the SDK. NULL where
// this macOS lacks them.
CGImageRef mrdp_window_image(uint32_t window) CF_RETURNS_RETAINED;
int mrdp_skylight_connection(void);
void* mrdp_skylight(const char* symbol);
