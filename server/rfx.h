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
// Small changes (typing, a pointer hovering) go at full detail; large ones
// (animations, scrolling, a new window) at standard detail, which is about
// half the size and quicker to encode and decode, and are sent again at full
// detail once the screen is still (encodeStill). Progressive.
- (instancetype)initWithWidth:(int)width height:(int)height;
// progressive NO gives plain RemoteFX (CAVIDEO), kept for testing.
- (instancetype)initWithWidth:(int)width height:(int)height progressive:(BOOL)progressive;
- (BOOL)encode:(CVPixelBufferRef)pixelBuffer
     captureNs:(uint64_t)captureNs
      keyframe:(BOOL)forceKeyframe;
- (void)invalidate;

// Set before the first frame. Which tiles go at full detail while the screen
// moves: changes of up to 64 tiles (the default, MRDP_MOTION_AUTO), all
// (MRDP_MOTION_FULL) or none (MRDP_MOTION_STANDARD).
@property(nonatomic) int motionDetail;
// What a still screen gets (MRDP_STILL_*): the exact pixels of every tile
// RemoteFX sent (Planar, the default), the tiles sent at standard detail
// again at full detail, or nothing.
@property(nonatomic) int stillPicture;

// Whether a still screen has anything to gain from encodeStill: tiles that
// went at standard detail, or a whole picture at full detail is due (every
// few seconds, which puts right anything a client may have missed).
- (BOOL)wantsStillPass;
// Sends again, at full detail or losslessly (stillPicture), the tiles that
// need it and those that changed (or the whole picture, when that is due).
- (BOOL)encodeStill:(CVPixelBufferRef)pixelBuffer captureNs:(uint64_t)captureNs;

// Encoder statistics, read from any thread.
@property(nonatomic, readonly) uint64_t standardFrames; // frames at standard detail
@property(nonatomic, readonly) uint64_t fineFrames;     // frames at full detail
@property(nonatomic, readonly) uint64_t encodeNs;       // time spent encoding
@property(nonatomic, readonly) uint64_t losslessFrames; // still pictures sent losslessly
@property(nonatomic, readonly) uint64_t losslessBytes;

@end

// The changed 64x64 tiles between two BGRA pictures of the same size, as
// rectangles (one per run of changed tiles in a tile row), at most max of
// them; more are merged into their bounding box. Returns the count.
size_t mrdp_changed_tiles(const uint8_t *cur, size_t curStride, const uint8_t *prev,
                          size_t prevStride, int width, int height, int *rects /* x,y,w,h */,
                          size_t max);
