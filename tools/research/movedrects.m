// Does macOS report scrolling as a move rather than as new pixels?
//
// Windows' RDP server sends a scroll or a window drag as a copy of pixels the
// client already has (a surface-to-surface blit) plus the strip that is new;
// that is much of why scrolling feels instant. macOS's CGDisplayStream (and
// SkyLight's SLDisplayStream under it) reports "moved rects" with a delta.
// This scrolls a page of text in a window and counts, per captured frame, how
// much was reported moved and how much as changed.
//
//   movedrects [seconds]
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>
#include <dlfcn.h>

typedef CFTypeRef ds_ref;
typedef void (^ds_handler)(int32_t status, uint64_t time, IOSurfaceRef surface, CFTypeRef update);
typedef ds_ref (*ds_create_fn)(CGDirectDisplayID, size_t, size_t, int32_t, CFDictionaryRef, dispatch_queue_t,
                               ds_handler);
typedef CGError (*ds_start_fn)(ds_ref);
typedef const CGRect *(*ds_rects_fn)(CFTypeRef update, int type, size_t *count);
typedef void (*ds_delta_fn)(CFTypeRef update, CGFloat *dx, CGFloat *dy);

static void *sym(const char *name) {
	static void *cg;
	if (!cg) cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
	return cg ? dlsym(cg, name) : NULL;
}

static double area(const CGRect *r, size_t n) {
	double a = 0;
	for (size_t i = 0; i < n; i++) a += r[i].size.width * r[i].size.height;
	return a;
}

int main(int argc, char **argv) {
	@autoreleasepool {
		double seconds = argc > 1 ? atof(argv[1]) : 5;
		ds_create_fn create = sym("CGDisplayStreamCreateWithDispatchQueue");
		ds_start_fn start = sym("CGDisplayStreamStart");
		ds_rects_fn rects = sym("CGDisplayStreamUpdateGetRects");
		ds_delta_fn delta = sym("CGDisplayStreamUpdateGetMovedRectsDelta");
		if (!create || !start || !rects || !delta) {
			printf("movedrects: this macOS has no CGDisplayStream\n");
			return 1;
		}
		[NSApplication sharedApplication];
		NSApp.activationPolicy = NSApplicationActivationPolicyRegular;
		NSRect frame = NSMakeRect(100, 100, 900, 700);
		NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
		                                            styleMask:NSWindowStyleMaskTitled
		                                              backing:NSBackingStoreBuffered
		                                                defer:NO];
		NSScrollView *sv = [[NSScrollView alloc] initWithFrame:((NSView *)win.contentView).bounds];
		sv.hasVerticalScroller = YES;
		NSTextView *tv = [[NSTextView alloc] initWithFrame:sv.bounds];
		NSMutableString *text = [NSMutableString string];
		for (int i = 0; i < 3000; i++)
			[text appendFormat:@"%05d The quick brown fox jumps over the lazy dog, scrolling down a remote desktop.\n", i];
		tv.string = text;
		tv.font = [NSFont fontWithName:@"Menlo" size:13];
		sv.documentView = tv;
		win.contentView = sv;
		[win makeKeyAndOrderFront:nil];
		[NSApp activateIgnoringOtherApps:YES];

		CGDirectDisplayID display = CGMainDisplayID();
		size_t w = CGDisplayPixelsWide(display), h = CGDisplayPixelsHigh(display);
		__block int frames = 0, withMoves = 0;
		__block double movedArea = 0, dirtyArea = 0, dirtyWhenMoved = 0;
		__block NSMutableDictionary<NSString *, NSNumber *> *deltas = [NSMutableDictionary dictionary];
		__block BOOL scrolling = NO;
		dispatch_queue_t q = dispatch_queue_create("movedrects", DISPATCH_QUEUE_SERIAL);
		NSDictionary *props = @{ @"kCGDisplayStreamMinimumFrameTime" : @(1.0 / 60) };
		ds_ref stream = create(display, w, h, 'BGRA', (__bridge CFDictionaryRef)props, q,
		                       ^(int32_t status, uint64_t t, IOSurfaceRef s, CFTypeRef update) {
			                       if (status != 0 || !update || !scrolling) return;
			                       size_t nm = 0, nd = 0;
			                       const CGRect *m = rects(update, 1, &nm); // moved
			                       const CGRect *d = rects(update, 2, &nd); // dirty
			                       frames++;
			                       double ma = m ? area(m, nm) : 0, da = d ? area(d, nd) : 0;
			                       movedArea += ma;
			                       dirtyArea += da;
			                       if (nm > 0) {
				                       withMoves++;
				                       dirtyWhenMoved += da;
				                       CGFloat dx = 0, dy = 0;
				                       delta(update, &dx, &dy);
				                       NSString *k = [NSString stringWithFormat:@"%+.0f,%+.0f", dx, dy];
				                       deltas[k] = @(deltas[k].intValue + 1);
			                       }
		                       });
		if (!stream || start(stream) != kCGErrorSuccess) {
			printf("movedrects: could not start CGDisplayStream\n");
			return 1;
		}
		__block int ticks = 0;
		NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 60 repeats:YES block:^(NSTimer *t) {
			scrolling = YES;
			NSPoint p = sv.contentView.bounds.origin;
			p.y += 16; // about one line per frame
			[sv.contentView scrollToPoint:p];
			[sv reflectScrolledClipView:sv.contentView];
			ticks++;
		}];
		[[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
		[timer invalidate];
		dispatch_sync(q, ^{
			printf("movedrects: %d scroll steps, %d frames captured while scrolling, %d with moved rects\n", ticks,
			       frames, withMoves);
			printf("movedrects: per frame, moved %.0f px, dirty %.0f px; dirty in frames with moves %.0f px\n",
			       frames ? movedArea / frames : 0, frames ? dirtyArea / frames : 0,
			       withMoves ? dirtyWhenMoved / withMoves : 0);
			printf("movedrects: move deltas seen (dx,dy: frames): %s\n",
			       [[deltas description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String);
		});
		return 0;
	}
}
