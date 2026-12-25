// macrdp: a slider's knob, dragged by accessibility. AppKit follows it only
// while this Mac's own mouse button is down, so events that only the app gets
// don't move it.
#pragma once

#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>

@interface MRDPSlider : NSObject

// The one at a point of the desktop. nil: none, or one that takes events.
+ (instancetype)at:(CGPoint)point of:(AXUIElementRef)app;

- (void)dragTo:(CGPoint)point;

@end
