// macrdp: a virtual display the size of the client's window.
//
// RDP clients ask for a desktop of their own size (and change it when their
// window is resized). macOS can create a display of any size with the
// CGVirtualDisplay classes in CoreGraphics (not public API, but used by
// several display tools since macOS 11). While the session lasts, the Mac's
// own screens mirror the virtual one, so every window shows on it.
#pragma once

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

// Calls on one display must not overlap (use one serial queue); each may
// wait up to two seconds for macOS.
@interface MRDPVirtualDisplay : NSObject

@property(nonatomic, readonly) CGDirectDisplayID displayID;
@property(nonatomic, readonly) int pixelWidth;  // what the display shows now
@property(nonatomic, readonly) int pixelHeight;
@property(nonatomic, readonly) BOOL hiDPI;

// width and height in pixels (even). hiDPI: draw at twice the scale, so
// the desktop has width/2 by height/2 points; where macOS gives no HiDPI
// mode, the display is width/2 by height/2 pixels at 1x and hiDPI says NO.
// Returns nil where macOS offers no virtual displays.
- (instancetype)initWithWidth:(int)width height:(int)height hiDPI:(BOOL)hiDPI refreshRate:(double)hz;

// Changes the size; waits up to two seconds for macOS to apply it (twice
// that when a HiDPI mode is hard to get). Returns whether the display now
// has that size; with hiDPI, check the hiDPI property, as above.
- (BOOL)resizeToWidth:(int)width height:(int)height hiDPI:(BOOL)hiDPI;

// Makes the Mac's other screens mirror this display (undone by invalidate
// or when macrdp exits).
- (BOOL)mirrorOtherDisplays;

// Stops mirroring and removes the display.
- (void)invalidate;

@end

// The largest size a virtual display is made with, in pixels.
#define MRDP_VDISPLAY_MAX_SIDE 8192

// The display modes macOS offers for a display, HiDPI ones included, as
// text for the log.
NSString *mrdp_display_modes(CGDirectDisplayID display);

// The program to run as `program --choose-display-mode ID W H POINTS` when
// this process can't pick a HiDPI mode itself (after ScreenCaptureKit).
void mrdp_vdisplay_set_mode_helper(const char *executable);

// Call first in main: when the arguments are --choose-display-mode ...,
// picks that mode and returns the exit status; otherwise returns -1.
int mrdp_choose_display_mode_main(int argc, char **argv);
