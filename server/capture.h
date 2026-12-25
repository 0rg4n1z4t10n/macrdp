// macrdp: screen capture with ScreenCaptureKit.
#pragma once

#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

// Anything that produces screen frames. Capture is behind this protocol so
// other backends (CGDisplayStream, a virtual display driver, ...) can be
// swapped in and measured against ScreenCaptureKit.
@protocol MRDPFrameSource <NSObject>
@property(nonatomic, readonly) CGRect bounds; // the display in global points
@property(nonatomic, readonly) int width;     // frame size in pixels (even)
@property(nonatomic, readonly) int height;
// Called for every frame that changed. The pixel buffer is 4:2:0 full range
// BT.709 (or 32BGRA where the backend was asked for it) and only valid during the call (retain it to keep it). displayNs is
// when the frame reached the screen, on the mrdp_now_ns clock, or 0.
@property(nonatomic, copy) void (^onFrame)(CVPixelBufferRef frame, uint64_t displayNs);
@property(nonatomic, copy) void (^onStopped)(NSError *error);
// Set before start: 32BGRA frames instead of 4:2:0.
@property(nonatomic) BOOL capturesBGRA;
// Set before start: the frame size to capture at, in place of the display's
// own (which CoreGraphics can report late after the display changes size).
- (void)setOutputWidth:(int)width height:(int)height;
- (BOOL)start;
- (void)stop;
@end

// ScreenCaptureKit backend.
@interface MRDPCapture : NSObject <MRDPFrameSource>

@property(nonatomic, readonly) CGDirectDisplayID displayID;
@property(nonatomic, readonly) CGRect bounds;
@property(nonatomic, readonly) int width;
@property(nonatomic, readonly) int height;
@property(nonatomic, copy) void (^onFrame)(CVPixelBufferRef frame, uint64_t displayNs);
@property(nonatomic, copy) void (^onStopped)(NSError *error);

// Set before start to also capture what the Mac plays (48 kHz stereo,
// leaving out macrdp's own sound). onAudio gets interleaved floats on a
// queue of its own.
@property(nonatomic) BOOL capturesAudio;

// Set before start: 32BGRA frames instead of 4:2:0 (for AVC444).
@property(nonatomic) BOOL capturesBGRA;
@property(nonatomic, copy) void (^onAudio)(const float *samples, size_t frames, uint32_t channels);

- (void)setOutputWidth:(int)width height:(int)height;

// Whether the Mac's pointer is part of the picture (NO unless set). On the
// queue given to init.
- (void)showPointer:(BOOL)show;

// Once started: a window that the pictures don't show, from a moment after
// this. 0: none.
- (void)leaveOut:(uint32_t)window;

// Set before start: how many pictures ScreenCaptureKit may have ready at
// once (default 6), and whether to read a Retina screen at its size in
// points (nominal) rather than at its full pixels (best, the default).
@property(nonatomic) int queueDepth;
@property(nonatomic) BOOL nominalResolution;

// maxWidth: scale down wider displays (0 for native pixels).
- (instancetype)initWithDisplay:(CGDirectDisplayID)display
                       maxWidth:(int)maxWidth
                            fps:(int)fps
                          queue:(dispatch_queue_t)queue;

@end

// CGDisplayStream backend: the older capture API, kept to compare with
// ScreenCaptureKit. It has no sound. Returns nil where macOS no longer has it.
@interface MRDPDisplayStream : NSObject <MRDPFrameSource>
@property(nonatomic, readonly) CGRect bounds;
@property(nonatomic, readonly) int width;
@property(nonatomic, readonly) int height;
@property(nonatomic, copy) void (^onFrame)(CVPixelBufferRef frame, uint64_t displayNs);
@property(nonatomic, copy) void (^onStopped)(NSError *error);
@property(nonatomic) BOOL capturesBGRA;
- (void)setOutputWidth:(int)width height:(int)height;
- (instancetype)initWithDisplay:(CGDirectDisplayID)display
                            fps:(int)fps
                          queue:(dispatch_queue_t)queue;
@end

BOOL mrdp_capture_has_access(void);

// The frame size MRDPCapture uses for a display: its pixel size, scaled down
// to maxWidth (0 for no limit), rounded down to even numbers.
void mrdp_capture_size(CGDirectDisplayID display, int maxWidth, int *width, int *height);
