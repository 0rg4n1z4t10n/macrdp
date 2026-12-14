// macrdp: the Mac's sound, played on the client (MS-RDPEA).
//
// ScreenCaptureKit captures what the Mac plays (no audio driver needed); the
// samples are queued here and sent over the RDP sound channel in 20 ms
// blocks, as Opus where the client and FreeRDP can, otherwise as PCM.
#pragma once

#import <Foundation/Foundation.h>

#include <freerdp/freerdp.h>
#include <winpr/wtypes.h>

// The format captured: 48 kHz stereo.
#define MRDP_AUDIO_RATE 48000
#define MRDP_AUDIO_CHANNELS 2

@interface MRDPAudio : NSObject

// vcm: the connection's virtual channel manager. wake: an event the peer
// thread waits on, set when samples arrive.
- (instancetype)initWithChannelManager:(HANDLE)vcm context:(rdpContext*)context wake:(HANDLE)wake;

// Any thread: queue captured samples (interleaved floats). Only the newest
// 200 ms are kept, so a client that falls behind hears the present, not a
// growing delay.
- (void)pushSamples:(const float*)samples frames:(size_t)frames channels:(uint32_t)channels;

// Peer thread only, from here on.

// Opens the sound channel once the client has joined it.
- (BOOL)open;
@property(nonatomic, readonly) BOOL isOpen;
- (HANDLE)eventHandle;
// Reads the client's messages and sends queued samples. Returns NO when the
// channel failed.
- (BOOL)check;
- (void)close;

@end
