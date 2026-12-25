// macrdp: what a connection may do. See modes.h.

#import "modes.h"

#include <stdatomic.h>

#include "log.h"

static _Atomic(uint8_t) g_most = MRDP_CONTROL;
static NSMutableArray<MRDPPermission*>* g_all; // synchronized on the class

static BOOL valid(mrdp_mode m)
{
	return m >= MRDP_WATCH && m <= MRDP_CONTROL;
}

static const char* name_of(mrdp_mode m)
{
	return m == MRDP_CONTROL ? "control" : m == MRDP_GUIDE ? "guide" : "watch";
}

@interface MRDPPermission ()
@property(nonatomic, readonly) BOOL wasLetIn;
@end

@implementation MRDPPermission
{
	_Atomic(uint8_t) _most;
	_Atomic(uint8_t) _wanted;
	atomic_bool _letIn;
	NSRecursiveLock* _changing;
	void (^_onChange)(void);
}

- (instancetype)initWithName:(NSString*)who
{
	if (!(self = [super init]))
		return nil;
	_who = [who copy];
	_canGuide = YES;
	_changing = [NSRecursiveLock new];
	atomic_store(&_wanted, MRDP_CONTROL);
	@synchronized(MRDPPermission.class)
	{
		atomic_store(&_most, atomic_load(&g_most));
		if (!g_all)
			g_all = [NSMutableArray array];
		[g_all addObject:self];
	}
	return self;
}

+ (NSArray<MRDPPermission*>*)all
{
	@synchronized(MRDPPermission.class)
	{
		return [g_all copy] ?: @[];
	}
}

- (mrdp_mode)most
{
	return atomic_load(&_most);
}

- (mrdp_mode)wanted
{
	return atomic_load(&_wanted);
}

- (mrdp_mode)mode
{
	const mrdp_mode m = MIN(atomic_load(&_most), atomic_load(&_wanted));
	return m == MRDP_GUIDE && !_canGuide ? MRDP_WATCH : m;
}

- (BOOL)controls
{
	return self.mode == MRDP_CONTROL;
}

- (void)setMost:(mrdp_mode)most
{
	[self change:&_most to:most];
}

- (void)letIn:(mrdp_mode)most
{
	@synchronized(MRDPPermission.class)
	{
		atomic_store(&_letIn, true);
		self.most = MIN(most, atomic_load(&g_most));
	}
}

- (BOOL)wasLetIn
{
	return atomic_load(&_letIn);
}

- (void)setWanted:(mrdp_mode)wanted
{
	[self change:&_wanted to:wanted];
}

- (void)change:(_Atomic(uint8_t)*)which to:(mrdp_mode)value
{
	if (!valid(value))
		return;
	[_changing lock];
	if (atomic_exchange(which, value) != value)
	{
		MRDP_INFO("%s: mode %s (asked for %s, may %s)", _who.UTF8String, name_of(self.mode), name_of(self.wanted),
		          name_of(self.most));
		if (_onChange)
			_onChange();
	}
	[_changing unlock];
}

- (void (^)(void))onChange
{
	[_changing lock];
	void (^block)(void) = _onChange;
	[_changing unlock];
	return block;
}

- (void)setOnChange:(void (^)(void))onChange
{
	[_changing lock];
	_onChange = [onChange copy];
	[_changing unlock];
}

- (void)end
{
	@synchronized(MRDPPermission.class)
	{
		[g_all removeObjectIdenticalTo:self];
	}
	self.onChange = nil;
}

@end

mrdp_mode mrdp_modes_most(void)
{
	return atomic_load(&g_most);
}

void mrdp_modes_set_most(mrdp_mode most)
{
	if (!valid(most))
		return;
	NSArray* all;
	@synchronized(MRDPPermission.class)
	{
		atomic_store(&g_most, most);
		all = [g_all copy];
	}
	for (MRDPPermission* p in all)
		p.most = p.wasLetIn ? MIN(most, p.most) : most;
}
