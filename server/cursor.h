// macrdp: the mouse pointer, sent to the client apart from the video.
//
// The client draws the pointer itself, so moving the mouse shows no network or
// encoder delay at all. This watches the pointer's shape and position on the
// shared display and tells the connection when either changes.
#pragma once

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

@class NSCursor;

// A pointer image: BGRA with straight (not premultiplied) alpha, top row
// first, width * 4 bytes per row.
@interface MRDPCursorShape : NSObject
@property(nonatomic, readonly) uint32_t width;
@property(nonatomic, readonly) uint32_t height;
@property(nonatomic, readonly) uint32_t xHot;
@property(nonatomic, readonly) uint32_t yHot;
@property(nonatomic, readonly) NSData* pixels;
@end

@interface MRDPCursor : NSObject

// bounds: the shared display in global points. width/height: the RDP desktop
// size in pixels. maxSize: the largest pointer the client takes, in pixels.
// onChange runs on the main queue whenever the shape or position changed.
- (instancetype)initWithDisplayBounds:(CGRect)bounds
                         desktopWidth:(uint32_t)width
                        desktopHeight:(uint32_t)height
                              maxSize:(uint32_t)maxSize
                             onChange:(void (^)(void))onChange;

- (void)setDisplayBounds:(CGRect)bounds desktopWidth:(uint32_t)width desktopHeight:(uint32_t)height;

// Shown in place of the system's pointer while it isn't nil.
@property(atomic) NSCursor* instead;

// Stops watching. Safe to call more than once.
- (void)stop; // waits for the main queue

// The current shape when it changed since *serial, which is then updated.
// Any thread.
- (MRDPCursorShape*)shapeNewerThan:(uint64_t*)serial;

// The pointer position in desktop pixels when it moved since *serial, which
// is then updated. Returns NO when it did not move or is off the display.
// Any thread.
- (BOOL)positionNewerThan:(uint64_t*)serial x:(uint32_t*)x y:(uint32_t*)y;

@end
