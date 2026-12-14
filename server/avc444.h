// macrdp: AVC444v2, full colour detail with two H.264 streams.
//
// Plain H.264 (AVC420) keeps one colour sample for every 2x2 pixels, which
// blurs coloured text and thin coloured lines. AVC444v2 (MS-RDPEGFX 3.3.8.3.3)
// sends the colour samples 4:2:0 leaves out as a second 4:2:0 picture of the
// same size; the client puts the two back together. Both pictures go through
// the hardware encoder, in two sessions.
#pragma once

#import "encoder.h"

@interface MRDPAVC444Encoder : NSObject <MRDPVideoEncoder>

// Takes 32BGRA frames.
- (instancetype)initWithWidth:(int)width
                       height:(int)height
                          fps:(int)fps
                  bitrateKbps:(int)bitrateKbps;

@end
