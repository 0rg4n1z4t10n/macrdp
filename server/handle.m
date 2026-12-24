// macrdp: sliders, scroll bars and dividers by accessibility. See handle.h.

#import "handle.h"

#include <math.h>
#include <os/lock.h>

static id value_of(id el, CFStringRef name)
{
	CFTypeRef v = NULL;
	if (!el || AXUIElementCopyAttributeValue((__bridge AXUIElementRef)el, name, &v) != kAXErrorSuccess || !v)
		return nil;
	return CFBridgingRelease(v);
}

static BOOL number_of(id el, CFStringRef name, double* out)
{
	id v = value_of(el, name);
	if (![v isKindOfClass:NSNumber.class])
		return NO;
	*out = [v doubleValue];
	return YES;
}

static BOOL frame_of(id el, CGRect* out)
{
	id p = value_of(el, kAXPositionAttribute), s = value_of(el, kAXSizeAttribute);
	return p && s && CFGetTypeID((__bridge CFTypeRef)p) == AXValueGetTypeID() &&
	       CFGetTypeID((__bridge CFTypeRef)s) == AXValueGetTypeID() &&
	       AXValueGetValue((__bridge AXValueRef)p, kAXValueTypeCGPoint, &out->origin) &&
	       AXValueGetValue((__bridge AXValueRef)s, kAXValueTypeCGSize, &out->size);
}

static BOOL in_a_page(id el)
{
	for (int up = 0; el && up < 40; up++)
	{
		if ([value_of(el, kAXRoleAttribute) isEqual:@"AXWebArea"])
			return YES;
		el = value_of(el, kAXParentAttribute);
	}
	return NO;
}

@implementation MRDPHandle
{
	id _element;
	BOOL _across;
	double _from; // its value at _start
	double _start;
	double _perPoint;
	double _least, _most;
	dispatch_queue_t _queue;
	os_unfair_lock _lock;
	double _wanted; // under _lock
	BOOL _waiting;  // under _lock
}

+ (instancetype)at:(CGPoint)point of:(AXUIElementRef)app
{
	AXUIElementRef raw = NULL;
	if (AXUIElementCopyElementAtPosition(app, (float)point.x, (float)point.y, &raw) != kAXErrorSuccess || !raw)
		return nil;
	id el = CFBridgingRelease(raw);
	NSString* role = value_of(el, kAXRoleAttribute);
	if ([role isEqual:(__bridge NSString*)kAXValueIndicatorRole])
	{
		el = value_of(el, kAXParentAttribute);
		role = value_of(el, kAXRoleAttribute);
	}
	const BOOL divider = [role isEqual:(__bridge NSString*)kAXSplitterRole];
	const BOOL bar = [role isEqual:(__bridge NSString*)kAXScrollBarRole];
	if (!divider && !bar && ![role isEqual:(__bridge NSString*)kAXSliderRole])
		return nil;
	Boolean settable = false;
	if (AXUIElementIsAttributeSettable((__bridge AXUIElementRef)el, kAXValueAttribute, &settable) != kAXErrorSuccess ||
	    !settable || in_a_page(el))
		return nil;
	MRDPHandle* h = [MRDPHandle new];
	return [h take:el divider:divider bar:bar at:point] ? h : nil;
}

- (BOOL)take:(id)el divider:(BOOL)divider bar:(BOOL)bar at:(CGPoint)point
{
	CGRect track;
	if (!number_of(el, kAXValueAttribute, &_from) || !frame_of(el, &track))
		return NO;
	_element = el;
	_lock = OS_UNFAIR_LOCK_INIT;
	_queue = dispatch_queue_create("macrdp.apps.handle", DISPATCH_QUEUE_SERIAL);
	const BOOL upright = [value_of(el, kAXOrientationAttribute) isEqual:(__bridge NSString*)kAXVerticalOrientationValue];
	_across = divider ? upright : !upright;
	_start = _across ? point.x : point.y;
	_least = bar ? 0 : -HUGE_VAL;
	_most = bar ? 1 : HUGE_VAL;
	if (!bar)
	{
		number_of(el, kAXMinValueAttribute, &_least);
		number_of(el, kAXMaxValueAttribute, &_most);
	}
	if (divider)
	{
		_perPoint = 1;
		return YES;
	}
	const double length = _across ? track.size.width : track.size.height, width = _across ? track.size.height : track.size.width;
	if (length < 1.5 * width || !(_most > _least) || !isfinite(_most - _least)) // or a dial
		return NO;
	CGRect knob = CGRectZero;
	for (id child in value_of(el, kAXChildrenAttribute))
		if ([value_of(child, kAXRoleAttribute) isEqual:(__bridge NSString*)kAXValueIndicatorRole])
			frame_of(child, &knob);
	const double knobLength = _across ? knob.size.width : knob.size.height;
	const double room = length - knobLength;
	if (room < 1)
		return NO;
	const BOOL up = !_across && !bar;
	_perPoint = (_most - _least) / room * (up ? -1 : 1);
	if (!CGRectContainsPoint(CGRectInset(knob, -1, -1), point))
	{
		const double along = _start - (_across ? track.origin.x : track.origin.y) - knobLength / 2;
		_from = up ? _most + along * _perPoint : _least + along * _perPoint;
		[self want:_from];
	}
	return YES;
}

- (void)want:(double)value
{
	os_unfair_lock_lock(&_lock);
	_wanted = fmin(fmax(value, _least), _most);
	const BOOL waiting = _waiting;
	_waiting = YES;
	os_unfair_lock_unlock(&_lock);
	if (waiting)
		return;
	dispatch_async(_queue, ^{
		os_unfair_lock_lock(&self->_lock);
		const double now = self->_wanted;
		self->_waiting = NO;
		os_unfair_lock_unlock(&self->_lock);
		AXUIElementSetAttributeValue((__bridge AXUIElementRef)self->_element, kAXValueAttribute, (__bridge CFTypeRef) @(now));
	});
}

- (void)dragTo:(CGPoint)point
{
	[self want:_from + ((_across ? point.x : point.y) - _start) * _perPoint];
}

@end
