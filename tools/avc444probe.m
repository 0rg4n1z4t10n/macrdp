// avc444probe: how to put AVC444's two pictures through VideoToolbox.
//
// AVC444 clients (FreeRDP, and Windows) decode the main and the auxiliary
// picture with one H.264 decoder, as one stream: main 1, aux 1, main 2, aux
// 2, ... So both have to come from one encoder session, and what each picture
// may reference matters: an aux picture predicted from the main picture
// before it (or the other way round) costs nearly a keyframe every time.
//
// This encodes synthetic screen content (coloured text: static, scrolling,
// typing) in a few ways and prints the bytes per picture and how each
// picture is marked (nal_ref_idc 0 = nothing references it).
#import <CoreMedia/CoreMedia.h>
#import <CoreText/CoreText.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

#include <freerdp/codec/color.h>
#include <freerdp/primitives.h>

#define W 1280
#define H 720

static CVPixelBufferPoolRef g_pool;

// Draws coloured "code" scrolled by `scroll` pixels, plus `typed` characters
// of black text, into a BGRA buffer.
static void draw(uint8_t* bgra, size_t stride, int scroll, int typed)
{
	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef ctx = CGBitmapContextCreate(bgra, W, H, 8, stride, cs,
	                                         kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
	CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
	CGContextFillRect(ctx, CGRectMake(0, 0, W, H));
	CTFontRef font = CTFontCreateWithName(CFSTR("Menlo"), 13, NULL);
	static const char* words[] = { "static", "int", "return", "if", "for", "while", "struct",
		                           "void", "const", "char", "\"string\"", "42", "// comment" };
	const CGFloat colours[][3] = { { 0.6, 0.1, 0.6 }, { 0.1, 0.3, 0.8 }, { 0.8, 0.2, 0.1 },
		                           { 0.1, 0.5, 0.1 }, { 0.2, 0.2, 0.2 }, { 0.7, 0.4, 0.0 } };
	unsigned seed = 1;
	for (int line = 0; line < 80; line++)
	{
		const CGFloat y = H - 20 - line * 17 + scroll;
		CGFloat x = 10 + (line % 4) * 24;
		for (int w = 0; w < 9; w++)
		{
			seed = seed * 1103515245 + 12345;
			const char* word = words[(seed >> 16) % 13];
			const CGFloat* c = colours[(seed >> 8) % 6];
			CGColorRef colour = CGColorCreateSRGB(c[0], c[1], c[2], 1);
			CFStringRef str = CFStringCreateWithCString(NULL, word, kCFStringEncodingUTF8);
			const void* keys[] = { kCTFontAttributeName, kCTForegroundColorAttributeName };
			const void* vals[] = { font, colour };
			CFDictionaryRef attrs = CFDictionaryCreate(NULL, keys, vals, 2, &kCFTypeDictionaryKeyCallBacks,
			                                           &kCFTypeDictionaryValueCallBacks);
			CFAttributedStringRef as = CFAttributedStringCreate(NULL, str, attrs);
			CTLineRef l = CTLineCreateWithAttributedString(as);
			CGContextSetTextPosition(ctx, x, y);
			CTLineDraw(l, ctx);
			x += CTLineGetTypographicBounds(l, NULL, NULL, NULL) + 8;
			CFRelease(l);
			CFRelease(as);
			CFRelease(attrs);
			CFRelease(str);
			CGColorRelease(colour);
		}
	}
	if (typed > 0)
	{
		char text[256];
		for (int i = 0; i < typed && i < 255; i++)
			text[i] = "the quick brown fox jumps over the lazy dog "[i % 44];
		text[typed < 255 ? typed : 255] = 0;
		CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
		CGContextFillRect(ctx, CGRectMake(0, 30, W, 24));
		CFStringRef str = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
		CGColorRef black = CGColorCreateSRGB(0, 0, 0, 1);
		const void* keys[] = { kCTFontAttributeName, kCTForegroundColorAttributeName };
		const void* vals[] = { font, black };
		CFDictionaryRef attrs = CFDictionaryCreate(NULL, keys, vals, 2, &kCFTypeDictionaryKeyCallBacks,
		                                           &kCFTypeDictionaryValueCallBacks);
		CFAttributedStringRef as = CFAttributedStringCreate(NULL, str, attrs);
		CTLineRef l = CTLineCreateWithAttributedString(as);
		CGContextSetTextPosition(ctx, 10, 36);
		CTLineDraw(l, ctx);
		CFRelease(l);
		CFRelease(as);
		CFRelease(attrs);
		CFRelease(str);
		CGColorRelease(black);
	}
	CFRelease(font);
	CGContextRelease(ctx);
	CGColorSpaceRelease(cs);
}

typedef struct
{
	CVPixelBufferRef main, aux;
} pair_t;

static pair_t make_pair(int scroll, int typed)
{
	static uint8_t* bgra;
	if (!bgra)
		bgra = malloc((size_t)W * H * 4);
	draw(bgra, W * 4, scroll, typed);
	pair_t p = { 0 };
	CVPixelBufferPoolCreatePixelBuffer(NULL, g_pool, &p.main);
	CVPixelBufferPoolCreatePixelBuffer(NULL, g_pool, &p.aux);
	CVPixelBufferLockBaseAddress(p.main, 0);
	CVPixelBufferLockBaseAddress(p.aux, 0);
	BYTE *m[3], *a[3];
	UINT32 ms[3], as[3];
	for (int i = 0; i < 3; i++)
	{
		m[i] = CVPixelBufferGetBaseAddressOfPlane(p.main, i);
		ms[i] = (UINT32)CVPixelBufferGetBytesPerRowOfPlane(p.main, i);
		a[i] = CVPixelBufferGetBaseAddressOfPlane(p.aux, i);
		as[i] = (UINT32)CVPixelBufferGetBytesPerRowOfPlane(p.aux, i);
	}
	const prim_size_t roi = { W, H };
	primitives_get()->RGBToAVC444YUVv2(bgra, PIXEL_FORMAT_BGRA32, W * 4, m, ms, a, as, &roi);
	CVPixelBufferUnlockBaseAddress(p.main, 0);
	CVPixelBufferUnlockBaseAddress(p.aux, 0);
	return p;
}

static BOOL same_picture(CVPixelBufferRef x, CVPixelBufferRef y)
{
	if (!x || !y)
		return NO;
	CVPixelBufferLockBaseAddress(x, kCVPixelBufferLock_ReadOnly);
	CVPixelBufferLockBaseAddress(y, kCVPixelBufferLock_ReadOnly);
	BOOL same = YES;
	for (int i = 0; i < 3 && same; i++)
	{
		const size_t rows = CVPixelBufferGetHeightOfPlane(x, i);
		const size_t bytes = CVPixelBufferGetWidthOfPlane(x, i);
		for (size_t r = 0; r < rows && same; r++)
			same = !memcmp((uint8_t*)CVPixelBufferGetBaseAddressOfPlane(x, i) +
			                   r * CVPixelBufferGetBytesPerRowOfPlane(x, i),
			               (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(y, i) +
			                   r * CVPixelBufferGetBytesPerRowOfPlane(y, i),
			               bytes);
	}
	CVPixelBufferUnlockBaseAddress(x, kCVPixelBufferLock_ReadOnly);
	CVPixelBufferUnlockBaseAddress(y, kCVPixelBufferLock_ReadOnly);
	return same;
}

typedef struct
{
	size_t bytes;
	int refIdc; // of the first slice
	int nalType;
	BOOL dropped;
} out_t;

static VTCompressionSessionRef make_session(NSDictionary* extra)
{
	NSDictionary* spec = @{
		(__bridge NSString*)kVTVideoEncoderSpecification_EnableLowLatencyRateControl : @YES,
	};
	VTCompressionSessionRef s = NULL;
	OSStatus st = VTCompressionSessionCreate(NULL, W, H, kCMVideoCodecType_H264,
	                                         (__bridge CFDictionaryRef)spec, NULL, NULL, NULL, NULL, &s);
	if (st != noErr)
	{
		printf("  session failed: %d\n", (int)st);
		return NULL;
	}
	NSMutableDictionary* props = [@{
		(__bridge NSString*)kVTCompressionPropertyKey_RealTime : @YES,
		(__bridge NSString*)kVTCompressionPropertyKey_AllowFrameReordering : @NO,
		(__bridge NSString*)kVTCompressionPropertyKey_ProfileLevel :
		    (__bridge NSString*)kVTProfileLevel_H264_High_AutoLevel,
		(__bridge NSString*)kVTCompressionPropertyKey_MaxKeyFrameInterval : @(100000),
		(__bridge NSString*)kVTCompressionPropertyKey_ExpectedFrameRate : @120,
		(__bridge NSString*)kVTCompressionPropertyKey_AverageBitRate : @(16000000),
	} mutableCopy];
	[props addEntriesFromDictionary:extra];
	for (NSString* k in props)
	{
		st = VTSessionSetProperty(s, (__bridge CFStringRef)k, (__bridge CFTypeRef)props[k]);
		if (st != noErr)
			printf("  property %s not set (%d)\n", k.UTF8String, (int)st);
	}
	VTCompressionSessionPrepareToEncodeFrames(s);
	return s;
}

static out_t encode(VTCompressionSessionRef s, CVPixelBufferRef pb, int64_t t, BOOL key)
{
	__block out_t o = { 0 };
	o.dropped = YES;
	NSDictionary* opts = key ? @{(__bridge NSString*)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
	VTCompressionSessionEncodeFrameWithOutputHandler(
	    s, pb, CMTimeMake(t, 1000000), kCMTimeInvalid, (__bridge CFDictionaryRef)opts, NULL,
	    ^(OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
		    if (status != noErr || !sample || (flags & kVTEncodeInfo_FrameDropped))
			    return;
		    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
		    const size_t len = CMBlockBufferGetDataLength(block);
		    uint8_t* data = malloc(len);
		    CMBlockBufferCopyDataBytes(block, 0, len, data);
		    o.dropped = NO;
		    o.bytes = len;
		    for (size_t off = 0; off + 5 <= len;)
		    {
			    const uint32_t n = (uint32_t)data[off] << 24 | data[off + 1] << 16 | data[off + 2] << 8 | data[off + 3];
			    const int type = data[off + 4] & 0x1f;
			    if (type == 1 || type == 5)
			    {
				    o.nalType = type;
				    o.refIdc = (data[off + 4] >> 5) & 3;
				    break;
			    }
			    off += 4 + n;
		    }
		    free(data);
	    });
	VTCompressionSessionCompleteFrames(s, kCMTimeInvalid);
	return o;
}

typedef enum
{
	MODE_420,      // main pictures only, one session (the AVC420 cost)
	MODE_PAIRS,    // main, aux, main, aux ... through one session
	MODE_SKIP,     // same, but aux only when it changed
} mode_t2;

static void run(const char* name, mode_t2 mode, NSDictionary* extra, pair_t* frames, int count,
                const int* phaseStart, const char** phaseNames, int phases)
{
	printf("%s:\n", name);
	VTCompressionSessionRef s = make_session(extra);
	if (!s)
		return;
	double mainBytes[8] = { 0 }, auxBytes[8] = { 0 };
	int mainN[8] = { 0 }, auxN[8] = { 0 }, auxDrop = 0, mainDrop = 0;
	char pattern[64] = { 0 };
	int plen = 0;
	int64_t t = 0;
	CVPixelBufferRef lastAux = NULL;
	for (int i = 0; i < count; i++)
	{
		int ph = 0;
		while (ph + 1 < phases && i >= phaseStart[ph + 1])
			ph++;
		out_t m = encode(s, frames[i].main, t += 8333, i == 0);
		if (m.dropped)
			mainDrop++;
		mainBytes[ph] += m.bytes;
		mainN[ph]++;
		if (plen < 60)
			pattern[plen++] = m.dropped ? 'x' : (char)('0' + m.refIdc);
		if (mode == MODE_420)
			continue;
		if (mode == MODE_SKIP && same_picture(lastAux, frames[i].aux))
			continue;
		out_t a = encode(s, frames[i].aux, t += 10, NO);
		lastAux = frames[i].aux;
		if (a.dropped)
			auxDrop++;
		auxBytes[ph] += a.bytes;
		auxN[ph]++;
		if (plen < 60)
			pattern[plen++] = a.dropped ? 'x' : (char)('a' + a.refIdc);
	}
	for (int ph = 0; ph < phases; ph++)
		printf("  %-8s main %6.0f B/picture", phaseNames[ph], mainN[ph] ? mainBytes[ph] / mainN[ph] : 0);
	printf("\n");
	if (mode != MODE_420)
	{
		for (int ph = 0; ph < phases; ph++)
			printf("  %-8s aux  %6.0f B/picture (%d)", phaseNames[ph], auxN[ph] ? auxBytes[ph] / auxN[ph] : 0,
			       auxN[ph]);
		printf("\n");
	}
	printf("  dropped main %d aux %d; nal_ref_idc of the first pictures (digits main, letters aux): %s\n",
	       mainDrop, auxDrop, pattern);
	VTCompressionSessionInvalidate(s);
	CFRelease(s);
}

int main(void)
{
	@autoreleasepool
	{
		NSDictionary* attrs = @{
			(__bridge NSString*)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8PlanarFullRange),
			(__bridge NSString*)kCVPixelBufferWidthKey : @W,
			(__bridge NSString*)kCVPixelBufferHeightKey : @H,
			(__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey : @{},
		};
		CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &g_pool);

		// 20 still frames, 30 scrolling by 3 px, 30 typing one letter each.
		enum { STILL = 20, SCROLL = 30, TYPE = 30, N = STILL + SCROLL + TYPE };
		static pair_t frames[N];
		pair_t still = make_pair(0, 0);
		for (int i = 0; i < STILL; i++)
			frames[i] = still;
		for (int i = 0; i < SCROLL; i++)
			frames[STILL + i] = make_pair(3 * (i + 1), 0);
		for (int i = 0; i < TYPE; i++)
			frames[STILL + SCROLL + i] = make_pair(3 * SCROLL, i + 1);
		const int starts[] = { 0, STILL, STILL + SCROLL };
		const char* names[] = { "still", "scroll", "typing" };

		VTCompressionSessionRef probe = make_session(@{});
		CFDictionaryRef supported = NULL;
		if (probe && VTSessionCopySupportedPropertyDictionary(probe, &supported) == noErr)
		{
			printf("encoder properties about references or layers:");
			for (NSString* k in (__bridge NSDictionary*)supported)
				if ([k rangeOfString:@"Ref"].location != NSNotFound ||
				    [k rangeOfString:@"Layer"].location != NSNotFound ||
				    [k rangeOfString:@"LongTerm"].location != NSNotFound ||
				    [k rangeOfString:@"Temporal"].location != NSNotFound)
					printf(" %s", k.UTF8String);
			printf("\n");
			CFRelease(supported);
		}

		run("AVC420 (main pictures only)", MODE_420, @{}, frames, N, starts, names, 3);
		run("pairs through one session", MODE_PAIRS, @{}, frames, N, starts, names, 3);
		run("pairs, aux only when it changed", MODE_SKIP, @{}, frames, N, starts, names, 3);
		run("pairs, 2 reference pictures", MODE_PAIRS, @{ @"ReferenceBufferCount" : @2 }, frames, N,
		    starts, names, 3);
		run("pairs, every other picture in a base layer", MODE_PAIRS,
		    @{ @"BaseLayerFrameRateFraction" : @0.5 }, frames, N, starts, names, 3);
		run("pairs, base layer, aux only when it changed", MODE_SKIP,
		    @{ @"BaseLayerFrameRateFraction" : @0.5 }, frames, N, starts, names, 3);
	}
	return 0;
}
