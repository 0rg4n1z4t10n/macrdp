// macrdp: exact pictures with the Planar codec (RDPGFX_CODECID_PLANAR),
// lossless and part of every version of the graphics pipeline. Sent once
// the screen is still, over what went lossy while it moved.
#pragma once

#import <CoreVideo/CoreVideo.h>

#import "encoder.h"

typedef struct mrdp_planar mrdp_planar;

mrdp_planar *mrdp_planar_new(void);
void mrdp_planar_free(mrdp_planar *planar);

// Encodes the marked 64x64 tiles (marks: one byte per tile, row by row) of
// a 32-bit BGRX picture: one band per run of marked tiles in a tile row.
// Sets out's planarBands and planarRects. Returns the bytes encoded, or -1.
long mrdp_planar_encode_tiles(mrdp_planar *planar, const uint8_t *base, size_t stride, int width,
                              int height, const uint8_t *marks, MRDPEncodedFrame *out);

// A whole BGRA picture at a time, on a queue of its own (for H.264 sessions,
// whose pictures are never exact).
@interface MRDPPlanarEncoder : NSObject
// Called on the encoder's queue with the frame, or nil if encoding failed.
- (void)encode:(CVPixelBufferRef)pixelBuffer
     captureNs:(uint64_t)captureNs
    completion:(void (^)(MRDPEncodedFrame *frame))completion;
@end
