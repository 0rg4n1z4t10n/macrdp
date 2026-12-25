// macrdp: pointing things out to the person at this Mac: a pointer of the
// guide's own with a name on it, a ring where they click or hold, and lines
// they draw, over everything on the screen. This Mac's pointer is not moved
// and nothing here takes a click.
#pragma once

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

// Whether a window is one that a guide draws in: over everything, but covering nothing.
BOOL mrdp_guide_window(uint32_t window);

@interface MRDPGuide : NSObject

// Waits for the main queue. name: shown beside the pointer, may be empty.
- (instancetype)initWithName:(NSString*)name;
// The pointer's window, which the guide's own picture leaves out: their
// pointer is drawn on their side. Lines and rings stay in it.
@property(nonatomic, readonly) uint32_t pointerWindow;
@property(nonatomic, readonly) uint32_t colour; // 0xRRGGBB

// Global points, as Core Graphics has them. Any thread; they take effect in order.
- (void)moveTo:(CGPoint)p;
- (void)pressAt:(CGPoint)p;
- (void)releaseAt:(CGPoint)p;
- (void)leave; // the pointer goes; what was drawn fades as it would
- (void)end;   // everything goes

@end
