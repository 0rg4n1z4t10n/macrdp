// macrdp: the mouse pointer. See cursor.h.
//
// The pointer is polled on the main queue every 16 ms: macOS has no public
// notification for pointer shape changes. Rendering a 32x32 image that often
// costs next to nothing. The approach (NSCursor currentSystemCursor, scaled by
// the accessibility pointer size) follows FreeRDP's macOS shadow server.

#import "cursor.h"

#import <AppKit/AppKit.h>
#include <math.h>
#include <os/lock.h>

#define MRDP_CURSOR_POLL_NS (16ull * NSEC_PER_MSEC)

@implementation MRDPCursorShape
{
  @public
	uint32_t _width, _height, _xHot, _yHot;
	NSData* _pixels;
}
- (uint32_t)width
{
	return _width;
}
- (uint32_t)height
{
	return _height;
}
- (uint32_t)xHot
{
	return _xHot;
}
- (uint32_t)yHot
{
	return _yHot;
}
- (NSData*)pixels
{
	return _pixels;
}
- (BOOL)sameAs:(MRDPCursorShape*)other
{
	return other && _width == other->_width && _height == other->_height &&
	       _xHot == other->_xHot && _yHot == other->_yHot && [_pixels isEqualToData:other->_pixels];
}
@end

// The pointer size set in System Settings > Accessibility > Display.
static double accessibility_scale(void)
{
	CFStringRef domain = CFSTR("com.apple.universalaccess");
	(void)CFPreferencesAppSynchronize(domain);
	double scale = 1.0;
	CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("mouseDriverCursorSize"), domain);
	if (value)
	{
		if (CFGetTypeID(value) != CFNumberGetTypeID() ||
		    !CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &scale))
			scale = 1.0;
		CFRelease(value);
	}
	if (!isfinite(scale) || scale < 1.0)
		return 1.0;
	return MIN(scale, 4.0);
}

// Main queue only.
static MRDPCursorShape* read_shape(NSCursor* cursor, double scale, uint32_t maxSize)
{
	@autoreleasepool
	{
		NSImage* image = cursor.image;
		if (!image || maxSize == 0)
			return nil;
		const NSSize size = image.size;
		const NSPoint hot = cursor.hotSpot;
		if (size.width < 1.0 || size.height < 1.0)
			return nil;

		const double fit = (double)maxSize / MAX(size.width, size.height);
		scale = MIN(MAX(scale, 0.25), fit);
		const size_t w = (size_t)MIN(MAX(ceil(size.width * scale), 1.0), (double)maxSize);
		const size_t h = (size_t)MIN(MAX(ceil(size.height * scale), 1.0), (double)maxSize);

		NSRect rect = NSMakeRect(0, 0, (CGFloat)w, (CGFloat)h);
		CGImageRef cg = [image CGImageForProposedRect:&rect context:nil hints:nil];
		if (!cg)
			return nil;

		NSMutableData* data = [NSMutableData dataWithLength:w * h * 4];
		uint8_t* px = data.mutableBytes;
		CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		// Premultiplied BGRA in memory; un-premultiplied below.
		CGContextRef ctx = CGBitmapContextCreate(
		    px, w, h, 8, w * 4, space, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
		CGColorSpaceRelease(space);
		if (!ctx)
			return nil;
		CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
		CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cg);
		CGContextRelease(ctx);

		for (size_t i = 0; i < w * h; i++)
		{
			uint8_t* p = px + i * 4;
			const unsigned a = p[3];
			if (a == 0)
				p[0] = p[1] = p[2] = 0;
			else if (a < 255)
			{
				p[0] = (uint8_t)MIN(255u, (p[0] * 255u + a / 2) / a);
				p[1] = (uint8_t)MIN(255u, (p[1] * 255u + a / 2) / a);
				p[2] = (uint8_t)MIN(255u, (p[2] * 255u + a / 2) / a);
			}
		}

		MRDPCursorShape* shape = [MRDPCursorShape new];
		shape->_width = (uint32_t)w;
		shape->_height = (uint32_t)h;
		shape->_xHot = (uint32_t)MIN(MAX(hot.x * scale, 0.0), (double)w - 1.0);
		shape->_yHot = (uint32_t)MIN(MAX(hot.y * scale, 0.0), (double)h - 1.0);
		shape->_pixels = data;
		return shape;
	}
}

@implementation MRDPCursor
{
	os_unfair_lock _lock;
	// Under _lock.
	CGRect _bounds;
	uint32_t _width, _height;
	MRDPCursorShape* _shape;
	uint64_t _shapeSerial;
	uint32_t _x, _y;
	BOOL _onDisplay;
	uint64_t _positionSerial;

	// Main queue only.
	dispatch_source_t _timer;
	uint32_t _maxSize;
	void (^_onChange)(void);
	double _accessibilityScale;
	uint64_t _lastScaleRead;
	double _lastScale;
}

- (instancetype)initWithDisplayBounds:(CGRect)bounds
                         desktopWidth:(uint32_t)width
                        desktopHeight:(uint32_t)height
                              maxSize:(uint32_t)maxSize
                             onChange:(void (^)(void))onChange
{
	self = [super init];
	if (!self)
		return nil;
	_lock = OS_UNFAIR_LOCK_INIT;
	_bounds = bounds;
	_width = width;
	_height = height;
	_maxSize = maxSize;
	_onChange = [onChange copy];
	_accessibilityScale = 1.0;

	__weak MRDPCursor* weakSelf = self;
	_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, 0), MRDP_CURSOR_POLL_NS,
	                          2 * NSEC_PER_MSEC);
	dispatch_source_set_event_handler(_timer, ^{
		[weakSelf poll];
	});
	dispatch_resume(_timer);
	return self;
}

- (void)dealloc
{
	if (_timer)
		dispatch_source_cancel(_timer);
}

- (void)setDisplayBounds:(CGRect)bounds desktopWidth:(uint32_t)width desktopHeight:(uint32_t)height
{
	os_unfair_lock_lock(&_lock);
	_bounds = bounds;
	_width = width;
	_height = height;
	os_unfair_lock_unlock(&_lock);
}

- (void)stop
{
	// Synchronous, so onChange never runs after this returns.
	void (^stop)(void) = ^{
		if (self->_timer)
		{
			dispatch_source_cancel(self->_timer);
			self->_timer = nil;
		}
		self->_onChange = nil;
	};
	if ([NSThread isMainThread])
		stop();
	else
		dispatch_sync(dispatch_get_main_queue(), stop);
}

- (void)poll
{
	if (!_timer)
		return;

	os_unfair_lock_lock(&_lock);
	const CGRect bounds = _bounds;
	const uint32_t width = _width;
	const uint32_t height = _height;
	os_unfair_lock_unlock(&_lock);
	if (CGRectIsEmpty(bounds) || width == 0 || height == 0)
		return;

	const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	if (now - _lastScaleRead > NSEC_PER_SEC)
	{
		_accessibilityScale = accessibility_scale();
		_lastScaleRead = now;
	}
	// The cursor image is in points; the client's desktop is in pixels.
	const double scale = ((double)width / bounds.size.width) * _accessibilityScale;

	BOOL changed = NO;

	MRDPCursorShape* shape = read_shape(self.instead ?: [NSCursor currentSystemCursor], scale, _maxSize);
	if (shape)
	{
		os_unfair_lock_lock(&_lock);
		if (![shape sameAs:_shape] || scale != _lastScale)
		{
			_shape = shape;
			_shapeSerial++;
			changed = YES;
		}
		os_unfair_lock_unlock(&_lock);
		_lastScale = scale;
	}

	CGEventRef event = CGEventCreate(NULL);
	if (event)
	{
		const CGPoint p = CGEventGetLocation(event);
		CFRelease(event);
		const BOOL on = CGRectContainsPoint(bounds, p);
		uint32_t x = 0, y = 0;
		if (on)
		{
			const double fx = (p.x - bounds.origin.x) * width / bounds.size.width;
			const double fy = (p.y - bounds.origin.y) * height / bounds.size.height;
			x = (uint32_t)MIN(MAX(fx, 0.0), (double)width - 1.0);
			y = (uint32_t)MIN(MAX(fy, 0.0), (double)height - 1.0);
		}
		os_unfair_lock_lock(&_lock);
		if (on != _onDisplay || (on && (x != _x || y != _y)))
		{
			_onDisplay = on;
			_x = x;
			_y = y;
			_positionSerial++;
			changed = YES;
		}
		os_unfair_lock_unlock(&_lock);
	}

	if (changed && _onChange)
		_onChange();
}

- (MRDPCursorShape*)shapeNewerThan:(uint64_t*)serial
{
	MRDPCursorShape* shape = nil;
	os_unfair_lock_lock(&_lock);
	if (_shape && _shapeSerial != *serial)
	{
		shape = _shape;
		*serial = _shapeSerial;
	}
	os_unfair_lock_unlock(&_lock);
	return shape;
}

- (BOOL)positionNewerThan:(uint64_t*)serial x:(uint32_t*)x y:(uint32_t*)y
{
	BOOL result = NO;
	os_unfair_lock_lock(&_lock);
	if (_positionSerial != *serial)
	{
		*serial = _positionSerial;
		if (_onDisplay)
		{
			*x = _x;
			*y = _y;
			result = YES;
		}
	}
	os_unfair_lock_unlock(&_lock);
	return result;
}

@end
