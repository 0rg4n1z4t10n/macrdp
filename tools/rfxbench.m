// rfxbench: what macrdp's RemoteFX encoder sends while the screen moves and
// once it is still, and what a client then shows.
//
// It draws a desktop-like picture (windows of text, coloured icons), then
// plays it to the encoder the way ScreenCaptureKit would: the whole picture,
// a few typed characters, a panel sliding in over 12 frames (like
// Notification Center), and a still screen. Every message is decoded with
// FreeRDP's progressive decoder, as a client would, and compared with the
// picture it should show. It prints the size and encoding time of each kind
// of frame, and fails when:
//  - a large change does not go at standard detail, or is not smaller there;
//  - small changes do not go at full detail;
//  - once the screen is still, the client's picture is not near exact;
//  - the still pass resends more than what went at standard detail.
//
// Usage: rfxbench [WIDTH HEIGHT]

#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#include <freerdp/codec/color.h>
#include <freerdp/codec/planar.h>
#include <freerdp/codec/progressive.h>
#include <freerdp/codec/region.h>

#include "encoder.h"
#include "config.h"
#include "rfx.h"

int mrdp_log_level = 1;

static int W = 1904, H = 964;

// --- Pictures -----------------------------------------------------------------

static void draw_text(CGContextRef ctx, NSString* text, CGFloat x, CGFloat y, CGFloat size,
                      CGColorRef colour)
{
	CTFontRef font = CTFontCreateWithName(CFSTR("Helvetica"), size, NULL);
	NSDictionary* attrs = @{
		(id)kCTFontAttributeName : (__bridge id)font,
		(id)kCTForegroundColorAttributeName : (__bridge id)colour,
	};
	NSAttributedString* s = [[NSAttributedString alloc] initWithString:text attributes:attrs];
	CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)s);
	CGContextSetTextPosition(ctx, x, y);
	CTLineDraw(line, ctx);
	CFRelease(line);
	CFRelease(font);
}

// A desktop: a gradient, a window of text, a dock of icons. typed: how many
// characters of the last line. panelX: where a side panel starts (W for none).
static void draw_desktop(uint8_t* bgra, size_t stride, int typed, int panelX)
{
	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef ctx = CGBitmapContextCreate(bgra, W, H, 8, stride, cs,
	                                         kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
	// Gradient background.
	CGFloat colours[] = { 0.20, 0.35, 0.60, 1, 0.75, 0.45, 0.55, 1 };
	CGGradientRef g = CGGradientCreateWithColorComponents(cs, colours, NULL, 2);
	CGContextDrawLinearGradient(ctx, g, CGPointMake(0, 0), CGPointMake(W, H), 0);
	CGGradientRelease(g);

	// A window of text.
	CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
	CGContextFillRect(ctx, CGRectMake(80, 160, W * 0.55, H - 260));
	CGColorRef black = CGColorCreateSRGB(0.1, 0.1, 0.1, 1);
	CGColorRef blue = CGColorCreateSRGB(0.1, 0.3, 0.8, 1);
	CGColorRef red = CGColorCreateSRGB(0.75, 0.15, 0.1, 1);
	NSString* words =
	    @"The quick brown fox jumps over the lazy dog while macrdp sends tiles 0123456789";
	int row = 0;
	for (CGFloat y = H - 140; y > 200; y -= 30, row++)
		draw_text(ctx, words, 100, y, 22, row % 5 == 0 ? blue : (row % 7 == 0 ? red : black));
	NSString* typedText = [@"Typing a note: hello from the iPhone"
	    substringToIndex:MIN((NSUInteger)typed, 36u)];
	draw_text(ctx, typedText, 100, 180, 22, black);

	// A dock of icons.
	CGContextSetRGBFillColor(ctx, 1, 1, 1, 0.35);
	CGContextFillRect(ctx, CGRectMake(W * 0.2, 8, W * 0.6, 120));
	for (int i = 0; i < 14; i++)
	{
		CGContextSetRGBFillColor(ctx, (i * 37 % 100) / 100.0, (i * 59 % 100) / 100.0,
		                         (i * 83 % 100) / 100.0, 1);
		CGPathRef p = CGPathCreateWithRoundedRect(
		    CGRectMake(W * 0.2 + 20 + i * (W * 0.6 - 40) / 14, 20, 96, 96), 22, 22, NULL);
		CGContextAddPath(ctx, p);
		CGContextFillPath(ctx);
		CGPathRelease(p);
	}

	// A side panel sliding in from the right, with text of its own.
	if (panelX < W)
	{
		CGContextSetRGBFillColor(ctx, 0.93, 0.93, 0.95, 1);
		CGContextFillRect(ctx, CGRectMake(panelX, 0, W - panelX, H));
		for (int i = 0; i < 12; i++)
		{
			CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
			CGContextFillRect(ctx, CGRectMake(panelX + 24, H - 90 - i * 72, 640, 60));
			draw_text(ctx, @"Notification: a meeting starts in 5 minutes", panelX + 40,
			          H - 66 - i * 72, 20, black);
		}
	}
	CGColorRelease(black);
	CGColorRelease(blue);
	CGColorRelease(red);
	CGContextRelease(ctx);
	CGColorSpaceRelease(cs);
}

static CVPixelBufferRef make_frame(int typed, int panelX)
{
	CVPixelBufferRef pb = NULL;
	NSDictionary* attrs = @{ (id)kCVPixelBufferIOSurfacePropertiesKey : @{} };
	if (CVPixelBufferCreate(kCFAllocatorDefault, W, H, kCVPixelFormatType_32BGRA,
	                        (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess)
		return NULL;
	CVPixelBufferLockBaseAddress(pb, 0);
	draw_desktop(CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetBytesPerRow(pb), typed, panelX);
	CVPixelBufferUnlockBaseAddress(pb, 0);
	return pb;
}

// --- Encode and decode ----------------------------------------------------------

static MRDPRemoteFXEncoder* g_enc;
static PROGRESSIVE_CONTEXT* g_dec;
static BITMAP_PLANAR_CONTEXT* g_planarDec;
static uint8_t* g_client; // what the client shows, BGRX
static uint32_t g_frameId;

typedef struct
{
	size_t bytes;
	double ms;
	BOOL fine; // went at full detail
} result_t;

// Encodes one frame (still: the still-screen pass) and decodes it into the
// client's picture.
static result_t run(CVPixelBufferRef pb, BOOL keyframe, BOOL still)
{
	__block MRDPEncodedFrame* out = nil;
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	g_enc.onEncoded = ^(MRDPEncodedFrame* f) {
		out = f;
		dispatch_semaphore_signal(done);
	};
	g_enc.onDropped = ^{
		dispatch_semaphore_signal(done);
	};
	const uint64_t fineBefore = g_enc.fineFrames;
	const uint64_t nsBefore = g_enc.encodeNs;
	const BOOL ok = still ? [g_enc encodeStill:pb captureNs:mrdp_now_ns()]
	                      : [g_enc encode:pb captureNs:mrdp_now_ns() keyframe:keyframe];
	if (!ok)
	{
		printf("rfxbench: the encoder refused a frame\n");
		exit(1);
	}
	dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
	if (!out)
	{
		printf("rfxbench: the encoder dropped a frame\n");
		exit(1);
	}
	size_t bytes = out.annexB.length;
	if (out.annexB.length)
	{
		REGION16 invalid;
		region16_init(&invalid);
		const INT32 rc = progressive_decompress(g_dec, out.annexB.bytes, (UINT32)out.annexB.length,
		                                        g_client, PIXEL_FORMAT_BGRX32, (UINT32)W * 4, 0, 0,
		                                        &invalid, 1, ++g_frameId);
		region16_uninit(&invalid);
		if (rc < 0)
		{
			printf("rfxbench: the progressive decoder failed (%d)\n", rc);
			exit(1);
		}
	}
	// Lossless still pictures: Planar bands, each in its own place.
	const uint16_t* rects = (const uint16_t*)out.planarRects.bytes;
	for (NSUInteger i = 0; i < out.planarBands.count; i++)
	{
		NSData* band = out.planarBands[i];
		const uint16_t* r = rects + 4 * i;
		if (!freerdp_bitmap_decompress_planar(g_planarDec, band.bytes, (UINT32)band.length,
		                                      r[2] - r[0], r[3] - r[1], g_client,
		                                      PIXEL_FORMAT_BGRX32, (UINT32)W * 4, r[0], r[1],
		                                      (UINT32)W, (UINT32)H, FALSE))
		{
			printf("rfxbench: the Planar decoder failed\n");
			exit(1);
		}
		bytes += band.length;
	}
	return (result_t){ bytes, (double)(g_enc.encodeNs - nsBefore) / 1e6,
		               g_enc.fineFrames > fineBefore || out.planarBands.count > 0 };
}

// Mean and largest per-tile mean absolute difference between the client's
// picture and the source, over the colour channels.
static void compare(CVPixelBufferRef pb, double* mean, double* worstTile)
{
	CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
	const uint8_t* src = CVPixelBufferGetBaseAddress(pb);
	const size_t stride = CVPixelBufferGetBytesPerRow(pb);
	double total = 0, worst = 0;
	for (int ty = 0; ty < H; ty += 64)
		for (int tx = 0; tx < W; tx += 64)
		{
			double sum = 0;
			long n = 0;
			for (int y = ty; y < MIN(H, ty + 64); y++)
				for (int x = tx; x < MIN(W, tx + 64); x++)
					for (int c = 0; c < 3; c++, n++)
						sum += abs((int)src[y * stride + x * 4 + c] - (int)g_client[(y * W + x) * 4 + c]);
			total += sum;
			worst = MAX(worst, sum / n);
		}
	CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
	*mean = total / ((double)W * H * 3);
	*worstTile = worst;
}

static int g_failures;

static void check(BOOL ok, const char* what)
{
	printf("rfxbench: %s: %s\n", what, ok ? "yes" : "NO");
	if (!ok)
		g_failures++;
}

int main(int argc, char* argv[])
{
	@autoreleasepool
	{
		if (argc >= 3)
		{
			W = atoi(argv[1]);
			H = atoi(argv[2]);
		}
		printf("rfxbench: %dx%d\n", W, H);
		g_enc = [[MRDPRemoteFXEncoder alloc] initWithWidth:W height:H];
		// The full-detail still picture first; the lossless one is below.
		g_enc.stillPicture = MRDP_STILL_FINE;
		g_dec = progressive_context_new(FALSE);
		g_planarDec = freerdp_bitmap_planar_context_new(0, (UINT32)W, 64);
		g_client = calloc((size_t)W * H, 4);
		if (!g_enc || !g_dec || !g_planarDec || !g_client ||
		    progressive_create_surface_context(g_dec, 1, W, H) < 0)
		{
			printf("rfxbench: cannot set up\n");
			return 1;
		}
		double mean = 0, worst = 0;

		// The first picture, as when a client connects.
		CVPixelBufferRef desk = make_frame(0, W);
		const result_t first = run(desk, YES, NO);
		compare(desk, &mean, &worst);
		printf("rfxbench: whole picture: %zu KB in %.1f ms at %s detail; error %.2f, worst tile "
		       "%.2f\n",
		       first.bytes / 1024, first.ms, first.fine ? "full" : "standard", mean, worst);
		check(!first.fine, "a whole picture goes at standard detail");
		const double firstMean = mean;

		// Still: the same picture at full detail.
		check(g_enc.wantsStillPass, "a still screen then wants a better picture");
		const result_t fine = run(desk, NO, YES);
		compare(desk, &mean, &worst);
		printf("rfxbench: whole picture again: %zu KB in %.1f ms at %s detail; error %.2f, worst "
		       "tile %.2f\n",
		       fine.bytes / 1024, fine.ms, fine.fine ? "full" : "standard", mean, worst);
		check(fine.fine, "the still pass goes at full detail");
		check(first.bytes < fine.bytes, "standard detail is smaller than full detail");
		check(mean < firstMean, "full detail is closer to the screen than standard detail");
		check(mean < 1.5 && worst < 6, "the client's picture is near exact once still");
		check(!g_enc.wantsStillPass, "nothing is left to improve");
		const size_t wholeFine = fine.bytes;

		// Typing: a few characters at a time.
		size_t typingBytes = 0;
		double typingMs = 0;
		BOOL typingFine = YES;
		CVPixelBufferRef last = desk;
		for (int typed = 1; typed <= 12; typed++)
		{
			CVPixelBufferRef pb = make_frame(typed, W);
			const result_t r = run(pb, NO, NO);
			typingBytes += r.bytes;
			typingMs += r.ms;
			typingFine &= r.fine;
			CVPixelBufferRelease(last);
			last = pb;
		}
		printf("rfxbench: typing: %.1f KB in %.2f ms a character\n", typingBytes / 12.0 / 1024,
		       typingMs / 12);
		check(typingFine, "typing goes at full detail");
		check(!g_enc.wantsStillPass, "typing leaves nothing to improve");

		// A panel sliding in.
		size_t slideBytes = 0;
		double slideMs = 0, slideMaxMs = 0;
		BOOL slideStandard = YES;
		const int panelW = MIN(700, W / 2);
		for (int step = 1; step <= 12; step++)
		{
			CVPixelBufferRef pb = make_frame(12, W - panelW * step / 12);
			const result_t r = run(pb, NO, NO);
			slideBytes += r.bytes;
			slideMs += r.ms;
			slideMaxMs = MAX(slideMaxMs, r.ms);
			if (step > 5) // the first steps are small enough for full detail
				slideStandard &= !r.fine;
			CVPixelBufferRelease(last);
			last = pb;
		}
		compare(last, &mean, &worst);
		printf("rfxbench: panel sliding in: %.0f KB and %.1f ms a frame (at most %.1f ms); "
		       "error after it %.2f, worst tile %.2f\n",
		       slideBytes / 12.0 / 1024, slideMs / 12, slideMaxMs, mean, worst);
		check(slideStandard, "the sliding panel goes at standard detail");

		// Still again: only what went at standard detail is sent again.
		check(g_enc.wantsStillPass, "the still screen wants a better picture");
		const result_t upgrade = run(last, NO, YES);
		compare(last, &mean, &worst);
		printf("rfxbench: still pass after the panel: %zu KB in %.1f ms; error %.2f, worst tile "
		       "%.2f\n",
		       upgrade.bytes / 1024, upgrade.ms, mean, worst);
		check(upgrade.fine, "the still pass goes at full detail");
		check(upgrade.bytes < wholeFine * 3 / 4, "the still pass sends only part of the picture");
		check(mean < 1.5 && worst < 6, "the client's picture is near exact once still");
		check(!g_enc.wantsStillPass, "nothing is left to improve");
		CVPixelBufferRelease(last);
		[g_enc invalidate];
		progressive_context_free(g_dec);

		// The same with the exact still picture (the default): once still,
		// the client's picture is the screen's, pixel for pixel.
		g_enc = [[MRDPRemoteFXEncoder alloc] initWithWidth:W height:H];
		g_enc.stillPicture = MRDP_STILL_LOSSLESS;
		g_dec = progressive_context_new(FALSE);
		g_frameId = 0;
		memset(g_client, 0, (size_t)W * H * 4);
		if (!g_enc || !g_dec || progressive_create_surface_context(g_dec, 1, W, H) < 0)
		{
			printf("rfxbench: cannot set up\n");
			return 1;
		}
		desk = make_frame(0, W);
		run(desk, YES, NO);
		check(g_enc.wantsStillPass, "lossless: a still screen wants the exact picture");
		const result_t exact = run(desk, NO, YES);
		compare(desk, &mean, &worst);
		printf("rfxbench: lossless whole picture: %zu KB in %.1f ms; error %.2f, worst tile %.2f\n",
		       exact.bytes / 1024, exact.ms, mean, worst);
		check(mean == 0 && worst == 0, "lossless: the client's picture is exact once still");
		check(!g_enc.wantsStillPass, "lossless: nothing is left to improve");
		last = desk;
		for (int step = 1; step <= 12; step++)
		{
			CVPixelBufferRef pb = make_frame(12, W - panelW * step / 12);
			run(pb, NO, NO);
			CVPixelBufferRelease(last);
			last = pb;
		}
		check(g_enc.wantsStillPass, "lossless: after the panel, the still screen wants the exact picture");
		const result_t exactAgain = run(last, NO, YES);
		compare(last, &mean, &worst);
		printf("rfxbench: lossless still pass after the panel: %zu KB in %.1f ms; error %.2f, "
		       "worst tile %.2f\n",
		       exactAgain.bytes / 1024, exactAgain.ms, mean, worst);
		check(mean == 0 && worst == 0, "lossless: the client's picture is exact after the panel");
		check(exactAgain.bytes < exact.bytes, "lossless: only what changed is sent again");
		check(!g_enc.wantsStillPass, "lossless: nothing is left to improve after the panel");
		CVPixelBufferRelease(last);

		printf("rfxbench: %s\n", g_failures ? "FAILED" : "OK");
		[g_enc invalidate];
		freerdp_bitmap_planar_context_free(g_planarDec);
		progressive_context_free(g_dec);
		free(g_client);
		return g_failures ? 1 : 0;
	}
}
