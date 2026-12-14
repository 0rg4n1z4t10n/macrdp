// macrdp: RemoteFX encoding on the CPU, for clients that cannot take H.264,
// such as Windows App on iPhone, iPad and Android. Those take only the
// progressive form (RDPGFX CAPROGRESSIVE): their builds have no decoder for
// plain RemoteFX (CAVIDEO), and Windows servers send progressive too.
#pragma once

#import "encoder.h"

@interface MRDPRemoteFXEncoder : NSObject <MRDPVideoEncoder>

@property(nonatomic, readonly) int width;
@property(nonatomic, readonly) int height;
@property(nonatomic, readonly) BOOL progressive;
@property(nonatomic, readonly) BOOL usingHardware;
@property(nonatomic, readonly) const char *codecName;
// Called on the encoder's own queue, in submission order.
@property(nonatomic, copy) void (^onEncoded)(MRDPEncodedFrame *frame);
@property(nonatomic, copy) void (^onDropped)(void);

// Takes 32BGRA frames of exactly width x height. Only the 64x64 tiles that
// differ from the last frame encoded are sent, unless a keyframe is asked for.
// Progressive.
- (instancetype)initWithWidth:(int)width height:(int)height;
// progressive NO gives plain RemoteFX (CAVIDEO), kept for testing.
- (instancetype)initWithWidth:(int)width height:(int)height progressive:(BOOL)progressive;
- (BOOL)encode:(CVPixelBufferRef)pixelBuffer
     captureNs:(uint64_t)captureNs
      keyframe:(BOOL)forceKeyframe;
- (void)invalidate;

@end

// The changed 64x64 tiles between two BGRA pictures of the same size, as
// rectangles (one per run of changed tiles in a tile row), at most max of
// them; more are merged into their bounding box. Returns the count.
size_t mrdp_changed_tiles(const uint8_t *cur, size_t curStride, const uint8_t *prev,
                          size_t prevStride, int width, int height, int *rects /* x,y,w,h */,
                          size_t max);
