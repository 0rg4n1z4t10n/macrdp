// macrdp: hardware H.264 encoding with VideoToolbox.
#pragma once

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

@interface MRDPEncodedFrame : NSObject
@property(nonatomic, strong) NSData *annexB; // H.264 Annex B, SPS/PPS before keyframes
@property(nonatomic) BOOL keyframe;
@property(nonatomic) uint64_t captureNs; // when the frame was captured
@property(nonatomic) uint64_t submitNs;  // when it was handed to the encoder
@property(nonatomic) uint64_t encodedNs; // when the encoder returned it
// AVC444: the second (chroma) picture, and how long the colour conversion
// that made both pictures took.
@property(nonatomic, strong) NSData *auxAnnexB;
@property(nonatomic) uint64_t convertNs;
// The picture is RemoteFX (in annexB's place), not H.264.
@property(nonatomic) BOOL remoteFX;
// With remoteFX: the progressive form (CAPROGRESSIVE), else CAVIDEO.
@property(nonatomic) BOOL progressive;
// Lossless: the picture is these Planar bands (and annexB is empty), each
// for the rectangle at the same index of planarRects (uint16 left, top,
// right and bottom, right and bottom exclusive). See planar.h.
@property(nonatomic, strong) NSArray<NSData *> *planarBands;
@property(nonatomic, strong) NSData *planarRects;
@end

// Called once for every submitted picture: with the encoded frame, or nil when
// the picture produced no output (dropped or failed).
typedef void (^MRDPEncodeCompletion)(MRDPEncodedFrame *frame);

// What the session needs from a video encoder: one output (onEncoded) or one
// onDropped for every picture accepted by encode:, in submission order.
@protocol MRDPVideoEncoder <NSObject>
@property(nonatomic, readonly) int width;
@property(nonatomic, readonly) int height;
@property(nonatomic, readonly) BOOL usingHardware;
@property(nonatomic, readonly) const char *codecName;
@property(nonatomic, copy) void (^onEncoded)(MRDPEncodedFrame *frame);
@property(nonatomic, copy) void (^onDropped)(void);
- (BOOL)encode:(CVPixelBufferRef)pixelBuffer
     captureNs:(uint64_t)captureNs
      keyframe:(BOOL)forceKeyframe;
- (void)invalidate;
@end

@interface MRDPEncoder : NSObject <MRDPVideoEncoder>

@property(nonatomic, readonly) int width;
@property(nonatomic, readonly) int height;
@property(nonatomic, readonly) BOOL usingHardware;

// Called on a VideoToolbox thread, in submission order.
@property(nonatomic, copy) void (^onEncoded)(MRDPEncodedFrame *frame);
// Called when a submitted frame produced no output (dropped or failed).
@property(nonatomic, copy) void (^onDropped)(void);

- (instancetype)initWithWidth:(int)width
                       height:(int)height
                          fps:(int)fps
                  bitrateKbps:(int)bitrateKbps;

- (BOOL)encode:(CVPixelBufferRef)pixelBuffer
     captureNs:(uint64_t)captureNs
      keyframe:(BOOL)forceKeyframe;

// Same, but the result goes to completion instead of onEncoded/onDropped.
- (BOOL)encode:(CVPixelBufferRef)pixelBuffer
     captureNs:(uint64_t)captureNs
      keyframe:(BOOL)forceKeyframe
    completion:(MRDPEncodeCompletion)completion;

- (void)invalidate;

@end

uint64_t mrdp_now_ns(void);
