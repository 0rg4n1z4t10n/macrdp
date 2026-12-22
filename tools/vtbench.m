// What this Mac's video encoders can do for a remote desktop, and how fast.
//
// Lists the encoders VideoToolbox offers, then encodes the same synthetic
// desktop (a page of text scrolling, then still) with H.264 and HEVC in several
// set-ups: low-latency rate control or plain real time, 4:2:0 or full colour,
// normal or twice the pixels (Retina). For each it reports how long a frame
// takes from handing it to the encoder to getting the compressed frame back,
// and how big the frames are.
//
//   vtbench [--width W --height H] [--frames N] [--only NAME[,NAME...]]
//
// Apple's own fast paths (Screen Sharing's High Performance mode, Sidecar,
// iPhone Mirroring, Device Hub) all send HEVC; RDP clients take H.264 only,
// so this shows what HEVC would buy and what it costs.
#import <CoreMedia/CoreMedia.h>
#import <CoreText/CoreText.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <mach/mach_time.h>

static double now_ms(void) {
	static mach_timebase_info_data_t tb;
	if (!tb.denom) mach_timebase_info(&tb);
	return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

static NSString *fourcc(uint32_t v) {
	char c[5] = {(char)(v >> 24), (char)(v >> 16), (char)(v >> 8), (char)v, 0};
	return [NSString stringWithUTF8String:c];
}

typedef struct {
	const char *name;
	CMVideoCodecType codec;
	OSType pixfmt;
	BOOL lowLatency;
	BOOL fast;  // PrioritizeEncodingSpeedOverQuality, no power saving
	int scale;  // 2 = Retina-sized frames
	const char *what;
} Config;

static const Config kConfigs[] = {
    {"h264-ll", kCMVideoCodecType_H264, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, YES, NO, 1,
     "H.264, low-latency rate control (what macrdp uses)"},
    {"h264-ll-fast", kCMVideoCodecType_H264, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, YES, YES, 1,
     "H.264, low latency, speed over quality"},
    {"h264-rt", kCMVideoCodecType_H264, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, NO, NO, 1,
     "H.264, real time without low-latency rate control"},
    {"hevc-ll", kCMVideoCodecType_HEVC, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, YES, NO, 1,
     "HEVC, low-latency rate control (Apple's paths)"},
    {"hevc-rt", kCMVideoCodecType_HEVC, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, NO, NO, 1,
     "HEVC, real time without low-latency rate control"},
    {"hevc-444", kCMVideoCodecType_HEVC, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, YES, NO, 1,
     "HEVC from full-colour frames (asks for 4:4:4)"},
    {"h264-ll-2x", kCMVideoCodecType_H264, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, YES, NO, 2,
     "H.264, low latency, Retina-sized frames"},
    {"hevc-ll-2x", kCMVideoCodecType_HEVC, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, YES, NO, 2,
     "HEVC, low latency, Retina-sized frames"},
};

static void list_encoders(void) {
	CFArrayRef list = NULL;
	if (VTCopyVideoEncoderList(NULL, &list) != noErr || !list) {
		printf("encoders: none listed\n");
		return;
	}
	printf("== Encoders VideoToolbox lists\n");
	for (NSDictionary *e in (__bridge NSArray *)list) {
		uint32_t codec = [e[(__bridge NSString *)kVTVideoEncoderList_CodecType] unsignedIntValue];
		NSNumber *hw = e[@"IsHardwareAccelerated"];
		NSArray *sel = [e[@"SupportedSelectionProperties"] allKeys];
		printf("  %s  %-40s hw=%s  %s  selection: %s\n", fourcc(codec).UTF8String,
		       [e[(__bridge NSString *)kVTVideoEncoderList_EncoderID] UTF8String], hw.boolValue ? "yes" : "no",
		       [e[(__bridge NSString *)kVTVideoEncoderList_DisplayName] UTF8String],
		       [[sel sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","].UTF8String);
	}
	CFRelease(list);
}

// A desktop-like page: lines of dark text on light grey, coloured words, a sidebar.
static CGImageRef make_page(int w, int h, int scale) {
	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, cs,
	                                         kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
	CGContextSetRGBFillColor(ctx, 0.96, 0.96, 0.97, 1);
	CGContextFillRect(ctx, CGRectMake(0, 0, w, h));
	CGContextSetRGBFillColor(ctx, 0.88, 0.90, 0.94, 1);
	CGContextFillRect(ctx, CGRectMake(0, 0, 220 * scale, h));
	CTFontRef font = CTFontCreateWithName(CFSTR("Menlo"), 12 * scale, NULL);
	NSArray *words = @[ @"remote", @"desktop", @"latency", @"frame", @"encoder", @"capture", @"display",
		                @"pixel", @"macOS", @"window", @"server", @"client", @"HEVC", @"H.264" ];
	unsigned seed = 7;
	for (int y = h - 18 * scale, line = 0; y > 0; y -= 18 * scale, line++) {
		NSMutableString *s = [NSMutableString string];
		while (s.length < (NSUInteger)(w / (8 * scale))) {
			seed = seed * 1103515245 + 12345;
			[s appendFormat:@"%@ ", words[(seed >> 16) % words.count]];
		}
		CGFloat r = (line % 7 == 0) ? 0.1 : 0.15, g = (line % 7 == 0) ? 0.3 : 0.15,
		        b = (line % 7 == 0) ? 0.8 : 0.17;
		CGColorRef color = CGColorCreateSRGB(r, g, b, 1);
		NSDictionary *attrs = @{
			(__bridge NSString *)kCTFontAttributeName : (__bridge id)font,
			(__bridge NSString *)kCTForegroundColorAttributeName : (__bridge id)color
		};
		CFAttributedStringRef as = CFAttributedStringCreate(NULL, (__bridge CFStringRef)s,
		                                                    (__bridge CFDictionaryRef)attrs);
		CTLineRef l = CTLineCreateWithAttributedString(as);
		CGContextSetTextPosition(ctx, 230 * scale, y);
		CTLineDraw(l, ctx);
		CFRelease(l);
		CFRelease(as);
		CGColorRelease(color);
	}
	CFRelease(font);
	CGImageRef img = CGBitmapContextCreateImage(ctx);
	CGContextRelease(ctx);
	CGColorSpaceRelease(cs);
	return img;
}

// Frames of the page scrolled by a few pixels each, converted to the encoder's format.
static NSArray *make_frames(int w, int h, int scale, OSType pixfmt, int count) {
	CGImageRef page = make_page(w, h * 2, scale);
	VTPixelTransferSessionRef xfer = NULL;
	VTPixelTransferSessionCreate(NULL, &xfer);
	VTSessionSetProperty(xfer, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
	                     kCVImageBufferYCbCrMatrix_ITU_R_709_2);
	NSMutableArray *frames = [NSMutableArray array];
	NSDictionary *attrs = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{}};
	for (int i = 0; i < count; i++) {
		CVPixelBufferRef bgra = NULL, out = NULL;
		CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attrs, &bgra);
		if (CVPixelBufferCreate(NULL, w, h, pixfmt, (__bridge CFDictionaryRef)attrs, &out) != kCVReturnSuccess) {
			if (bgra) CVPixelBufferRelease(bgra);
			break;
		}
		CVPixelBufferLockBaseAddress(bgra, 0);
		CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		CGContextRef ctx = CGBitmapContextCreate(
		    CVPixelBufferGetBaseAddress(bgra), w, h, 8, CVPixelBufferGetBytesPerRow(bgra), cs,
		    kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
		int off = (i * 6 * scale) % h;
		CGContextDrawImage(ctx, CGRectMake(0, -h + off, w, h * 2), page);
		// The pointer-sized square that moves every frame.
		CGContextSetRGBFillColor(ctx, 0.9, 0.2, 0.2, 1);
		CGContextFillRect(ctx, CGRectMake((i * 23 * scale) % (w - 40), h / 3, 24 * scale, 24 * scale));
		CGContextRelease(ctx);
		CGColorSpaceRelease(cs);
		CVPixelBufferUnlockBaseAddress(bgra, 0);
		VTPixelTransferSessionTransferImage(xfer, bgra, out);
		CVPixelBufferRelease(bgra);
		[frames addObject:(__bridge_transfer id)out];
	}
	VTPixelTransferSessionInvalidate(xfer);
	CFRelease(xfer);
	CGImageRelease(page);
	return frames;
}

static int chroma_of(CMSampleBufferRef sb) {
	CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
	if (!fd) return -1;
	NSDictionary *atoms = (__bridge NSDictionary *)CMFormatDescriptionGetExtension(
	    fd, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
	NSData *hvcc = atoms[@"hvcC"];
	if (hvcc.length > 16) return ((const uint8_t *)hvcc.bytes)[16] & 3;
	NSData *avcc = atoms[@"avcC"];
	if (avcc.length > 1) {
		uint8_t profile = ((const uint8_t *)avcc.bytes)[1];
		return profile == 244 ? 3 : 1;  // High 4:4:4 Predictive, else 4:2:0
	}
	return -1;
}

static int cmp_double(const void *a, const void *b) {
	double x = *(const double *)a, y = *(const double *)b;
	return x < y ? -1 : x > y;
}

typedef struct {
	double *lat;
	size_t *bytes;
	int n, got;
	int chroma;
	BOOL dropped;
	dispatch_semaphore_t done;
} Run;

static void run_config(const Config *c, int baseW, int baseH, int nframes, BOOL dumpProps) {
	int w = baseW * c->scale, h = baseH * c->scale;
	int unique = c->scale > 1 ? 20 : 40;
	NSArray *frames = make_frames(w, h, c->scale, c->pixfmt, unique);
	if (frames.count == 0) {
		printf("%-13s %4dx%-4d  no frames in pixel format %s\n", c->name, w, h, fourcc(c->pixfmt).UTF8String);
		return;
	}
	NSMutableDictionary *spec = [@{
		(__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES
	} mutableCopy];
	if (c->lowLatency) spec[@"EnableLowLatencyRateControl"] = @YES;
	VTCompressionSessionRef s = NULL;
	OSStatus st = VTCompressionSessionCreate(NULL, w, h, c->codec, (__bridge CFDictionaryRef)spec, NULL, NULL,
	                                         NULL, NULL, &s);
	if (st != noErr) {
		printf("%-13s %4dx%-4d  no session: %d\n", c->name, w, h, (int)st);
		return;
	}
	int fps = 60;
	VTSessionSetProperty(s, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
	VTSessionSetProperty(s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
	VTSessionSetProperty(s, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef) @(fps));
	VTSessionSetProperty(s, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef) @(fps * 600));
	double mbps = (double)w * h * fps * 0.12 / 1e6;  // ~0.12 bits a pixel, a LAN budget
	VTSessionSetProperty(s, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef) @((int)(mbps * 1e6)));
	if (c->codec == kCMVideoCodecType_H264)
		VTSessionSetProperty(s, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel);
	OSStatus profileStatus = noErr;
	if (c->pixfmt == kCVPixelFormatType_444YpCbCr8BiPlanarFullRange)
		profileStatus = VTSessionSetProperty(s, kVTCompressionPropertyKey_ProfileLevel,
		                                     CFSTR("HEVC_Main444_AutoLevel"));
	if (c->fast) {
		VTSessionSetProperty(s, CFSTR("PrioritizeEncodingSpeedOverQuality"), kCFBooleanTrue);
		VTSessionSetProperty(s, CFSTR("MaximizePowerEfficiency"), kCFBooleanFalse);
	}
	VTCompressionSessionPrepareToEncodeFrames(s);

	if (dumpProps) {
		CFDictionaryRef props = NULL;
		if (VTSessionCopySupportedPropertyDictionary(s, &props) == noErr && props) {
			NSArray *keys = [[(__bridge NSDictionary *)props allKeys] sortedArrayUsingSelector:@selector(compare:)];
			printf("  %s supports: %s\n", c->name, [keys componentsJoinedByString:@", "].UTF8String);
			CFRelease(props);
		}
	}

	int total = nframes + fps;  // moving frames, then a still second
	Run run = {calloc(total, sizeof(double)), calloc(total, sizeof(size_t)), total, 0, -1, NO,
	           dispatch_semaphore_create(0)};
	Run *rp = &run;
	double t0 = now_ms();
	for (int i = 0; i < total; i++) {
		double due = t0 + i * 1000.0 / fps;
		double wait = due - now_ms();
		if (wait > 0) usleep((useconds_t)(wait * 1000));
		CVPixelBufferRef pb = (__bridge CVPixelBufferRef)frames[i < nframes ? i % frames.count : 0];
		double start = now_ms();
		int idx = i;
		st = VTCompressionSessionEncodeFrameWithOutputHandler(
		    s, pb, CMTimeMake(i, fps), CMTimeMake(1, fps), NULL, NULL,
		    ^(OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sb) {
			    if (status != noErr || !sb || (flags & kVTEncodeInfo_FrameDropped)) {
				    rp->dropped = YES;
				    rp->lat[idx] = -1;
			    } else {
				    rp->lat[idx] = now_ms() - start;
				    rp->bytes[idx] = CMSampleBufferGetTotalSampleSize(sb);
				    if (rp->chroma < 0) rp->chroma = chroma_of(sb);
			    }
			    if (__atomic_add_fetch(&rp->got, 1, __ATOMIC_SEQ_CST) == rp->n) dispatch_semaphore_signal(rp->done);
		    });
		if (st != noErr) {
			printf("%-13s encode failed: %d\n", c->name, (int)st);
			run.n = i;
			break;
		}
	}
	VTCompressionSessionCompleteFrames(s, kCMTimeInvalid);
	dispatch_semaphore_wait(run.done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));

	// The low-latency encoder doesn't say whether it runs on the hardware.
	CFBooleanRef hwUsed = NULL;
	if (VTSessionCopyProperty(s, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, NULL,
	                          &hwUsed) != noErr)
		hwUsed = NULL;
	const char* hw = !hwUsed ? "?" : hwUsed == kCFBooleanTrue ? "yes" : "no";
	VTCompressionSessionInvalidate(s);
	CFRelease(s);

	int moving = nframes < run.n ? nframes : run.n;
	double *lat = calloc(moving, sizeof(double));
	int m = 0;
	double bytesMoving = 0, bytesStill = 0;
	for (int i = 0; i < moving; i++)
		if (run.lat[i] >= 0) {
			lat[m++] = run.lat[i];
			if (i > 0) bytesMoving += run.bytes[i];
		}
	for (int i = moving; i < run.n; i++) bytesStill += run.bytes[i];
	qsort(lat, m, sizeof(double), cmp_double);
	const char *chroma = run.chroma == 3 ? "4:4:4" : run.chroma == 2 ? "4:2:2" : run.chroma == 1 ? "4:2:0" : "?";
	if (m == 0) {
		printf("%-13s %4dx%-4d  no frames came back\n", c->name, w, h);
	} else {
		printf("%-13s %4dx%-4d  %s  hw=%s  encode ms: median %.1f  p95 %.1f  max %.1f  "
		       "keyframe %zu KB  moving %.0f KB/frame  still %.1f KB/frame  dropped=%s%s  (%s)\n",
		       c->name, w, h, chroma, hw, lat[m / 2], lat[m * 95 / 100],
		       lat[m - 1], run.bytes[0] / 1024, bytesMoving / 1024 / (moving > 1 ? moving - 1 : 1),
		       bytesStill / 1024 / (run.n - moving > 0 ? run.n - moving : 1), run.dropped ? "yes" : "no",
		       profileStatus != noErr ? "  4:4:4 profile refused" : "", c->what);
		printf("RESULT {\"name\":\"%s\",\"w\":%d,\"h\":%d,\"chroma\":\"%s\",\"median_ms\":%.2f,\"p95_ms\":%.2f,"
		       "\"max_ms\":%.2f,\"key_kb\":%zu,\"moving_kb\":%.1f,\"still_kb\":%.2f}\n",
		       c->name, w, h, chroma, lat[m / 2], lat[m * 95 / 100], lat[m - 1], run.bytes[0] / 1024,
		       bytesMoving / 1024 / (moving > 1 ? moving - 1 : 1),
		       bytesStill / 1024 / (run.n - moving > 0 ? run.n - moving : 1));
	}
	if (hwUsed) CFRelease(hwUsed);
	free(lat);
	free(run.lat);
	free(run.bytes);
}

int main(int argc, char **argv) {
	@autoreleasepool {
		setvbuf(stdout, NULL, _IOLBF, 0);
		int w = 1920, h = 1080, nframes = 240;
		NSSet *only = nil;
		BOOL props = NO;
		for (int i = 1; i < argc; i++) {
			if (!strcmp(argv[i], "--width") && i + 1 < argc) w = atoi(argv[++i]);
			else if (!strcmp(argv[i], "--height") && i + 1 < argc) h = atoi(argv[++i]);
			else if (!strcmp(argv[i], "--frames") && i + 1 < argc) nframes = atoi(argv[++i]);
			else if (!strcmp(argv[i], "--only") && i + 1 < argc)
				only = [NSSet setWithArray:[@(argv[++i]) componentsSeparatedByString:@","]];
			else if (!strcmp(argv[i], "--properties")) props = YES;
			else {
				fprintf(stderr, "usage: vtbench [--width W --height H] [--frames N] [--only a,b] [--properties]\n");
				return 2;
			}
		}
		list_encoders();
		printf("== %d moving frames at 60 fps, then one still second\n", nframes);
		for (size_t i = 0; i < sizeof(kConfigs) / sizeof(kConfigs[0]); i++) {
			if (only && ![only containsObject:@(kConfigs[i].name)]) continue;
			@autoreleasepool {
				run_config(&kConfigs[i], w, h, nframes, props);
			}
		}
		return 0;
	}
}
