// macrdp: a page of text that scrolls over the whole screen, so that every
// picture has something in it.
//
//   motion SECONDS
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		const double seconds = argc > 1 ? atof(argv[1]) : 10;
		NSApplication.sharedApplication.activationPolicy = NSApplicationActivationPolicyAccessory;
		const NSRect frame = NSScreen.mainScreen.frame;
		const CGFloat height = frame.size.height * 4;
		NSImage* page = [NSImage imageWithSize:NSMakeSize(frame.size.width, height)
		                               flipped:YES
		                        drawingHandler:^BOOL(NSRect r) {
			                        [NSColor.whiteColor setFill];
			                        NSRectFill(r);
			                        srandom(1);
			                        for (CGFloat y = 0; y < height; y += 16)
			                        {
				                        NSMutableString* line = [NSMutableString string];
				                        while (line.length < frame.size.width / 6)
				                        {
					                        for (long n = 2 + random() % 9; n > 0; n--)
						                        [line appendFormat:@"%c", (char)('a' + random() % 26)];
					                        [line appendString:@" "];
				                        }
				                        [line drawAtPoint:NSMakePoint(8, y)
				                            withAttributes:@{
					                            NSFontAttributeName : [NSFont systemFontOfSize:12],
					                            NSForegroundColorAttributeName : random() % 5 ? NSColor.blackColor : NSColor.blueColor
				                            }];
			                        }
			                        return YES;
		                        }];
		NSWindow* window = [[NSWindow alloc] initWithContentRect:frame
		                                               styleMask:NSWindowStyleMaskBorderless
		                                                 backing:NSBackingStoreBuffered
		                                                   defer:NO];
		window.level = NSFloatingWindowLevel;
		window.contentView.wantsLayer = YES;
		CALayer* layer = [CALayer layer];
		layer.frame = window.contentView.bounds;
		layer.contents = (__bridge id)[page CGImageForProposedRect:NULL context:nil hints:nil];
		layer.contentsRect = CGRectMake(0, 0, 1, 0.25);
		[window.contentView.layer addSublayer:layer];
		[window orderFrontRegardless];
		__block int n = 0;
		[NSTimer scheduledTimerWithTimeInterval:1 / 60.0
		                                repeats:YES
		                                  block:^(NSTimer* t) {
			                                  n++;
			                                  [CATransaction begin];
			                                  CATransaction.disableActions = YES;
			                                  layer.contentsRect = CGRectMake(0, fabs(fmod(n * 9.0 / height, 1.5) - 0.75), 1, 0.25);
			                                  [CATransaction commit];
		                                  }];
		[NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
	}
	return 0;
}
