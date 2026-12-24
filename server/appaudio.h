// macrdp: what one app plays, for the viewer to play.
#pragma once

#import <Foundation/Foundation.h>

@interface MRDPAppAudio : NSObject
// onSound gets 48 kHz stereo samples, interleaved, on a queue of its own, and
// nothing while the app is silent.
- (instancetype)initWithProcess:(pid_t)pid onSound:(void (^)(const int16_t* samples, size_t frames))onSound;
- (void)start;
- (void)stop;
@end
