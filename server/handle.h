// macrdp: a slider's knob, a scroll bar's or a divider between panes, dragged
// by accessibility. AppKit follows one by this Mac's own mouse button, so
// events that only the app gets don't move it.
#pragma once

#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>

@interface MRDPHandle : NSObject

// The one at a point of the desktop. nil: none, or one that takes events.
+ (instancetype)at:(CGPoint)point of:(AXUIElementRef)app;

- (void)dragTo:(CGPoint)point;

@end
