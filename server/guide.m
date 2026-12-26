// macrdp: pointing things out to the person at this Mac. See guide.h.

#import "guide.h"

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>

#include <math.h>
#include <os/lock.h>

#define TAG_LONGEST 220.0
#define TAG_HEIGHT 20.0
#define RING_RADIUS 30.0
#define RING_SHORTEST 1.2 // seconds a click's ring is seen
#define LINES_STAY 4.0
#define FADE 0.5
#define DRAG_FROM 5.0 // points the pointer moves before a press is a line
#define MOST_POINTS 2000

static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableIndexSet* g_windows;

BOOL mrdp_guide_window(uint32_t window)
{
	os_unfair_lock_lock(&g_lock);
	const BOOL yes = [g_windows containsIndex:window];
	os_unfair_lock_unlock(&g_lock);
	return yes;
}

static void show(NSWindow* w)
{
	[w orderFrontRegardless];
	os_unfair_lock_lock(&g_lock);
	if (!g_windows)
		g_windows = [NSMutableIndexSet indexSet];
	[g_windows addIndex:(NSUInteger)w.windowNumber];
	os_unfair_lock_unlock(&g_lock);
}

static void dispose_of(NSWindow* w)
{
	const NSInteger number = w.windowNumber;
	[w orderOut:nil];
	[w close];
	if (number <= 0)
		return;
	os_unfair_lock_lock(&g_lock);
	[g_windows removeIndex:(NSUInteger)number];
	os_unfair_lock_unlock(&g_lock);
}

static NSPoint to_cocoa(CGPoint p)
{
	return NSMakePoint(p.x, CGDisplayBounds(CGMainDisplayID()).size.height - p.y);
}

static CGRect display_around(CGPoint p)
{
	CGDirectDisplayID d = 0;
	uint32_t n = 0;
	if (CGGetDisplaysWithPoint(p, 1, &d, &n) != kCGErrorSuccess || !n)
		d = CGMainDisplayID();
	return CGDisplayBounds(d);
}

static NSWindow* overlay(NSRect frame)
{
	NSPanel* w = [[NSPanel alloc] initWithContentRect:frame
	                                        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
	                                          backing:NSBackingStoreBuffered
	                                            defer:NO];
	w.releasedWhenClosed = NO;
	w.opaque = NO;
	w.backgroundColor = NSColor.clearColor;
	w.hasShadow = NO;
	w.ignoresMouseEvents = YES;
	w.hidesOnDeactivate = NO;
	w.canHide = NO;
	w.animationBehavior = NSWindowAnimationBehaviorNone;
	w.level = CGWindowLevelForKey(kCGAssistiveTechHighWindowLevelKey);
	w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
	                       NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenAuxiliary;
	NSView* v = [NSView new];
	v.layer = [CALayer layer];
	v.wantsLayer = YES;
	w.contentView = v;
	return w;
}

static void fade(CALayer* l, double after)
{
	[CATransaction begin];
	[CATransaction setCompletionBlock:^{
		[l removeFromSuperlayer];
	}];
	CABasicAnimation* a = [CABasicAnimation animationWithKeyPath:@"opacity"];
	a.fromValue = @1;
	a.toValue = @0;
	a.beginTime = CACurrentMediaTime() + MAX(after, 0);
	a.duration = FADE;
	a.fillMode = kCAFillModeForwards;
	a.removedOnCompletion = NO;
	[l addAnimation:a forKey:@"fade"];
	[CATransaction commit];
}

static CAShapeLayer* stroke(CGColorRef colour, double width)
{
	CAShapeLayer* l = [CAShapeLayer layer];
	l.fillColor = NULL;
	l.strokeColor = colour;
	l.lineWidth = width;
	l.lineCap = kCALineCapRound;
	l.lineJoin = kCALineJoinRound;
	l.contentsScale = 2;
	l.actions = @{ @"path" : NSNull.null };
	return l;
}

@implementation MRDPGuide
{
	// Main queue.
	NSWindow* _pointer;
	CALayer* _tag;
	NSColor* _ink;
	NSWindow* _canvas; // over one display while something is drawn
	CGRect _canvasOf;
	uint64_t _drawn; // counts what was drawn, for the end of it
	BOOL _pressed, _line, _ended;
	CGPoint _from;
	double _pressTime;
	CALayer* _ring;
	NSMutableArray<CALayer*>* _lines;
	CAShapeLayer* _edge;
	CAShapeLayer* _core;
	CGMutablePathRef _path;
	int _points;
}

- (instancetype)initWithName:(NSString*)name
{
	if (!(self = [super init]))
		return nil;
	static _Atomic(unsigned) count;
	static const uint32_t colours[] = { 0xff7a00, 0x9b4dff, 0x00a884, 0xff2d78 };
	_colour = colours[count++ % 4];
	_ink = [NSColor colorWithSRGBRed:(_colour >> 16) / 255.0
	                           green:(_colour >> 8 & 255) / 255.0
	                            blue:(_colour & 255) / 255.0
	                           alpha:1];
	_lines = [NSMutableArray array];
	void (^make)(void) = ^{
		[self makePointer:name];
	};
	if (NSThread.isMainThread)
		make();
	else
		dispatch_sync(dispatch_get_main_queue(), make);
	return self;
}

- (void)dealloc
{
	CGPathRelease(_path);
}

// The window is centred on the pointer's tip, so that the name can go on
// either side of it.
- (void)makePointer:(NSString*)name
{
	const NSSize size = NSMakeSize(2 * (TAG_LONGEST + 24), 2 * (TAG_HEIGHT + 32));
	_pointer = overlay(NSMakeRect(0, 0, size.width, size.height));
	CALayer* root = _pointer.contentView.layer;

	CAShapeLayer* arrow = stroke(NSColor.whiteColor.CGColor, 1.5);
	arrow.fillColor = _ink.CGColor;
	CGMutablePathRef p = CGPathCreateMutable();
	static const CGPoint outline[] = { { 0, 0 }, { 0, -20 }, { 5, -15.5 }, { 8.5, -23 }, { 12, -21.4 }, { 8.7, -14 }, { 15, -14 } };
	CGPathAddLines(p, NULL, outline, sizeof(outline) / sizeof(outline[0]));
	CGPathCloseSubpath(p);
	arrow.path = p;
	CGPathRelease(p);
	arrow.position = CGPointMake(size.width / 2, size.height / 2);
	arrow.shadowOpacity = 0.4f;
	arrow.shadowRadius = 2;
	arrow.shadowOffset = CGSizeMake(0, -1);
	[root addSublayer:arrow];

	if (name.length)
	{
		NSFont* font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
		const double w = MIN(ceil([name sizeWithAttributes:@{ NSFontAttributeName : font }].width) + 16, TAG_LONGEST);
		_tag = [CALayer layer];
		_tag.backgroundColor = _ink.CGColor;
		_tag.cornerRadius = TAG_HEIGHT / 2;
		_tag.anchorPoint = CGPointZero;
		_tag.bounds = CGRectMake(0, 0, w, TAG_HEIGHT);
		_tag.actions = @{ @"position" : NSNull.null };
		CATextLayer* text = [CATextLayer layer];
		text.string = name;
		text.font = (__bridge CFTypeRef)font;
		text.fontSize = 12;
		text.foregroundColor = NSColor.whiteColor.CGColor;
		text.alignmentMode = kCAAlignmentCenter;
		text.truncationMode = kCATruncationEnd;
		text.contentsScale = 2;
		text.frame = CGRectMake(6, 1, w - 12, TAG_HEIGHT - 4);
		[_tag addSublayer:text];
		[root addSublayer:_tag];
	}
	// Always there, if not to be seen: a capture can only leave out a window it can find.
	_pointer.alphaValue = 0;
	show(_pointer);
	_pointerWindow = (uint32_t)_pointer.windowNumber;
}

- (void)on:(void (^)(void))what
{
	dispatch_async(dispatch_get_main_queue(), ^{
		if (self->_ended)
			return;
		[CATransaction begin];
		[CATransaction setDisableActions:YES];
		what();
		[CATransaction commit];
	});
}

- (void)place:(CGPoint)p
{
	const NSSize size = _pointer.frame.size;
	const NSPoint at = to_cocoa(p);
	const CGRect d = display_around(p);
	const double w = _tag.bounds.size.width;
	const BOOL left = p.x + 14 + w > CGRectGetMaxX(d), above = p.y + 24 + TAG_HEIGHT > CGRectGetMaxY(d);
	_tag.position = CGPointMake(size.width / 2 + (left ? -w - 6 : 14), size.height / 2 + (above ? 6 : -24 - TAG_HEIGHT));
	[_pointer setFrameOrigin:NSMakePoint(at.x - size.width / 2, at.y - size.height / 2)];
	if (_pointer.alphaValue < 1)
		_pointer.alphaValue = 1;
}

- (CGPoint)onCanvas:(CGPoint)p
{
	return CGPointMake(p.x - _canvasOf.origin.x, CGRectGetMaxY(_canvasOf) - p.y);
}

- (void)moveTo:(CGPoint)p
{
	[self on:^{
		[self place:p];
		if (self->_pressed)
			[self drawTo:p];
	}];
}

- (void)pressAt:(CGPoint)p
{
	[self on:^{
		[self place:p];
		if (self->_pressed)
			return;
		self->_pressed = YES;
		self->_line = NO;
		self->_from = p;
		self->_pressTime = CACurrentMediaTime();
		self->_drawn++;
		const CGRect d = display_around(p);
		if (self->_canvas && !CGRectEqualToRect(d, self->_canvasOf))
			[self wipe];
		if (!self->_canvas)
		{
			const NSPoint corner = to_cocoa(CGPointMake(d.origin.x, CGRectGetMaxY(d)));
			self->_canvasOf = d;
			self->_canvas = overlay(NSMakeRect(corner.x, corner.y, d.size.width, d.size.height));
			show(self->_canvas);
			show(self->_pointer);
		}
		[self ringAt:[self onCanvas:p]];
	}];
}

- (void)ringAt:(CGPoint)c
{
	CALayer* ring = [CALayer layer];
	ring.position = c;
	const CGRect box = CGRectMake(-RING_RADIUS, -RING_RADIUS, 2 * RING_RADIUS, 2 * RING_RADIUS);
	CGPathRef circle = CGPathCreateWithEllipseInRect(box, NULL);
	CAShapeLayer* edge = stroke(NSColor.whiteColor.CGColor, 8);
	CAShapeLayer* core = stroke(_ink.CGColor, 5);
	core.fillColor = [_ink colorWithAlphaComponent:0.18].CGColor;
	edge.path = core.path = circle;
	CGPathRelease(circle);
	[ring addSublayer:edge];
	[ring addSublayer:core];
	CABasicAnimation* grow = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
	grow.fromValue = @0.3;
	grow.toValue = @1;
	grow.duration = 0.15;
	grow.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
	[ring addAnimation:grow forKey:@"grow"];
	[_canvas.contentView.layer addSublayer:ring];
	_ring = ring;
}

- (void)drawTo:(CGPoint)p
{
	if (!_line && hypot(p.x - _from.x, p.y - _from.y) < DRAG_FROM)
		return;
	const CGPoint c = [self onCanvas:p];
	if (!_line || _points >= MOST_POINTS)
	{
		const CGPoint start = _line ? CGPathGetCurrentPoint(_path) : [self onCanvas:_from];
		_line = YES;
		[_ring removeFromSuperlayer];
		_ring = nil;
		CGPathRelease(_path);
		_path = CGPathCreateMutable();
		CGPathMoveToPoint(_path, NULL, start.x, start.y);
		_points = 0;
		_edge = stroke(NSColor.whiteColor.CGColor, 8);
		_core = stroke(_ink.CGColor, 5);
		CALayer* line = [CALayer layer];
		[line addSublayer:_edge];
		[line addSublayer:_core];
		[_canvas.contentView.layer addSublayer:line];
		[_lines addObject:line];
	}
	CGPathAddLineToPoint(_path, NULL, c.x, c.y);
	_points++;
	CGPathRef now = CGPathCreateCopy(_path);
	_edge.path = _core.path = now;
	CGPathRelease(now);
}

- (void)releaseAt:(CGPoint)p
{
	[self on:^{
		if (!self->_pressed)
			return;
		[self place:p];
		[self drawTo:p];
		[self lift];
	}];
}

- (void)lift
{
	_pressed = NO;
	double left = LINES_STAY;
	if (_ring)
	{
		const double after = MAX(RING_SHORTEST - (CACurrentMediaTime() - _pressTime), 0);
		fade(_ring, after);
		_ring = nil;
		left = _lines.count ? MAX(LINES_STAY, after) : after;
	}
	const uint64_t drawn = _drawn;
	__weak MRDPGuide* weak = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(left * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		MRDPGuide* me = weak;
		if (!me || me->_drawn != drawn)
			return;
		for (CALayer* l in me->_lines)
			fade(l, 0);
		[me->_lines removeAllObjects];
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((FADE + 0.1) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			MRDPGuide* still = weak;
			if (still && still->_drawn == drawn)
				[still wipe];
		});
	});
}

- (void)wipe
{
	dispose_of(_canvas);
	_canvas = nil;
	_ring = nil;
	[_lines removeAllObjects];
}

- (void)leave
{
	[self on:^{
		if (self->_pressed)
			[self lift];
		self->_pointer.alphaValue = 0;
	}];
}

- (void)end
{
	[self on:^{
		self->_ended = YES;
		self->_drawn++;
		[self wipe];
		dispose_of(self->_pointer);
		self->_pointer = nil;
	}];
}

@end
