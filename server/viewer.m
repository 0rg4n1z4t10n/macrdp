// macrdp: the server side of the macrdp viewer's own protocol.
//
// One thread per connection runs TLS (OpenSSL, the server's certificate) on a
// non-blocking socket and everything that is sent or read on it. Capture and
// encoding run on a serial queue of their own; encoded pictures are queued
// for the connection's thread. At most a few pictures are on their way to
// the viewer at once: each is acknowledged once the viewer has decoded it, so
// a slow network or decoder makes the server skip pictures rather than queue
// them (the picture shown is always the newest).
//
// Messages: a 32-bit little-endian length, then a type byte and its fields
// (little-endian). See docs/viewer-protocol.md.

#import "viewer.h"

#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

#include <arpa/inet.h>
#include <dns_sd.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <os/lock.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <unistd.h>

#include <openssl/err.h>
#include <openssl/ssl.h>

#import "agent.h"
#import "auth.h"
#import "capture.h"
#import "cursor.h"
#import "encoder.h"
#include "input.h"
#include "log.h"

// 2: requests (agent.h).
#define VIEWER_VERSION 2

enum
{
	// viewer -> server
	MSG_HELLO = 1,
	MSG_PING = 2,
	MSG_ACK = 3,
	MSG_MOVE = 4,
	MSG_BUTTON = 5,
	MSG_SCROLL = 6,
	MSG_KEY = 7,
	MSG_TEXT = 8,
	MSG_KEYFRAME = 9,
	MSG_CODEC = 10,
	MSG_RELEASE_ALL = 11,
	MSG_REQUEST = 12,
	// server -> viewer
	MSG_WELCOME = 64,
	MSG_FORMAT = 65,
	MSG_FRAME = 66,
	MSG_PONG = 67,
	MSG_CURSOR_SHAPE = 68,
	MSG_CURSOR_POS = 69,
	MSG_RESPONSE = 70,
};

enum
{
	HELLO_VIDEO = 1,   // wants the picture (else only the clock, for measuring)
	HELLO_HEVC = 2,    // can decode HEVC
	HELLO_HEVC444 = 4, // can decode HEVC 4:4:4
};

typedef enum
{
	CODEC_AUTO = 0,
	CODEC_HEVC444 = 1,
	CODEC_HEVC = 2,
	CODEC_H264 = 3,
} viewer_codec;

static const char* codec_name(int codec)
{
	switch (codec)
	{
		case CODEC_HEVC444:
			return "HEVC 4:4:4";
		case CODEC_HEVC:
			return "HEVC 4:2:0";
		case CODEC_H264:
			return "H.264 4:2:0";
		default:
			return "auto";
	}
}

static atomic_int g_sessions;

int mrdp_viewer_sessions(void)
{
	return atomic_load(&g_sessions);
}

// ---- Building and reading messages ----

static void put8(NSMutableData* d, uint8_t v)
{
	[d appendBytes:&v length:1];
}
static void put16(NSMutableData* d, uint16_t v)
{
	uint8_t b[2] = { (uint8_t)v, (uint8_t)(v >> 8) };
	[d appendBytes:b length:2];
}
static void put32(NSMutableData* d, uint32_t v)
{
	uint8_t b[4] = { (uint8_t)v, (uint8_t)(v >> 8), (uint8_t)(v >> 16), (uint8_t)(v >> 24) };
	[d appendBytes:b length:4];
}
static void put64(NSMutableData* d, uint64_t v)
{
	put32(d, (uint32_t)v);
	put32(d, (uint32_t)(v >> 32));
}
static void putf(NSMutableData* d, float f)
{
	uint32_t v;
	memcpy(&v, &f, 4);
	put32(d, v);
}
static void putstr(NSMutableData* d, const char* s)
{
	const size_t n = s ? MIN(strlen(s), 65535) : 0;
	put16(d, (uint16_t)n);
	if (n)
		[d appendBytes:s length:n];
}
// A message with room for its length, filled in by finish().
static NSMutableData* message(uint8_t type)
{
	NSMutableData* d = [NSMutableData dataWithCapacity:64];
	put32(d, 0);
	put8(d, type);
	return d;
}
static NSData* finish(NSMutableData* d)
{
	const uint32_t n = (uint32_t)(d.length - 4);
	uint8_t* p = d.mutableBytes;
	p[0] = (uint8_t)n;
	p[1] = (uint8_t)(n >> 8);
	p[2] = (uint8_t)(n >> 16);
	p[3] = (uint8_t)(n >> 24);
	return d;
}

typedef struct
{
	const uint8_t* p;
	size_t n;
	bool bad;
} reader;

static const uint8_t* take(reader* r, size_t n)
{
	if (r->bad || r->n < n)
	{
		r->bad = true;
		return NULL;
	}
	const uint8_t* p = r->p;
	r->p += n;
	r->n -= n;
	return p;
}
static uint8_t get8(reader* r)
{
	const uint8_t* p = take(r, 1);
	return p ? p[0] : 0;
}
static uint16_t get16(reader* r)
{
	const uint8_t* p = take(r, 2);
	return p ? (uint16_t)(p[0] | (p[1] << 8)) : 0;
}
static uint32_t get32(reader* r)
{
	const uint8_t* p = take(r, 4);
	return p ? ((uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) |
	            ((uint32_t)p[3] << 24))
	         : 0;
}
static uint64_t get64(reader* r)
{
	const uint64_t lo = get32(r);
	return lo | ((uint64_t)get32(r) << 32);
}
static float getf(reader* r)
{
	const uint32_t v = get32(r);
	float f;
	memcpy(&f, &v, 4);
	return isfinite(f) ? f : 0;
}
// A string as a new C string (free it), or NULL.
static char* getstr(reader* r)
{
	const uint16_t n = get16(r);
	const uint8_t* p = take(r, n);
	if (!p)
		return NULL;
	char* s = malloc((size_t)n + 1);
	if (!s)
		return NULL;
	memcpy(s, p, n);
	s[n] = '\0';
	return s;
}

// ---- The encoder ----

// One encoded picture, in the form VideoToolbox makes it: NAL units each
// after a 4-byte big-endian length (what a CMSampleBuffer holds), with the
// parameter sets apart.
@interface MRDPViewerPicture : NSObject
@property(nonatomic) NSData* data;
@property(nonatomic) NSArray<NSData*>* parameterSets; // keyframes only
@property(nonatomic) BOOL keyframe;
@property(nonatomic) uint32_t number;
@property(nonatomic) uint64_t captureNs;
@property(nonatomic) uint64_t submitNs;
@property(nonatomic) uint64_t encodedNs;
@property(nonatomic) BOOL refresh;
@end

@implementation MRDPViewerPicture
@end

@interface MRDPViewerEncoder : NSObject
@property(nonatomic, readonly) int codec;
@property(nonatomic, readonly) int width;
@property(nonatomic, readonly) int height;
@property(nonatomic, readonly) BOOL usingHardware;
@property(nonatomic, readonly) BOOL wantsBGRA; // 4:4:4 starts from BGRA
- (instancetype)initWithCodec:(int)codec
                        width:(int)width
                       height:(int)height
                          fps:(int)fps
                  bitrateKbps:(int)kbps;
- (BOOL)encode:(CVPixelBufferRef)frame
       picture:(MRDPViewerPicture*)picture
      keyframe:(BOOL)keyframe
    completion:(void (^)(MRDPViewerPicture* done))completion;
- (void)invalidate;
@end

@implementation MRDPViewerEncoder
{
	VTCompressionSessionRef _session;
	VTPixelTransferSessionRef _transfer;
	CVPixelBufferPoolRef _pool;
	OSType _inputFormat;
}

- (instancetype)initWithCodec:(int)codec
                        width:(int)width
                       height:(int)height
                          fps:(int)fps
                  bitrateKbps:(int)kbps
{
	if (!(self = [super init]))
		return nil;
	_codec = codec;
	_width = width;
	_height = height;
	const CMVideoCodecType type = codec == CODEC_H264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC;
	_inputFormat = codec == CODEC_HEVC444 ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
	                                      : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
	_wantsBGRA = codec == CODEC_HEVC444;

	NSDictionary* spec = @{
		(__bridge NSString*)kVTVideoEncoderSpecification_EnableLowLatencyRateControl : @YES,
		(__bridge NSString*)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES,
	};
	NSDictionary* source = @{
		(__bridge NSString*)kCVPixelBufferPixelFormatTypeKey : @(_inputFormat),
		(__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey : @{},
	};
	OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault, width, height, type,
	                                         (__bridge CFDictionaryRef)spec,
	                                         (__bridge CFDictionaryRef)source, kCFAllocatorDefault,
	                                         NULL, NULL, &_session);
	if (st != noErr)
	{
		MRDP_INFO("viewer: no low-latency hardware %s encoder for %dx%d (%d)", codec_name(codec),
		          width, height, (int)st);
		_session = NULL;
		return nil;
	}

#define SET(key, value) VTSessionSetProperty(_session, key, (__bridge CFTypeRef)(value))
	SET(kVTCompressionPropertyKey_RealTime, @YES);
	SET(kVTCompressionPropertyKey_AllowFrameReordering, @NO);
	SET(kVTCompressionPropertyKey_MaxKeyFrameInterval, @(fps * 600));
	SET(kVTCompressionPropertyKey_ExpectedFrameRate, @(fps));
	SET(kVTCompressionPropertyKey_AverageBitRate, @(kbps * 1000));
	SET(kVTCompressionPropertyKey_DataRateLimits, (@[ @(kbps * 1000 / 8 * 4), @1 ]));
	SET(kVTCompressionPropertyKey_ColorPrimaries,
	    (__bridge NSString*)kCVImageBufferColorPrimaries_ITU_R_709_2);
	SET(kVTCompressionPropertyKey_TransferFunction,
	    (__bridge NSString*)kCVImageBufferTransferFunction_ITU_R_709_2);
	SET(kVTCompressionPropertyKey_YCbCrMatrix,
	    (__bridge NSString*)kCVImageBufferYCbCrMatrix_ITU_R_709_2);
	SET(CFSTR("PrioritizeEncodingSpeedOverQuality"), @YES);
	SET(CFSTR("MaximizePowerEfficiency"), @NO);
	OSStatus profile = noErr;
	if (codec == CODEC_H264)
		profile = SET(kVTCompressionPropertyKey_ProfileLevel,
		              (__bridge NSString*)kVTProfileLevel_H264_High_AutoLevel);
	else if (codec == CODEC_HEVC444)
		profile = SET(kVTCompressionPropertyKey_ProfileLevel, @"HEVC_Main444_AutoLevel");
	else
		profile = SET(kVTCompressionPropertyKey_ProfileLevel,
		              (__bridge NSString*)kVTProfileLevel_HEVC_Main_AutoLevel);
#undef SET
	if (profile != noErr && codec == CODEC_HEVC444)
	{
		MRDP_INFO("viewer: the encoder has no HEVC 4:4:4 profile (%d)", (int)profile);
		[self invalidate];
		return nil;
	}

	CFBooleanRef hw = NULL;
	_usingHardware = YES;
	if (VTSessionCopyProperty(_session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
	                          kCFAllocatorDefault, &hw) == noErr &&
	    hw)
	{
		_usingHardware = CFBooleanGetValue(hw);
		CFRelease(hw);
	}
	VTCompressionSessionPrepareToEncodeFrames(_session);
	return self;
}

- (void)dealloc
{
	[self invalidate];
}

- (void)invalidate
{
	if (_session)
	{
		VTCompressionSessionCompleteFrames(_session, kCMTimeInvalid);
		VTCompressionSessionInvalidate(_session);
		CFRelease(_session);
		_session = NULL;
	}
	if (_transfer)
	{
		VTPixelTransferSessionInvalidate(_transfer);
		CFRelease(_transfer);
		_transfer = NULL;
	}
	if (_pool)
	{
		CVPixelBufferPoolRelease(_pool);
		_pool = NULL;
	}
}

// BGRA to the encoder's YCbCr (4:4:4 here), full range, BT.709.
- (CVPixelBufferRef)convert:(CVPixelBufferRef)bgra CF_RETURNS_RETAINED
{
	if (!_transfer)
	{
		if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &_transfer) != noErr)
		{
			_transfer = NULL;
			return NULL;
		}
		VTSessionSetProperty(_transfer, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
		                     kCVImageBufferYCbCrMatrix_ITU_R_709_2);
		NSDictionary* attrs = @{
			(id)kCVPixelBufferPixelFormatTypeKey : @(_inputFormat),
			(id)kCVPixelBufferWidthKey : @(_width),
			(id)kCVPixelBufferHeightKey : @(_height),
			(id)kCVPixelBufferIOSurfacePropertiesKey : @{},
		};
		if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs,
		                            &_pool) != kCVReturnSuccess)
			_pool = NULL;
	}
	CVPixelBufferRef out = NULL;
	if (!_pool || CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &out) != kCVReturnSuccess)
		return NULL;
	CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
	                      kCVAttachmentMode_ShouldPropagate);
	if (VTPixelTransferSessionTransferImage(_transfer, bgra, out) != noErr)
	{
		CVPixelBufferRelease(out);
		return NULL;
	}
	return out;
}

static NSArray<NSData*>* parameter_sets(CMFormatDescriptionRef fmt, BOOL hevc)
{
	NSMutableArray* sets = [NSMutableArray array];
	size_t count = 0;
	OSStatus st = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, NULL, NULL, &count, NULL)
	                   : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, &count, NULL);
	if (st != noErr)
		return nil;
	for (size_t i = 0; i < count; i++)
	{
		const uint8_t* p = NULL;
		size_t n = 0;
		st = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &p, &n, NULL, NULL)
		          : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &p, &n, NULL, NULL);
		if (st != noErr || !p)
			return nil;
		[sets addObject:[NSData dataWithBytes:p length:n]];
	}
	return sets;
}

- (BOOL)encode:(CVPixelBufferRef)frame
       picture:(MRDPViewerPicture*)picture
      keyframe:(BOOL)keyframe
    completion:(void (^)(MRDPViewerPicture* done))completion
{
	if (!_session)
		return NO;
	CVPixelBufferRef converted = NULL;
	if (CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA)
	{
		converted = [self convert:frame];
		if (!converted)
			return NO;
		frame = converted;
	}
	picture.submitNs = mrdp_now_ns();
	const CMTime pts = CMTimeMake((int64_t)(picture.submitNs / 1000), 1000000);
	NSDictionary* props =
	    keyframe ? @{(__bridge NSString*)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
	const BOOL hevc = _codec != CODEC_H264;
	OSStatus st = VTCompressionSessionEncodeFrameWithOutputHandler(
	    _session, frame, pts, kCMTimeInvalid, (__bridge CFDictionaryRef)props, NULL,
	    ^(OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
		    if (status != noErr || !sample || (flags & kVTEncodeInfo_FrameDropped))
		    {
			    completion(nil);
			    return;
		    }
		    BOOL key = YES;
		    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sample, false);
		    if (atts && CFArrayGetCount(atts) > 0)
		    {
			    CFDictionaryRef a = CFArrayGetValueAtIndex(atts, 0);
			    CFBooleanRef notSync = CFDictionaryGetValue(a, kCMSampleAttachmentKey_NotSync);
			    key = !(notSync && CFBooleanGetValue(notSync));
		    }
		    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
		    const size_t total = block ? CMBlockBufferGetDataLength(block) : 0;
		    NSMutableData* data = [NSMutableData dataWithLength:total];
		    if (!total || CMBlockBufferCopyDataBytes(block, 0, total, data.mutableBytes) != kCMBlockBufferNoErr)
		    {
			    completion(nil);
			    return;
		    }
		    picture.data = data;
		    picture.keyframe = key;
		    if (key)
			    picture.parameterSets = parameter_sets(CMSampleBufferGetFormatDescription(sample), hevc);
		    picture.encodedNs = mrdp_now_ns();
		    completion((key && !picture.parameterSets) ? nil : picture);
	    });
	if (converted)
		CVPixelBufferRelease(converted);
	return st == noErr;
}

@end

// ---- A viewer connection ----

@interface MRDPViewerSession : NSObject
@end

@implementation MRDPViewerSession
{
@public
	int _fd;
	SSL* _ssl;
	int _wake[2];
	mrdp_config _config;
	char _peerName[64];

	os_unfair_lock _outLock;
	NSMutableArray<NSData*>* _out;
	size_t _outBytes;
	NSData* _writing;
	size_t _writeOffset;
	atomic_bool _closing;

	// Encode queue
	dispatch_queue_t _encodeQueue;
	MRDPCapture* _capture;
	MRDPViewerEncoder* _encoder;
	int _codec;
	int _fps;
	int _bitrateKbps;
	int _maxInflight;
	int _outstanding;
	uint32_t _nextNumber;
	BOOL _needKeyframe;
	CVPixelBufferRef _pending;
	uint64_t _pendingNs;
	CVPixelBufferRef _last;
	int _refreshesLeft;
	BOOL _refreshDue; // the screen has been still long enough for a refresh
	uint64_t _refreshGeneration;
	uint64_t _lastAckNs;
	BOOL _sentFormat;

	// Geometry: the picture and the display it shows.
	int _width;
	int _height;
	CGRect _bounds;

	// Connection thread
	mrdp_input* _input;
	MRDPCursor* _cursor;
	uint64_t _shapeSerial;
	uint64_t _positionSerial;
	atomic_bool _cursorChanged;

	// Statistics, for a line in the log every 5 seconds.
	atomic_uint_fast64_t _captured;
	atomic_uint_fast64_t _sent;
	atomic_uint_fast64_t _sentBytes;
	atomic_uint_fast64_t _encodeUs;
	atomic_uint_fast64_t _acked;
	atomic_uint_fast64_t _decodeUs;
	atomic_uint_fast64_t _skipped;
	uint64_t _statsNs;
}

- (void)queue:(NSData*)data
{
	if (atomic_load(&_closing))
		return;
	os_unfair_lock_lock(&_outLock);
	[_out addObject:data];
	_outBytes += data.length;
	os_unfair_lock_unlock(&_outLock);
	[self wake];
}

- (void)wake
{
	const char c = 1;
	(void)write(_wake[1], &c, 1);
}

// Encode queue: start or restart capture and the encoder for _codec.
- (BOOL)startPipeline
{
	[self stopPipeline];
	int codec = _codec;
	MRDPViewerEncoder* encoder = nil;
	int bitrate = _bitrateKbps;
	if (bitrate <= 0)
	{
		// About 0.2 bits a pixel a frame: a LAN can carry it, and text stays sharp.
		const double bits = 0.2 * _width * _height * _fps;
		bitrate = (int)MIN(MAX(8000.0, bits / 1000.0), 200000.0);
	}
	while (!encoder && codec <= CODEC_H264)
	{
		encoder = [[MRDPViewerEncoder alloc] initWithCodec:codec
		                                             width:_width
		                                            height:_height
		                                               fps:_fps
		                                       bitrateKbps:bitrate];
		if (!encoder)
			codec++;
	}
	if (!encoder)
	{
		MRDP_ERR("viewer: no video encoder");
		return NO;
	}
	_codec = codec;
	_encoder = encoder;

	MRDPCapture* capture = [[MRDPCapture alloc] initWithDisplay:_config.display
	                                                   maxWidth:0
	                                                        fps:_fps
	                                                      queue:_encodeQueue];
	if (!capture)
		return NO;
	[capture setOutputWidth:_width height:_height];
	capture.capturesBGRA = encoder.wantsBGRA;
	capture.queueDepth = _config.captureQueue;
	capture.nominalResolution = _config.captureDetail == 1;
	__weak MRDPViewerSession* weak = self;
	capture.onFrame = ^(CVPixelBufferRef frame, uint64_t displayNs) {
		MRDPViewerSession* s = weak;
		if (s)
			[s captured:frame];
	};
	capture.onStopped = ^(NSError* error) {
		MRDP_ERR("viewer: capture stopped: %s", error.localizedDescription.UTF8String ?: "unknown");
	};
	_capture = capture;
	_outstanding = 0;
	_needKeyframe = YES;
	_sentFormat = NO;
	_lastAckNs = mrdp_now_ns();
	if (![capture start])
	{
		_capture = nil;
		return NO;
	}
	MRDP_INFO("viewer %s: streaming %dx%d at up to %d fps, %d kbit/s, %s, %s encoder, %d in flight",
	          _peerName, _width, _height, _fps, bitrate, codec_name(codec),
	          encoder.usingHardware ? "hardware" : "software", _maxInflight);
	return YES;
}

// Encode queue.
- (void)stopPipeline
{
	[_capture stop];
	_capture.onFrame = nil;
	_capture = nil;
	[_encoder invalidate];
	_encoder = nil;
	if (_pending)
		CVPixelBufferRelease(_pending);
	_pending = NULL;
	if (_last)
		CVPixelBufferRelease(_last);
	_last = NULL;
	_refreshGeneration++;
}

// Encode queue.
- (void)captured:(CVPixelBufferRef)frame
{
	atomic_fetch_add(&_captured, 1);
	if (_pending)
	{
		CVPixelBufferRelease(_pending);
		atomic_fetch_add(&_skipped, 1);
	}
	_pending = CVPixelBufferRetain(frame);
	_pendingNs = mrdp_now_ns();
	[self pump];
}

// Encode queue: submit the newest picture if the viewer has room for it.
- (void)pump
{
	if (!_encoder || atomic_load(&_closing))
		return;
	const uint64_t now = mrdp_now_ns();
	// A viewer that stopped acknowledging (a lost connection, an app sent to
	// the background) gets pictures again after a second, starting from a keyframe.
	if (_outstanding >= _maxInflight && now - _lastAckNs > 1000000000ull)
	{
		MRDP_INFO("viewer %s: no acknowledgement for a second, sending again", _peerName);
		_outstanding = 0;
		_needKeyframe = YES;
		_lastAckNs = now;
	}
	if (_outstanding >= _maxInflight)
		return;
	CVPixelBufferRef frame = _pending;
	uint64_t captureNs = _pendingNs;
	BOOL refresh = NO;
	if (frame)
	{
		_pending = NULL;
		if (_last)
			CVPixelBufferRelease(_last);
		_last = frame; // keeps the reference taken in captured:
		_refreshesLeft = 3;
		_refreshDue = NO;
	}
	else if (_last && (_needKeyframe || (_refreshDue && _refreshesLeft > 0)))
	{
		// No new picture: the same one again. The encoder spends the bits
		// on what the moving picture left soft, so a still screen sharpens.
		frame = _last;
		captureNs = now;
		refresh = !_needKeyframe;
		_refreshDue = NO;
		if (refresh)
			_refreshesLeft--;
	}
	else
		return;

	MRDPViewerPicture* picture = [MRDPViewerPicture new];
	picture.number = ++_nextNumber;
	picture.captureNs = captureNs;
	picture.refresh = refresh;
	const BOOL key = _needKeyframe;
	_needKeyframe = NO;
	_outstanding++;
	__weak MRDPViewerSession* weak = self;
	MRDPViewerEncoder* encoder = _encoder;
	const BOOL ok = [encoder encode:frame
	                        picture:picture
	                       keyframe:key
	                     completion:^(MRDPViewerPicture* done) {
		                     MRDPViewerSession* s = weak;
		                     if (s)
			                     [s encoded:done by:encoder];
	                     }];
	if (!ok)
	{
		_outstanding--;
		_needKeyframe = YES;
	}
	if (!refresh || _refreshesLeft > 0)
		[self scheduleRefresh];
}

// Encode queue: a still screen gets its refresh pictures 100 ms after the last change.
- (void)scheduleRefresh
{
	const uint64_t generation = ++_refreshGeneration;
	__weak MRDPViewerSession* weak = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), _encodeQueue, ^{
		MRDPViewerSession* s = weak;
		if (s && s->_refreshGeneration == generation && !s->_pending)
		{
			s->_refreshDue = YES;
			[s pump];
		}
	});
}

// Any thread (VideoToolbox's).
- (void)encoded:(MRDPViewerPicture*)picture by:(MRDPViewerEncoder*)encoder
{
	if (!picture)
	{
		dispatch_async(_encodeQueue, ^{
			if (self->_encoder != encoder)
				return;
			if (self->_outstanding > 0)
				self->_outstanding--;
			self->_needKeyframe = YES;
			[self pump];
		});
		return;
	}
	if (picture.keyframe)
	{
		NSMutableData* f = message(MSG_FORMAT);
		put8(f, (uint8_t)encoder.codec);
		put32(f, (uint32_t)encoder.width);
		put32(f, (uint32_t)encoder.height);
		put8(f, (uint8_t)picture.parameterSets.count);
		for (NSData* ps in picture.parameterSets)
		{
			put16(f, (uint16_t)ps.length);
			[f appendData:ps];
		}
		[self queue:finish(f)];
	}
	NSMutableData* m = message(MSG_FRAME);
	put32(m, picture.number);
	put8(m, (uint8_t)((picture.keyframe ? 1 : 0) | (picture.refresh ? 2 : 0)));
	put64(m, picture.captureNs);
	put32(m, (uint32_t)MIN((picture.encodedNs - picture.submitNs) / 1000, UINT32_MAX));
	put32(m, (uint32_t)MIN((picture.submitNs - MIN(picture.captureNs, picture.submitNs)) / 1000, UINT32_MAX));
	[m appendData:picture.data];
	atomic_fetch_add(&_sent, 1);
	atomic_fetch_add(&_sentBytes, m.length);
	atomic_fetch_add(&_encodeUs, (picture.encodedNs - picture.submitNs) / 1000);
	[self queue:finish(m)];
}

// ---- Connection thread ----

- (BOOL)sendNow:(NSData*)data
{
	// Before the connection goes non-blocking (the welcome).
	return SSL_write(_ssl, data.bytes, (int)data.length) == (int)data.length;
}

- (void)handle:(uint8_t)type reader:(reader*)r
{
	switch (type)
	{
		case MSG_PING:
		{
			const uint64_t t = get64(r);
			NSMutableData* m = message(MSG_PONG);
			put64(m, t);
			put64(m, mrdp_now_ns());
			[self queue:finish(m)];
			break;
		}
		case MSG_ACK:
		{
			const uint32_t number = get32(r);
			const uint32_t decodeUs = get32(r);
			(void)number;
			atomic_fetch_add(&_acked, 1);
			atomic_fetch_add(&_decodeUs, decodeUs);
			dispatch_async(_encodeQueue, ^{
				if (self->_outstanding > 0)
					self->_outstanding--;
				self->_lastAckNs = mrdp_now_ns();
				[self pump];
			});
			break;
		}
		case MSG_MOVE:
		{
			const float x = getf(r), y = getf(r);
			if (!r->bad && _input)
				mrdp_input_move_to(_input, x, y);
			break;
		}
		case MSG_BUTTON:
		{
			const uint8_t button = get8(r), down = get8(r);
			const float x = getf(r), y = getf(r);
			if (!r->bad && _input)
				mrdp_input_button_at(_input, button, down != 0, x, y);
			break;
		}
		case MSG_SCROLL:
		{
			const float dx = getf(r), dy = getf(r);
			const uint8_t phase = get8(r), momentum = get8(r);
			if (!r->bad && _input)
				mrdp_input_scroll_pixels(_input, dx, dy, phase, momentum);
			break;
		}
		case MSG_KEY:
		{
			const uint16_t key = get16(r);
			const uint8_t down = get8(r);
			if (!r->bad && _input)
				mrdp_input_mac_key(_input, key, down != 0);
			break;
		}
		case MSG_TEXT:
		{
			char* text = getstr(r);
			if (text && _input)
			{
				NSString* s = [NSString stringWithUTF8String:text];
				const NSUInteger n = s.length;
				if (n > 0 && n < 4096)
				{
					unichar* u = malloc(n * sizeof(unichar));
					if (u)
					{
						[s getCharacters:u range:NSMakeRange(0, n)];
						mrdp_input_text(_input, u, n);
						free(u);
					}
				}
			}
			free(text);
			break;
		}
		case MSG_KEYFRAME:
		{
			dispatch_async(_encodeQueue, ^{
				self->_needKeyframe = YES;
				[self pump];
			});
			break;
		}
		case MSG_CODEC:
		{
			const uint8_t codec = get8(r);
			if (r->bad || codec < CODEC_HEVC444 || codec > CODEC_H264)
				break;
			dispatch_async(_encodeQueue, ^{
				if (codec == self->_codec)
					return;
				MRDP_INFO("viewer %s: switching to %s", self->_peerName, codec_name(codec));
				self->_codec = codec;
				[self startPipeline];
			});
			break;
		}
		case MSG_RELEASE_ALL:
			if (_input)
				mrdp_input_release_all(_input);
			break;
		case MSG_REQUEST:
			[self request:r];
			break;
		default:
			break;
	}
}

// A request (agent.h): u32 id, str method, u32 length and JSON arguments,
// then bytes. The response: u32 id, u8 ok, str error, u32 length and JSON,
// then bytes.
- (void)request:(reader*)r
{
	const uint32_t rid = get32(r);
	char* name = getstr(r);
	const uint32_t jsonLength = get32(r);
	const uint8_t* json = take(r, jsonLength);
	if (r->bad || !name)
	{
		free(name);
		return;
	}
	NSString* method = [NSString stringWithUTF8String:name] ?: @"";
	free(name);
	id args = jsonLength ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json length:jsonLength]
	                                                       options:0
	                                                         error:NULL]
	                     : @{};
	NSData* payload = [NSData dataWithBytes:r->p length:r->n];
	mrdp_agent_context ctx = {
		.display = _config.display, .bounds = _bounds, .width = (uint32_t)_width, .height = (uint32_t)_height,
		.input = _input
	};
	__weak MRDPViewerSession* weak = self;
	MRDP_DBG("viewer %s: request %u %s", _peerName, rid, method.UTF8String);
	mrdp_agent_request(&ctx, method, args, payload, ^(BOOL ok, NSString* error, NSDictionary* result, NSData* bytes) {
		MRDPViewerSession* s = weak;
		if (!s)
			return;
		NSData* out = result ? [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL] : nil;
		NSMutableData* m = message(MSG_RESPONSE);
		put32(m, rid);
		put8(m, ok ? 1 : 0);
		putstr(m, ok ? "" : (error.UTF8String ?: "failed"));
		put32(m, (uint32_t)out.length);
		if (out)
			[m appendData:out];
		if (bytes)
			[m appendData:bytes];
		[s queue:finish(m)];
	});
}

- (void)sendCursor
{
	if (!_cursor)
		return;
	MRDPCursorShape* shape = [_cursor shapeNewerThan:&_shapeSerial];
	if (shape)
	{
		NSMutableData* m = message(MSG_CURSOR_SHAPE);
		put16(m, (uint16_t)shape.width);
		put16(m, (uint16_t)shape.height);
		put16(m, (uint16_t)shape.xHot);
		put16(m, (uint16_t)shape.yHot);
		[m appendData:shape.pixels];
		[self queue:finish(m)];
	}
	uint32_t x = 0, y = 0;
	if ([_cursor positionNewerThan:&_positionSerial x:&x y:&y])
	{
		NSMutableData* m = message(MSG_CURSOR_POS);
		putf(m, (float)x);
		putf(m, (float)y);
		[self queue:finish(m)];
	}
}

- (void)logStats:(uint64_t)now
{
	const double seconds = (now - _statsNs) / 1e9;
	if (seconds < 5)
		return;
	_statsNs = now;
	const uint64_t sent = atomic_exchange(&_sent, 0), bytes = atomic_exchange(&_sentBytes, 0);
	const uint64_t enc = atomic_exchange(&_encodeUs, 0), acked = atomic_exchange(&_acked, 0);
	const uint64_t dec = atomic_exchange(&_decodeUs, 0), captured = atomic_exchange(&_captured, 0);
	const uint64_t skipped = atomic_exchange(&_skipped, 0);
	if (!sent && !captured)
		return;
	MRDP_INFO("viewer %s: %.1f fps captured, %.1f sent (%llu skipped), %.1f Mbit/s, encode %.1f ms, "
	          "viewer decode %.1f ms",
	          _peerName, captured / seconds, sent / seconds, (unsigned long long)skipped,
	          bytes * 8 / seconds / 1e6, sent ? enc / 1000.0 / sent : 0,
	          acked ? dec / 1000.0 / acked : 0);
}

// Reads and writes until the connection closes. Returns when it does.
- (void)runLoop
{
	NSMutableData* in = [NSMutableData data];
	uint8_t buf[65536];
	BOOL wantWrite = NO;
	_statsNs = mrdp_now_ns();
	for (;;)
	{
		// Write what is queued.
		for (;;)
		{
			if (!_writing)
			{
				os_unfair_lock_lock(&_outLock);
				if (_out.count)
				{
					_writing = _out.firstObject;
					[_out removeObjectAtIndex:0];
					_writeOffset = 0;
				}
				os_unfair_lock_unlock(&_outLock);
				if (!_writing)
					break;
			}
			const int n = SSL_write(_ssl, (const uint8_t*)_writing.bytes + _writeOffset,
			                        (int)(_writing.length - _writeOffset));
			if (n > 0)
			{
				_writeOffset += (size_t)n;
				if (_writeOffset >= _writing.length)
				{
					os_unfair_lock_lock(&_outLock);
					_outBytes -= _writing.length;
					os_unfair_lock_unlock(&_outLock);
					_writing = nil;
				}
				wantWrite = NO;
				continue;
			}
			const int err = SSL_get_error(_ssl, n);
			if (err == SSL_ERROR_WANT_WRITE || err == SSL_ERROR_WANT_READ)
			{
				wantWrite = YES;
				break;
			}
			return; // closed or failed
		}

		// Read what has come.
		for (;;)
		{
			const int n = SSL_read(_ssl, buf, sizeof(buf));
			if (n > 0)
			{
				[in appendBytes:buf length:(size_t)n];
				continue;
			}
			const int err = SSL_get_error(_ssl, n);
			if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE)
				break;
			if (err != SSL_ERROR_ZERO_RETURN)
				MRDP_DBG("viewer %s: read failed (%d)", _peerName, err);
			return;
		}
		size_t used = 0;
		while (in.length - used >= 4)
		{
			const uint8_t* p = (const uint8_t*)in.bytes + used;
			const uint32_t len = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) |
			                     ((uint32_t)p[3] << 24);
			if (len < 1 || len > (16u << 20)) // requests carry files of up to a few MB
				return; // not our protocol
			if (in.length - used < 4 + (size_t)len)
				break;
			reader r = { p + 5, len - 1, false };
			[self handle:p[4] reader:&r];
			used += 4 + (size_t)len;
		}
		if (used)
			[in replaceBytesInRange:NSMakeRange(0, used) withBytes:NULL length:0];

		if (atomic_exchange(&_cursorChanged, false))
			[self sendCursor];
		[self logStats:mrdp_now_ns()];

		os_unfair_lock_lock(&_outLock);
		const BOOL more = _out.count > 0 || _writing != nil;
		os_unfair_lock_unlock(&_outLock);
		if (more && !wantWrite)
			continue;
		struct pollfd fds[2] = {
			{ .fd = _fd, .events = POLLIN | (wantWrite ? POLLOUT : 0) },
			{ .fd = _wake[0], .events = POLLIN },
		};
		const int rc = poll(fds, 2, 1000);
		if (rc < 0 && errno != EINTR)
			return;
		if (fds[1].revents & POLLIN)
		{
			char drain[64];
			while (read(_wake[0], drain, sizeof(drain)) > 0)
			{
			}
		}
		if (fds[0].revents & (POLLHUP | POLLERR | POLLNVAL))
		{
			if (!(fds[0].revents & POLLIN))
				return;
		}
	}
}

static SSL_CTX* g_ctx;

// The connection, from the TLS handshake to the end.
- (void)serve
{
	struct timeval tv = { .tv_sec = 15 };
	setsockopt(_fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
	setsockopt(_fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
	const int one = 1;
	setsockopt(_fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
	setsockopt(_fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
	// Keep the queue in the kernel short: pictures wait in our own queue,
	// where a newer one can still replace them.
	const int lowat = 16384;
	setsockopt(_fd, IPPROTO_TCP, TCP_NOTSENT_LOWAT, &lowat, sizeof(lowat));
	const int tos = 0xb8; // DSCP EF: Wi-Fi sends it in the voice/video queues
	setsockopt(_fd, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));
	setsockopt(_fd, IPPROTO_IPV6, IPV6_TCLASS, &tos, sizeof(tos));

	_ssl = SSL_new(g_ctx);
	if (!_ssl)
		return;
	SSL_set_fd(_ssl, _fd);
	if (SSL_accept(_ssl) != 1)
	{
		MRDP_INFO("viewer %s: TLS handshake failed", _peerName);
		return;
	}

	// The hello: who it is and what it can show.
	uint8_t head[4];
	int got = 0;
	while (got < 4)
	{
		const int n = SSL_read(_ssl, head + got, 4 - got);
		if (n <= 0)
			return;
		got += n;
	}
	const uint32_t len = (uint32_t)head[0] | ((uint32_t)head[1] << 8) | ((uint32_t)head[2] << 16) |
	                     ((uint32_t)head[3] << 24);
	if (len < 1 || len > 8192)
		return;
	NSMutableData* body = [NSMutableData dataWithLength:len];
	got = 0;
	while (got < (int)len)
	{
		const int n = SSL_read(_ssl, (uint8_t*)body.mutableBytes + got, (int)len - got);
		if (n <= 0)
			return;
		got += n;
	}
	reader r = { (const uint8_t*)body.bytes + 1, len - 1, false };
	if (((const uint8_t*)body.bytes)[0] != MSG_HELLO)
		return;
	const uint16_t version = get16(&r);
	const uint16_t flags = get16(&r);
	const uint8_t wantCodec = get8(&r);
	const uint8_t fps = get8(&r);
	const uint16_t inflight = get16(&r);
	const uint32_t boxW = get32(&r), boxH = get32(&r);
	const uint32_t kbps = get32(&r);
	char* user = getstr(&r);
	char* password = getstr(&r);
	const BOOL ok = !r.bad && version >= 1 &&
	                mrdp_authenticate(_config.auth, user ? user : "", "", password ? password : "");
	if (password)
	{
		memset(password, 0, strlen(password));
		free(password);
	}
	MRDP_INFO("viewer %s: user '%s' %s", _peerName, user ? user : "", ok ? "signed in" : "refused");
	free(user);

	// The picture: the Mac's screen scaled down (never up) to fit the
	// viewer's box, in the Mac's own shape.
	int macW = 0, macH = 0;
	mrdp_capture_size(_config.display, 0, &macW, &macH);
	_bounds = CGDisplayBounds(_config.display);
	double scale = 1;
	if (boxW >= 64 && boxH >= 64 && macW > 0 && macH > 0)
		scale = MIN(1.0, MIN((double)boxW / macW, (double)boxH / macH));
	// 4096 wide is the most every HEVC decoder takes at 60 fps.
	if (macW * scale > 4096)
		scale = 4096.0 / macW;
	_width = ((int)(macW * scale)) & ~1;
	_height = ((int)(macH * scale)) & ~1;
	_fps = (fps >= 1 && fps <= 240) ? fps : _config.fps;
	_maxInflight = (inflight >= 1 && inflight <= 16) ? inflight : 2;
	_bitrateKbps = kbps ? (int)kbps : _config.bitrateKbps;
	int codec = wantCodec;
	if (codec < CODEC_HEVC444 || codec > CODEC_H264)
		codec = (flags & HELLO_HEVC444) ? CODEC_HEVC444 : (flags & HELLO_HEVC) ? CODEC_HEVC : CODEC_H264;
	if (codec == CODEC_HEVC444 && !(flags & HELLO_HEVC444))
		codec = CODEC_HEVC;
	if (codec != CODEC_H264 && !(flags & (HELLO_HEVC | HELLO_HEVC444)))
		codec = CODEC_H264;
	_codec = codec;

	char host[256] = "Mac";
	gethostname(host, sizeof(host) - 1);
	NSMutableData* w = message(MSG_WELCOME);
	put16(w, VIEWER_VERSION);
	put8(w, ok ? 1 : 0);
	putstr(w, ok ? "" : "The user name or password is not right.");
	put32(w, (uint32_t)_width);
	put32(w, (uint32_t)_height);
	put8(w, (uint8_t)codec);
	putf(w, (float)_bounds.size.width);
	putf(w, (float)_bounds.size.height);
	putstr(w, host);
	if (![self sendNow:finish(w)] || !ok || _width < 2 || _height < 2)
		return;

	// From here on the socket does not block.
	tv.tv_sec = 0;
	setsockopt(_fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
	setsockopt(_fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
	fcntl(_fd, F_SETFL, fcntl(_fd, F_GETFL) | O_NONBLOCK);

	if (flags & HELLO_VIDEO)
	{
		_input = mrdp_input_new(_bounds, (uint32_t)_width, (uint32_t)_height);
		const int wakeFd = _wake[1];
		atomic_bool* changed = &_cursorChanged;
		_cursor = [[MRDPCursor alloc] initWithDisplayBounds:_bounds
		                                       desktopWidth:(uint32_t)_width
		                                      desktopHeight:(uint32_t)_height
		                                            maxSize:256
		                                           onChange:^{
			                                           atomic_store(changed, true);
			                                           const char c = 1;
			                                           (void)write(wakeFd, &c, 1);
		                                           }];
		atomic_store(&_cursorChanged, true);
		__block BOOL started = NO;
		dispatch_sync(_encodeQueue, ^{
			started = [self startPipeline];
		});
		if (!started)
			MRDP_ERR("viewer %s: could not start capture", _peerName);
	}

	[self runLoop];

	atomic_store(&_closing, true);
	dispatch_sync(_encodeQueue, ^{
		[self stopPipeline];
	});
	[_cursor stop];
	_cursor = nil;
	if (_input)
	{
		mrdp_input_free(_input);
		_input = NULL;
	}
}

- (instancetype)initWithSocket:(int)fd config:(const mrdp_config*)config name:(const char*)name
{
	if (!(self = [super init]))
		return nil;
	_fd = fd;
	_config = *config;
	snprintf(_peerName, sizeof(_peerName), "%s", name);
	_outLock = OS_UNFAIR_LOCK_INIT;
	_out = [NSMutableArray array];
	_encodeQueue = dispatch_queue_create("macrdp.viewer.encode", DISPATCH_QUEUE_SERIAL);
	if (pipe(_wake) != 0)
		return nil;
	fcntl(_wake[0], F_SETFL, O_NONBLOCK);
	fcntl(_wake[1], F_SETFL, O_NONBLOCK);
	return self;
}

- (void)close
{
	if (_ssl)
	{
		SSL_shutdown(_ssl);
		SSL_free(_ssl);
		_ssl = NULL;
	}
	if (_fd >= 0)
		close(_fd);
	_fd = -1;
	close(_wake[0]);
	close(_wake[1]);
}

@end

// ---- Listening ----

typedef struct
{
	int fd;
	const mrdp_config* config;
} listen_args;

typedef struct
{
	int fd;
	const mrdp_config* config;
	char name[64];
} conn_args;

static void* connection_thread(void* arg)
{
	pthread_setname_np("macrdp.viewer");
	conn_args* a = arg;
	@autoreleasepool
	{
		atomic_fetch_add(&g_sessions, 1);
		MRDP_INFO("viewer %s connected", a->name);
		MRDPViewerSession* s = [[MRDPViewerSession alloc] initWithSocket:a->fd
		                                                          config:a->config
		                                                            name:a->name];
		if (s)
		{
			[s serve];
			[s close];
		}
		else
			close(a->fd);
		MRDP_INFO("viewer %s left", a->name);
		atomic_fetch_sub(&g_sessions, 1);
	}
	free(a);
	return NULL;
}

static void* listen_thread(void* arg)
{
	pthread_setname_np("macrdp.viewer.listen");
	listen_args* l = arg;
	for (;;)
	{
		struct sockaddr_storage ss;
		socklen_t sl = sizeof(ss);
		const int fd = accept(l->fd, (struct sockaddr*)&ss, &sl);
		if (fd < 0)
		{
			if (errno == EINTR || errno == ECONNABORTED)
				continue;
			MRDP_ERR("viewer: accept failed: %s", strerror(errno));
			sleep(1);
			continue;
		}
		conn_args* a = calloc(1, sizeof(*a));
		if (!a)
		{
			close(fd);
			continue;
		}
		a->fd = fd;
		a->config = l->config;
		char addr[INET6_ADDRSTRLEN] = "?";
		if (ss.ss_family == AF_INET6)
		{
			const struct sockaddr_in6* s6 = (const struct sockaddr_in6*)&ss;
			if (IN6_IS_ADDR_V4MAPPED(&s6->sin6_addr))
				inet_ntop(AF_INET, &s6->sin6_addr.s6_addr[12], addr, sizeof(addr));
			else
				inet_ntop(AF_INET6, &s6->sin6_addr, addr, sizeof(addr));
		}
		else if (ss.ss_family == AF_INET)
			inet_ntop(AF_INET, &((const struct sockaddr_in*)&ss)->sin_addr, addr, sizeof(addr));
		snprintf(a->name, sizeof(a->name), "%s", addr);
		pthread_t t;
		pthread_attr_t attr;
		pthread_attr_init(&attr);
		pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
		if (pthread_create(&t, &attr, connection_thread, a) != 0)
		{
			close(fd);
			free(a);
		}
		pthread_attr_destroy(&attr);
	}
	return NULL;
}

static void registered(DNSServiceRef ref, DNSServiceFlags flags, DNSServiceErrorType err,
                       const char* name, const char* type, const char* domain, void* context)
{
	if (err != kDNSServiceErr_NoError)
		MRDP_INFO("viewer: Bonjour announcement failed (%d)", (int)err);
	else
		MRDP_INFO("viewer: announced on Bonjour as '%s'", name);
}

bool mrdp_viewer_listen(const mrdp_config* config, const char* address, long port)
{
	if (port <= 0)
		return true;
	SSL_CTX* ctx = SSL_CTX_new(TLS_server_method());
	if (!ctx)
		return false;
	SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
	SSL_CTX_set_mode(ctx, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
	if (SSL_CTX_use_certificate_chain_file(ctx, config->certFile) != 1 ||
	    SSL_CTX_use_PrivateKey_file(ctx, config->keyFile, SSL_FILETYPE_PEM) != 1)
	{
		MRDP_ERR("viewer: cannot load the TLS certificate");
		SSL_CTX_free(ctx);
		return false;
	}
	g_ctx = ctx;

	int fd = socket(AF_INET6, SOCK_STREAM, 0);
	if (fd < 0)
		return false;
	const int one = 1, zero = 0;
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
	setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof(zero));
	struct sockaddr_in6 sa = { .sin6_len = sizeof(sa), .sin6_family = AF_INET6,
		                       .sin6_port = htons((uint16_t)port), .sin6_addr = in6addr_any };
	if (address && *address)
	{
		struct in_addr v4;
		if (inet_pton(AF_INET, address, &v4) == 1)
		{
			// as an IPv4-mapped address
			memset(&sa.sin6_addr, 0, sizeof(sa.sin6_addr));
			sa.sin6_addr.s6_addr[10] = 0xff;
			sa.sin6_addr.s6_addr[11] = 0xff;
			memcpy(&sa.sin6_addr.s6_addr[12], &v4, 4);
		}
		else if (inet_pton(AF_INET6, address, &sa.sin6_addr) != 1)
		{
			close(fd);
			return false;
		}
	}
	if (bind(fd, (struct sockaddr*)&sa, sizeof(sa)) != 0 || listen(fd, 8) != 0)
	{
		MRDP_ERR("viewer: cannot listen on port %ld: %s", port, strerror(errno));
		close(fd);
		return false;
	}
	listen_args* l = calloc(1, sizeof(*l));
	l->fd = fd;
	l->config = config;
	pthread_t t;
	if (pthread_create(&t, NULL, listen_thread, l) != 0)
		return false;

	static DNSServiceRef service;
	if (DNSServiceRegister(&service, 0, 0, NULL, "_macrdp._tcp", NULL, NULL, htons((uint16_t)port), 0,
	                       NULL, registered, NULL) == kDNSServiceErr_NoError)
		DNSServiceSetDispatchQueue(service, dispatch_get_main_queue());
	MRDP_INFO("macrdp viewer listening on port %ld", port);
	return true;
}
