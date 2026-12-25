// macrdp: a viewer's messages by UDP. See viewerlink.h.

#import "viewerlink.h"

#include <pthread.h>
#include <stdatomic.h>

#include "../transport/crypto_openssl.h"
#include "../transport/dglink.h"

enum
{
	MSG_OFFER = 71,
	MSG_NUMBERED = 72,
};

// What waits for what: messages of one stream arrive in order, and none before
// the control messages sent before it.
enum
{
	STREAM_CONTROL = DG_CONTROL,
	STREAM_SCREEN = 1,
	STREAM_POINTER = 2,
	STREAM_SOUND = 3,
	STREAM_CLIPBOARD = 4,
	STREAM_WINDOW = 1u << 31, // and the window's number
};

static dgport* g_port;
static uint16_t g_number;

bool mrdp_viewer_link_listen(const struct sockaddr* address, socklen_t size, uint16_t port)
{
	g_port = dgport_open(address, size);
	g_number = port;
	return g_port != NULL;
}

@implementation MRDPViewerLink
{
	pthread_rwlock_t _lock; // written to only to stop
	dglink* _link;
	dgcrypto* _crypto;
	void (^_received)(NSData*);
	void (^_tcp)(NSData*);
	uint64_t _datagrams, _lost;
}

static bool link_seal(void* c, const uint8_t* nonce, const uint8_t* aad, size_t an, const uint8_t* in, size_t n, uint8_t* out)
{
	return dgcrypto_seal(((__bridge MRDPViewerLink*)c)->_crypto, nonce, aad, an, in, n, out);
}
static bool link_open(void* c, const uint8_t* nonce, const uint8_t* aad, size_t an, const uint8_t* in, size_t n, uint8_t* out)
{
	return dgcrypto_open(((__bridge MRDPViewerLink*)c)->_crypto, nonce, aad, an, in, n, out);
}
static void link_deliver(void* c, uint32_t stream, uint32_t barrier, uint8_t* message, size_t n)
{
	@autoreleasepool
	{
		((__bridge MRDPViewerLink*)c)->_received([NSData dataWithBytesNoCopy:message length:n freeWhenDone:YES]);
	}
}
static void link_tcp(void* c, uint32_t stream, uint32_t number, uint32_t barrier, const uint8_t* p, size_t n)
{
	@autoreleasepool
	{
		NSMutableData* m = message(MSG_NUMBERED);
		put32(m, stream);
		put32(m, number);
		put32(m, barrier);
		[m appendBytes:p length:n];
		((__bridge MRDPViewerLink*)c)->_tcp(finish(m));
	}
}

- (instancetype)initWithReceived:(void (^)(NSData*))received tcp:(void (^)(NSData*))tcp
{
	if (!g_port || !(self = [super init]))
		return nil;
	pthread_rwlock_init(&_lock, NULL);
	_received = [received copy];
	_tcp = [tcp copy];
	uint32_t connection;
	uint8_t keys[2 * DG_KEY_SIZE]; // macrdp's to send, the viewer's to send
	do
		arc4random_buf(&connection, sizeof(connection));
	while (!connection);
	arc4random_buf(keys, sizeof(keys));
	NSMutableData* m = message(MSG_OFFER);
	put16(m, g_number);
	put32(m, connection);
	[m appendBytes:keys length:sizeof(keys)];
	_offer = finish(m);
	_crypto = dgcrypto_new(keys, keys + DG_KEY_SIZE);
	if (!_crypto)
		return nil;
	const dglink_callbacks cb = { (__bridge void*)self, link_seal, link_open, link_deliver, link_tcp };
	_link = dglink_new(g_port, connection, NULL, 0, &cb);
	return self;
}

static bool stream_of(const uint8_t* p, size_t n, uint32_t* stream, bool* bulk)
{
	*bulk = false;
	switch (p[0])
	{
		case 65: // format
		case 66: // picture
			*stream = STREAM_SCREEN;
			return true;
		case 67: // pong
		case 68: // pointer shape
		case 69: // pointer position
			*stream = STREAM_POINTER;
			return true;
		case 99:  // window format
		case 100: // window picture
		case 101: // window mask
		case 106: // window still
			if (n < 5)
				return false;
			*stream = STREAM_WINDOW | (p[1] | (uint32_t)p[2] << 8 | (uint32_t)p[3] << 16 | (uint32_t)p[4] << 24);
			return true;
		case 104: // clipboard changed
			*stream = STREAM_CLIPBOARD;
			*bulk = true;
			return true;
		case 105: // sound
			*stream = STREAM_SOUND;
			return true;
		case 70: // response: by its own number, and it can be large
			return false;
		default:
			*stream = STREAM_CONTROL;
			*bulk = true;
			return true;
	}
}

- (BOOL)send:(NSData*)data
{
	uint32_t stream;
	bool bulk;
	const uint8_t* p = (const uint8_t*)data.bytes + 4;
	const size_t n = data.length - 4;
	if (data.length < 5 || !stream_of(p, n, &stream, &bulk))
		return NO;
	pthread_rwlock_rdlock(&_lock);
	if (_link)
		dglink_send(_link, stream, p, n, bulk);
	pthread_rwlock_unlock(&_lock);
	return YES;
}

- (void)receive:(reader*)r
{
	const uint32_t stream = get32(r), number = get32(r), barrier = get32(r);
	if (r->bad || !r->n)
		return;
	pthread_rwlock_rdlock(&_lock);
	if (_link)
		dglink_receive_tcp(_link, stream, number, barrier, r->p, r->n);
	pthread_rwlock_unlock(&_lock);
}

- (BOOL)stats:(dg_stats*)s
{
	pthread_rwlock_rdlock(&_lock);
	const BOOL ok = _link != NULL;
	if (ok)
		dglink_stats(_link, s);
	pthread_rwlock_unlock(&_lock);
	return ok;
}

- (int)kbps
{
	dg_stats s;
	return [self stats:&s] && s.usable && s.rttMs > 0 ? (int)(s.rateMbps * 1000) : 0;
}

- (NSString*)summary
{
	dg_stats s;
	if (![self stats:&s] || s.datagrams == _datagrams)
		return nil;
	const uint64_t datagrams = s.datagrams - _datagrams, lost = s.lost > _lost ? s.lost - _lost : 0;
	_datagrams = s.datagrams;
	_lost = s.lost;
	return [NSString stringWithFormat:@"UDP%@: %.0f datagrams/s of %u, %.2f%% lost, round trip %.1f ms, %.0f Mbit/s possible",
	                                  s.usable ? @"" : @" (stopped, TCP instead)", datagrams / 5.0, s.datagramSize,
	                                  100.0 * lost / datagrams, s.rttMs, s.rateMbps];
}

- (void)stop
{
	pthread_rwlock_wrlock(&_lock);
	dglink* l = _link;
	_link = NULL;
	pthread_rwlock_unlock(&_lock);
	dglink_free(l);
}

- (void)dealloc
{
	[self stop];
	dgcrypto_free(_crypto);
	pthread_rwlock_destroy(&_lock);
}

@end
