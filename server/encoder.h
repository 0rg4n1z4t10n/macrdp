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
@end

@interface MRDPEncoder : NSObject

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

- (void)invalidate;

@end

uint64_t mrdp_now_ns(void);
