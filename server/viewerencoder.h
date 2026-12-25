// macrdp: the low-latency video encoder of the macrdp viewer's protocol.
#pragma once

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

typedef enum
{
	CODEC_AUTO = 0,
	CODEC_HEVC444 = 1,
	CODEC_HEVC = 2,
	CODEC_H264 = 3,
} viewer_codec;

const char* mrdp_codec_name(int codec);

// One encoded picture, in the form VideoToolbox makes it: NAL units each
// after a 4-byte big-endian length (what a CMSampleBuffer holds), with the
// parameter sets apart.
@interface MRDPViewerPicture : NSObject
@property(nonatomic) NSData* data;
@property(nonatomic) NSArray<NSData*>* parameterSets; // keyframes only
@property(nonatomic) BOOL keyframe;
@property(nonatomic) uint32_t number;
@property(nonatomic) uint64_t captureNs;
@property(nonatomic) uint64_t submitNs;
@property(nonatomic) uint64_t encodedNs;
@property(nonatomic) BOOL refresh;
@end

@interface MRDPViewerEncoder : NSObject
@property(nonatomic, readonly) int codec;
@property(nonatomic, readonly) int width;
@property(nonatomic, readonly) int height;
@property(nonatomic, readonly) BOOL usingHardware;
@property(nonatomic, readonly) BOOL wantsBGRA; // 4:4:4 starts from BGRA
- (instancetype)initWithCodec:(int)codec
                        width:(int)width
                       height:(int)height
                          fps:(int)fps
                  bitrateKbps:(int)kbps;
- (BOOL)encode:(CVPixelBufferRef)frame
       picture:(MRDPViewerPicture*)picture
      keyframe:(BOOL)keyframe
    completion:(void (^)(MRDPViewerPicture* done))completion;
// Lowers the bit rate to this at most; 0: as it was made.
- (void)limitKbps:(int)kbps;
- (void)invalidate;
@end
