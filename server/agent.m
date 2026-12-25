// macrdp: the viewer protocol's requests (see agent.h).

#import "agent.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <fcntl.h>
#include <math.h>
#include <sys/stat.h>
#include <unistd.h>

#include "log.h"
#import "remoteapps.h"

#define FILE_CHUNK_MAX (8u << 20)

static dispatch_queue_t work_queue(void)
{
	static dispatch_queue_t q;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		q = dispatch_queue_create("macrdp.agent", DISPATCH_QUEUE_CONCURRENT);
	});
	return q;
}

// ---- Arguments ----

static double arg_num(NSDictionary* a, NSString* key, double fallback)
{
	id v = a[key];
	return [v isKindOfClass:NSNumber.class] ? [v doubleValue] : fallback;
}

static BOOL arg_bool(NSDictionary* a, NSString* key, BOOL fallback)
{
	id v = a[key];
	return [v isKindOfClass:NSNumber.class] ? [v boolValue] : fallback;
}

static NSString* arg_str(NSDictionary* a, NSString* key)
{
	id v = a[key];
	return [v isKindOfClass:NSString.class] && [v length] ? v : nil;
}

static NSString* arg_path(NSDictionary* a, NSString* key)
{
	NSString* p = arg_str(a, key);
	return p ? p.stringByExpandingTildeInPath : nil;
}

static void fail(MRDPAgentReply reply, NSString* why)
{
	reply(NO, why, nil, nil);
}

static NSString* errno_text(NSString* what, NSString* path)
{
	return [NSString stringWithFormat:@"%@ %@: %s", what, path, strerror(errno)];
}

// ---- Displays ----

static NSArray<NSNumber*>* active_displays(void)
{
	CGDirectDisplayID ids[32];
	uint32_t n = 0;
	if (CGGetActiveDisplayList(32, ids, &n) != kCGErrorSuccess)
		return @[];
	NSMutableArray* out = [NSMutableArray array];
	for (uint32_t i = 0; i < n; i++)
		[out addObject:@(ids[i])];
	return out;
}

// The display a request names (its id), or the session's own.
static CGDirectDisplayID arg_display(const mrdp_agent_context* ctx, NSDictionary* a, BOOL* found)
{
	const double v = arg_num(a, @"display", 0);
	CGDirectDisplayID d = v > 0 ? (CGDirectDisplayID)v : ctx->display;
	*found = [active_displays() containsObject:@(d)];
	return d;
}

static NSDictionary* rect_dict(CGRect r)
{
	return @{ @"x" : @(r.origin.x), @"y" : @(r.origin.y), @"width" : @(r.size.width), @"height" : @(r.size.height) };
}

static NSArray* displays_info(const mrdp_agent_context* ctx)
{
	NSMutableArray* out = [NSMutableArray array];
	for (NSNumber* n in active_displays())
	{
		const CGDirectDisplayID d = n.unsignedIntValue;
		const CGRect b = CGDisplayBounds(d);
		size_t pw = CGDisplayPixelsWide(d), ph = CGDisplayPixelsHigh(d);
		CGDisplayModeRef mode = CGDisplayCopyDisplayMode(d);
		if (mode)
		{
			pw = CGDisplayModeGetPixelWidth(mode);
			ph = CGDisplayModeGetPixelHeight(mode);
			CGDisplayModeRelease(mode);
		}
		[out addObject:@{
			@"id" : @(d),
			@"main" : @(CGDisplayIsMain(d) != 0),
			@"builtIn" : @(CGDisplayIsBuiltin(d) != 0),
			@"streamed" : @(d == ctx->display),
			@"frame" : rect_dict(b),
			@"pixelWidth" : @(pw),
			@"pixelHeight" : @(ph),
			@"scale" : @(b.size.width > 0 ? pw / b.size.width : 1),
		}];
	}
	return out;
}

// ---- Screenshots ----

static NSData* encode_image(CGImageRef image, NSString* format, double quality)
{
	NSMutableData* data = [NSMutableData data];
	const BOOL jpeg = [format isEqualToString:@"jpeg"] || [format isEqualToString:@"jpg"];
	CGImageDestinationRef dest = CGImageDestinationCreateWithData(
	    (__bridge CFMutableDataRef)data, jpeg ? CFSTR("public.jpeg") : CFSTR("public.png"), 1, NULL);
	if (!dest)
		return nil;
	NSDictionary* props = jpeg ? @{ (__bridge NSString*)kCGImageDestinationLossyCompressionQuality : @(quality) } : @{};
	CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)props);
	const bool ok = CGImageDestinationFinalize(dest);
	CFRelease(dest);
	return ok ? data : nil;
}

static void screenshot(const mrdp_agent_context* ctx, NSDictionary* args, MRDPAgentReply reply)
{
	BOOL found = NO;
	const CGDirectDisplayID display = arg_display(ctx, args, &found);
	if (!found)
		return fail(reply, @"No such display.");
	const CGRect bounds = CGDisplayBounds(display);
	// The part of the display, in its own points (top left 0,0).
	CGRect rect = CGRectMake(0, 0, bounds.size.width, bounds.size.height);
	NSDictionary* r = [args[@"rect"] isKindOfClass:NSDictionary.class] ? args[@"rect"] : nil;
	if (r)
	{
		rect = CGRectIntersection(rect, CGRectMake(arg_num(r, @"x", 0), arg_num(r, @"y", 0),
		                                           arg_num(r, @"width", 0), arg_num(r, @"height", 0)));
		if (CGRectIsEmpty(rect) || rect.size.width < 1 || rect.size.height < 1)
			return fail(reply, @"The rectangle is outside the display.");
	}
	size_t pw = CGDisplayPixelsWide(display);
	CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
	if (mode)
	{
		pw = CGDisplayModeGetPixelWidth(mode);
		CGDisplayModeRelease(mode);
	}
	const double scale = bounds.size.width > 0 ? pw / bounds.size.width : 1;
	// The picture's size: given, else the rectangle in the display's pixels.
	double outW = arg_num(args, @"width", 0), outH = arg_num(args, @"height", 0);
	if (outW <= 0 || outH <= 0)
	{
		outW = round(rect.size.width * scale);
		outH = round(rect.size.height * scale);
	}
	outW = fmin(fmax(outW, 1), 16384);
	outH = fmin(fmax(outH, 1), 16384);
	const BOOL cursor = arg_bool(args, @"cursor", YES);
	NSString* format = arg_str(args, @"format") ?: @"png";
	const double quality = fmin(fmax(arg_num(args, @"quality", 0.85), 0.1), 1.0);
	const uint64_t started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

	[SCShareableContent getShareableContentExcludingDesktopWindows:NO
	                                           onScreenWindowsOnly:YES
	                                             completionHandler:^(SCShareableContent* content, NSError* error) {
		SCDisplay* scd = nil;
		for (SCDisplay* d in content.displays)
		{
			if (d.displayID == display)
				scd = d;
		}
		if (!scd)
			return fail(reply, error ? [NSString stringWithFormat:@"The display cannot be captured: %@",
			                                                      error.localizedDescription]
			                         : @"The display cannot be captured.");
		SCContentFilter* filter = [[SCContentFilter alloc] initWithDisplay:scd excludingWindows:@[]];
		SCStreamConfiguration* config = [[SCStreamConfiguration alloc] init];
		config.sourceRect = rect;
		config.width = (size_t)outW;
		config.height = (size_t)outH;
		config.showsCursor = cursor;
		config.scalesToFit = NO;
		config.colorSpaceName = kCGColorSpaceSRGB;
		config.pixelFormat = kCVPixelFormatType_32BGRA;
		config.captureResolution = SCCaptureResolutionBest;
		[SCScreenshotManager
		    captureImageWithFilter:filter
		             configuration:config
		         completionHandler:^(CGImageRef image, NSError* captureError) {
			         if (!image)
				         return fail(reply, [NSString stringWithFormat:@"The screenshot failed: %@",
				                                                       captureError.localizedDescription ?: @"unknown"]);
			         NSData* data = encode_image(image, format, quality);
			         if (!data)
				         return fail(reply, @"The screenshot could not be encoded.");
			         reply(YES, nil,
			               @{
				               @"display" : @(display),
				               @"rect" : rect_dict(rect),
				               @"width" : @(CGImageGetWidth(image)),
				               @"height" : @(CGImageGetHeight(image)),
				               @"format" : [format isEqualToString:@"png"] ? @"png" : @"jpeg",
				               @"ms" : @((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - started) / 1e6),
			               },
			               data);
		         }];
	}];
}

// ---- The clipboard ----

static void clipboard_get(NSDictionary* args, MRDPAgentReply reply)
{
	const BOOL wantImage = arg_bool(args, @"image", NO);
	dispatch_async(dispatch_get_main_queue(), ^{
		NSPasteboard* pb = NSPasteboard.generalPasteboard;
		NSMutableDictionary* out = [NSMutableDictionary dictionary];
		out[@"changeCount"] = @(pb.changeCount);
		out[@"types"] = pb.types ?: @[];
		NSString* text = [pb stringForType:NSPasteboardTypeString];
		if (text)
			out[@"text"] = text;
		NSData* payload = nil;
		NSData* png = [pb dataForType:NSPasteboardTypePNG];
		NSData* tiff = png ? nil : [pb dataForType:NSPasteboardTypeTIFF];
		out[@"hasImage"] = @(png != nil || tiff != nil);
		if (wantImage && (png || tiff))
		{
			if (!png)
			{
				NSBitmapImageRep* rep = [NSBitmapImageRep imageRepWithData:tiff];
				png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
			}
			if (png)
			{
				payload = png;
				out[@"image"] = @"png";
			}
		}
		reply(YES, nil, out, payload);
	});
}

static void clipboard_set(NSDictionary* args, NSData* payload, MRDPAgentReply reply)
{
	NSString* text = [args[@"text"] isKindOfClass:NSString.class] ? args[@"text"] : nil;
	const BOOL image = arg_bool(args, @"image", NO) && payload.length > 0;
	if (!text && !image)
		return fail(reply, @"Give text or an image.");
	dispatch_async(dispatch_get_main_queue(), ^{
		NSPasteboard* pb = NSPasteboard.generalPasteboard;
		[pb clearContents];
		BOOL ok = YES;
		if (text)
			ok = [pb setString:text forType:NSPasteboardTypeString];
		if (image)
		{
			// PNG, and TIFF for the apps that only read that.
			NSBitmapImageRep* rep = [NSBitmapImageRep imageRepWithData:payload];
			if (!rep)
				return fail(reply, @"The image could not be read.");
			NSData* png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
			ok = ok && png && [pb setData:png forType:NSPasteboardTypePNG];
			NSData* tiff = rep.TIFFRepresentation;
			if (tiff)
				[pb setData:tiff forType:NSPasteboardTypeTIFF];
		}
		if (!ok)
			return fail(reply, @"The clipboard could not be set.");
		reply(YES, nil, @{ @"changeCount" : @(pb.changeCount) }, nil);
	});
}

// ---- Files ----

static NSString* file_type(mode_t m)
{
	if (S_ISDIR(m))
		return @"directory";
	if (S_ISREG(m))
		return @"file";
	if (S_ISLNK(m))
		return @"link";
	return @"other";
}

static void file_read(NSDictionary* args, MRDPAgentReply reply)
{
	NSString* path = arg_path(args, @"path");
	if (!path)
		return fail(reply, @"Give a path.");
	const off_t offset = (off_t)fmax(arg_num(args, @"offset", 0), 0);
	const size_t length = (size_t)fmin(fmax(arg_num(args, @"length", 1 << 20), 0), FILE_CHUNK_MAX);
	const int fd = open(path.fileSystemRepresentation, O_RDONLY);
	if (fd < 0)
		return fail(reply, errno_text(@"Cannot open", path));
	struct stat st;
	if (fstat(fd, &st) != 0 || S_ISDIR(st.st_mode))
	{
		close(fd);
		return fail(reply, [NSString stringWithFormat:@"%@ is a folder: list it instead.", path]);
	}
	NSMutableData* data = [NSMutableData dataWithLength:length];
	size_t got = 0;
	while (got < length)
	{
		const ssize_t n = pread(fd, (uint8_t*)data.mutableBytes + got, length - got, offset + (off_t)got);
		if (n < 0 && errno == EINTR)
			continue;
		if (n < 0)
		{
			close(fd);
			return fail(reply, errno_text(@"Cannot read", path));
		}
		if (n == 0)
			break;
		got += (size_t)n;
	}
	close(fd);
	data.length = got;
	reply(YES, nil,
	      @{
		      @"path" : path,
		      @"size" : @(st.st_size),
		      @"offset" : @(offset),
		      @"length" : @(got),
		      @"eof" : @(offset + (off_t)got >= st.st_size),
		      @"mode" : @(st.st_mode & 07777),
		      @"modified" : @(st.st_mtimespec.tv_sec),
	      },
	      data);
}

static void file_write(NSDictionary* args, NSData* payload, MRDPAgentReply reply)
{
	NSString* path = arg_path(args, @"path");
	if (!path)
		return fail(reply, @"Give a path.");
	const off_t offset = (off_t)fmax(arg_num(args, @"offset", 0), 0);
	if (arg_bool(args, @"mkdirs", NO))
	{
		NSError* error = nil;
		if (![NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
		                             withIntermediateDirectories:YES
		                                              attributes:nil
		                                                   error:&error])
			return fail(reply, error.localizedDescription);
	}
	int flags = O_WRONLY | O_CREAT;
	if (arg_bool(args, @"truncate", offset == 0))
		flags |= O_TRUNC;
	const mode_t mode = (mode_t)arg_num(args, @"mode", 0644) & 07777;
	const int fd = open(path.fileSystemRepresentation, flags, mode);
	if (fd < 0)
		return fail(reply, errno_text(@"Cannot write", path));
	size_t done = 0;
	while (done < payload.length)
	{
		const ssize_t n = pwrite(fd, (const uint8_t*)payload.bytes + done, payload.length - done, offset + (off_t)done);
		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
		{
			close(fd);
			return fail(reply, errno_text(@"Cannot write", path));
		}
		done += (size_t)n;
	}
	if (args[@"mode"])
		fchmod(fd, mode);
	struct stat st;
	fstat(fd, &st);
	close(fd);
	reply(YES, nil, @{ @"path" : path, @"size" : @(st.st_size), @"written" : @(done) }, nil);
}

static void file_list(NSDictionary* args, MRDPAgentReply reply)
{
	NSString* path = arg_path(args, @"path") ?: NSHomeDirectory();
	struct stat st;
	if (lstat(path.fileSystemRepresentation, &st) != 0)
		return fail(reply, errno_text(@"Cannot find", path));
	if (!S_ISDIR(st.st_mode))
	{
		reply(YES, nil,
		      @{
			      @"path" : path,
			      @"type" : file_type(st.st_mode),
			      @"size" : @(st.st_size),
			      @"modified" : @(st.st_mtimespec.tv_sec),
		      },
		      nil);
		return;
	}
	NSError* error = nil;
	NSArray<NSString*>* names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:&error];
	if (!names)
		return fail(reply, error.localizedDescription);
	names = [names sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
	const NSUInteger max = (NSUInteger)fmax(arg_num(args, @"max", 2000), 1);
	NSMutableArray* entries = [NSMutableArray array];
	for (NSString* name in names)
	{
		if (entries.count >= max)
			break;
		struct stat es;
		NSString* full = [path stringByAppendingPathComponent:name];
		if (lstat(full.fileSystemRepresentation, &es) != 0)
			continue;
		[entries addObject:@{
			@"name" : name,
			@"type" : file_type(es.st_mode),
			@"size" : @(es.st_size),
			@"modified" : @(es.st_mtimespec.tv_sec),
		}];
	}
	reply(YES, nil,
	      @{ @"path" : path, @"type" : @"directory", @"entries" : entries, @"total" : @(names.count) }, nil);
}

// ---- The screen's state ----

static NSArray* window_list(NSUInteger max)
{
	NSMutableArray* out = [NSMutableArray array];
	CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
	                                             kCGNullWindowID);
	if (!list)
		return out;
	for (NSDictionary* w in (__bridge NSArray*)list)
	{
		if ([w[(__bridge NSString*)kCGWindowLayer] intValue] != 0)
			continue;
		CGRect b = CGRectZero;
		CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString*)kCGWindowBounds], &b);
		if (b.size.width < 2 || b.size.height < 2)
			continue;
		[out addObject:@{
			@"id" : w[(__bridge NSString*)kCGWindowNumber] ?: @0,
			@"app" : w[(__bridge NSString*)kCGWindowOwnerName] ?: @"",
			@"pid" : w[(__bridge NSString*)kCGWindowOwnerPID] ?: @0,
			@"title" : w[(__bridge NSString*)kCGWindowName] ?: @"",
			@"frame" : rect_dict(b),
		}];
		if (out.count >= max)
			break;
	}
	CFRelease(list);
	return out;
}

static void state(mrdp_agent_context ctx, MRDPAgentReply reply)
{
	dispatch_async(dispatch_get_main_queue(), ^{
		NSMutableDictionary* out = [NSMutableDictionary dictionary];
		NSRunningApplication* front = NSWorkspace.sharedWorkspace.frontmostApplication;
		if (front)
			out[@"frontApp"] = @{
				@"name" : front.localizedName ?: @"",
				@"bundleId" : front.bundleIdentifier ?: @"",
				@"pid" : @(front.processIdentifier),
			};
		CGEventRef e = CGEventCreate(NULL);
		if (e)
		{
			const CGPoint p = CGEventGetLocation(e);
			CFRelease(e);
			out[@"pointer"] = @{ @"x" : @(p.x), @"y" : @(p.y) };
		}
		NSDictionary* session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
		out[@"locked"] = @([session[@"CGSSessionScreenIsLocked"] boolValue]);
		out[@"onConsole"] = @([session[(__bridge NSString*)kCGSessionOnConsoleKey] boolValue]);
		out[@"displays"] = displays_info(&ctx);
		out[@"accessibility"] = @(AXIsProcessTrusted() != 0);
		dispatch_async(work_queue(), ^{
			out[@"windows"] = window_list(200);
			reply(YES, nil, out, nil);
		});
	});
}

// ---- Accessibility ----

static pid_t find_app(NSDictionary* args, NSString** error)
{
	const double pid = arg_num(args, @"pid", 0);
	if (pid > 0)
		return (pid_t)pid;
	NSString* app = arg_str(args, @"app");
	__block pid_t found = 0;
	void (^look)(void) = ^{
		if (!app)
		{
			found = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
			return;
		}
		for (NSRunningApplication* r in NSWorkspace.sharedWorkspace.runningApplications)
		{
			if ([r.bundleIdentifier isEqualToString:app] ||
			    [r.localizedName compare:app options:NSCaseInsensitiveSearch] == NSOrderedSame)
			{
				found = r.processIdentifier;
				if (r.activationPolicy == NSApplicationActivationPolicyRegular)
					break;
			}
		}
	};
	if (NSThread.isMainThread)
		look();
	else
		dispatch_sync(dispatch_get_main_queue(), look);
	if (found <= 0)
		*error = app ? [NSString stringWithFormat:@"%@ is not running.", app] : @"No app is in front.";
	return found;
}

static id ax_attr(AXUIElementRef el, CFStringRef name)
{
	CFTypeRef v = NULL;
	if (AXUIElementCopyAttributeValue(el, name, &v) != kAXErrorSuccess || !v)
		return nil;
	return CFBridgingRelease(v);
}

static id ax_json(id v)
{
	if (!v)
		return nil;
	CFTypeID t = CFGetTypeID((__bridge CFTypeRef)v);
	if (t == CFStringGetTypeID())
		return [(NSString*)v length] > 2000 ? [(NSString*)v substringToIndex:2000] : v;
	if (t == CFNumberGetTypeID() || t == CFBooleanGetTypeID())
		return v;
	if (t == CFURLGetTypeID())
		return [(NSURL*)v absoluteString];
	if (t == AXValueGetTypeID())
	{
		AXValueRef av = (__bridge AXValueRef)v;
		CGPoint p;
		CGSize s;
		CFRange r;
		if (AXValueGetValue(av, kAXValueTypeCGPoint, &p))
			return @{ @"x" : @(p.x), @"y" : @(p.y) };
		if (AXValueGetValue(av, kAXValueTypeCGSize, &s))
			return @{ @"width" : @(s.width), @"height" : @(s.height) };
		if (AXValueGetValue(av, kAXValueTypeCFRange, &r))
			return @{ @"location" : @(r.location), @"length" : @(r.length) };
	}
	return nil;
}

static NSDictionary* ax_frame(AXUIElementRef el)
{
	id pos = ax_attr(el, kAXPositionAttribute), size = ax_attr(el, kAXSizeAttribute);
	CGPoint p;
	CGSize s;
	if (!pos || !size || !AXValueGetValue((__bridge AXValueRef)pos, kAXValueTypeCGPoint, &p) ||
	    !AXValueGetValue((__bridge AXValueRef)size, kAXValueTypeCGSize, &s))
		return nil;
	return rect_dict(CGRectMake(p.x, p.y, s.width, s.height));
}

typedef struct
{
	int maxDepth;
	int maxNodes;
	int nodes;
	BOOL truncated;
} ax_walk;

static NSDictionary* ax_node(AXUIElementRef el, NSString* path, int depth, ax_walk* w)
{
	w->nodes++;
	NSMutableDictionary* n = [NSMutableDictionary dictionary];
	n[@"path"] = path;
	static const CFStringRef names[] = { kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
		                                 kAXValueAttribute, kAXDescriptionAttribute, kAXHelpAttribute,
		                                 kAXIdentifierAttribute, kAXPlaceholderValueAttribute };
	static NSString* const keys[] = { @"role", @"subrole", @"title", @"value", @"description",
		                              @"help", @"identifier", @"placeholder" };
	for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++)
	{
		id v = ax_json(ax_attr(el, names[i]));
		if (v && !([v isKindOfClass:NSString.class] && [v length] == 0))
			n[keys[i]] = v;
	}
	NSDictionary* frame = ax_frame(el);
	if (frame)
		n[@"frame"] = frame;
	id enabled = ax_attr(el, kAXEnabledAttribute);
	if (enabled && ![enabled boolValue])
		n[@"enabled"] = @NO;
	id focused = ax_attr(el, kAXFocusedAttribute);
	if (focused && [focused boolValue])
		n[@"focused"] = @YES;
	id selected = ax_attr(el, kAXSelectedAttribute);
	if (selected && [selected boolValue])
		n[@"selected"] = @YES;
	CFArrayRef actions = NULL;
	if (AXUIElementCopyActionNames(el, &actions) == kAXErrorSuccess && actions)
	{
		if (CFArrayGetCount(actions) > 0)
			n[@"actions"] = (__bridge NSArray*)actions;
		CFRelease(actions);
	}
	NSArray* children = ax_attr(el, kAXChildrenAttribute);
	if ([children isKindOfClass:NSArray.class] && children.count)
	{
		if (depth >= w->maxDepth || w->nodes >= w->maxNodes)
		{
			n[@"childCount"] = @(children.count);
			w->truncated = YES;
		}
		else
		{
			NSMutableArray* kids = [NSMutableArray array];
			for (NSUInteger i = 0; i < children.count; i++)
			{
				if (w->nodes >= w->maxNodes)
				{
					w->truncated = YES;
					n[@"childCount"] = @(children.count);
					break;
				}
				[kids addObject:ax_node((__bridge AXUIElementRef)children[i],
				                        [NSString stringWithFormat:@"%@/%lu", path, (unsigned long)i], depth + 1, w)];
			}
			n[@"children"] = kids;
		}
	}
	return n;
}

// The root a request names: the app's focused window ("w"), all its
// windows ("0", "1"... as "a/0"), its menu bar ("m") or the app ("a").
static AXUIElementRef ax_root(AXUIElementRef app, NSString* root)
{
	if ([root isEqualToString:@"a"])
		return (AXUIElementRef)CFRetain(app);
	CFTypeRef v = NULL;
	CFStringRef attr = [root isEqualToString:@"m"] ? kAXMenuBarAttribute : kAXFocusedWindowAttribute;
	if (AXUIElementCopyAttributeValue(app, attr, &v) == kAXErrorSuccess && v)
		return (AXUIElementRef)v;
	if ([root isEqualToString:@"w"])
	{
		// No focused window: the first one.
		NSArray* windows = ax_attr(app, kAXWindowsAttribute);
		if ([windows isKindOfClass:NSArray.class] && windows.count)
			return (AXUIElementRef)CFRetain((__bridge CFTypeRef)windows[0]);
	}
	return NULL;
}

// An element by its path ("w/3/0").
static AXUIElementRef ax_find(AXUIElementRef app, NSString* path)
{
	NSArray<NSString*>* parts = [path componentsSeparatedByString:@"/"];
	AXUIElementRef el = ax_root(app, parts.firstObject ?: @"w");
	for (NSUInteger i = 1; el && i < parts.count; i++)
	{
		NSArray* children = ax_attr(el, kAXChildrenAttribute);
		const NSInteger k = parts[i].integerValue;
		CFRelease(el);
		el = NULL;
		if ([children isKindOfClass:NSArray.class] && k >= 0 && k < (NSInteger)children.count)
			el = (AXUIElementRef)CFRetain((__bridge CFTypeRef)children[(NSUInteger)k]);
	}
	return el;
}

static void ui_tree(NSDictionary* args, MRDPAgentReply reply)
{
	if (!AXIsProcessTrusted())
		return fail(reply, @"macrdp has no Accessibility permission on this Mac.");
	NSString* error = nil;
	const pid_t pid = find_app(args, &error);
	if (pid <= 0)
		return fail(reply, error);
	dispatch_async(work_queue(), ^{
		AXUIElementRef app = AXUIElementCreateApplication(pid);
		AXUIElementSetMessagingTimeout(app, 2.0);
		NSString* rootName = arg_str(args, @"root") ?: @"w";
		AXUIElementRef root = ax_find(app, rootName);
		if (!root)
		{
			CFRelease(app);
			return fail(reply, [rootName isEqualToString:@"w"] ? @"The app has no window." : @"Nothing at that path.");
		}
		ax_walk w = { .maxDepth = (int)fmax(arg_num(args, @"maxDepth", 25), 1),
			          .maxNodes = (int)fmax(arg_num(args, @"maxNodes", 600), 1) };
		NSDictionary* tree = ax_node(root, rootName, 0, &w);
		NSString* title = ax_attr(app, kAXTitleAttribute);
		CFRelease(root);
		CFRelease(app);
		reply(YES, nil,
		      @{
			      @"pid" : @(pid),
			      @"app" : [title isKindOfClass:NSString.class] ? title : @"",
			      @"tree" : tree,
			      @"nodes" : @(w.nodes),
			      @"truncated" : @(w.truncated),
		      },
		      nil);
	});
}

static void ui_action(NSDictionary* args, MRDPAgentReply reply)
{
	if (!AXIsProcessTrusted())
		return fail(reply, @"macrdp has no Accessibility permission on this Mac.");
	NSString* error = nil;
	const pid_t pid = find_app(args, &error);
	if (pid <= 0)
		return fail(reply, error);
	NSString* path = arg_str(args, @"path");
	if (!path)
		return fail(reply, @"Give the element's path, from the tree.");
	dispatch_async(work_queue(), ^{
		AXUIElementRef app = AXUIElementCreateApplication(pid);
		AXUIElementSetMessagingTimeout(app, 2.0);
		AXUIElementRef el = ax_find(app, path);
		CFRelease(app);
		if (!el)
			return fail(reply, @"Nothing at that path now: read the tree again.");
		AXError err = kAXErrorSuccess;
		NSString* did;
		id value = args[@"value"];
		if (value && ![value isKindOfClass:NSNull.class])
		{
			err = AXUIElementSetAttributeValue(el, kAXValueAttribute, (__bridge CFTypeRef)value);
			did = @"set its value";
		}
		else if (arg_bool(args, @"focus", NO))
		{
			err = AXUIElementSetAttributeValue(el, kAXFocusedAttribute, kCFBooleanTrue);
			did = @"focused it";
		}
		else
		{
			NSString* action = arg_str(args, @"action") ?: (__bridge NSString*)kAXPressAction;
			err = AXUIElementPerformAction(el, (__bridge CFStringRef)action);
			did = action;
		}
		CFRelease(el);
		if (err != kAXErrorSuccess)
			return fail(reply, [NSString stringWithFormat:@"The app refused (accessibility error %d).", (int)err]);
		reply(YES, nil, @{ @"done" : did }, nil);
	});
}

// ---- Opening apps, files and links ----

static void open_thing(NSDictionary* args, MRDPAgentReply reply)
{
	NSMutableArray* argv = [NSMutableArray array];
	NSString* app = arg_str(args, @"app");
	NSString* bundle = arg_str(args, @"bundleId");
	NSString* target = arg_str(args, @"url") ?: arg_path(args, @"path");
	if (arg_bool(args, @"background", NO))
		[argv addObject:@"-g"];
	if (arg_bool(args, @"newInstance", NO))
		[argv addObject:@"-n"];
	if (bundle)
		[argv addObjectsFromArray:@[ @"-b", bundle ]];
	else if (app)
		[argv addObjectsFromArray:@[ @"-a", app ]];
	if (target)
		[argv addObject:target];
	if (!app && !bundle && !target)
		return fail(reply, @"Give an app, a bundle id, a URL or a path.");
	dispatch_async(work_queue(), ^{
		NSTask* task = [[NSTask alloc] init];
		task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
		task.arguments = argv;
		NSPipe* err = [NSPipe pipe];
		task.standardError = err;
		task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
		NSError* error = nil;
		if (![task launchAndReturnError:&error])
			return fail(reply, error.localizedDescription);
		NSData* text = [err.fileHandleForReading readDataToEndOfFile];
		[task waitUntilExit];
		if (task.terminationStatus != 0)
		{
			NSString* why = [[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding];
			why = [why stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
			return fail(reply, why.length ? why : @"It could not be opened.");
		}
		reply(YES, nil, @{ @"opened" : argv }, nil);
	});
}

// ---- The pointer on any display (connection thread) ----

static void pointer(const mrdp_agent_context* ctx, NSDictionary* args, MRDPAgentReply reply)
{
	if (!ctx->input)
		return fail(reply, @"This connection takes no picture, so it has no input.");
	BOOL found = NO;
	const CGDirectDisplayID display = arg_display(ctx, args, &found);
	if (!found)
		return fail(reply, @"No such display.");
	const CGRect b = CGDisplayBounds(display);
	const double x = arg_num(args, @"x", 0), y = arg_num(args, @"y", 0);
	NSString* action = arg_str(args, @"action") ?: @"move";
	const int button = (int)arg_num(args, @"button", 0);
	// The input speaks in pixels of the streamed picture: for a moment, let
	// it speak in this display's points.
	mrdp_input_set_geometry(ctx->input, b, (uint32_t)fmax(b.size.width, 1), (uint32_t)fmax(b.size.height, 1));
	if ([action isEqualToString:@"down"] || [action isEqualToString:@"up"])
		mrdp_input_button_at(ctx->input, button, [action isEqualToString:@"down"], x, y);
	else
		mrdp_input_move_to(ctx->input, x, y);
	mrdp_input_set_geometry(ctx->input, ctx->bounds, ctx->width, ctx->height);
	reply(YES, nil,
	      @{ @"display" : @(display), @"x" : @(b.origin.x + fmin(fmax(x, 0), b.size.width - 0.01)),
	         @"y" : @(b.origin.y + fmin(fmax(y, 0), b.size.height - 0.01)) },
	      nil);
}

// ---- Dispatch ----

static NSArray* methods(void)
{
	return [@[
		@"info", @"displays", @"screenshot", @"clipboard.get", @"clipboard.set", @"file.read", @"file.write",
		@"file.list", @"state", @"ui.tree", @"ui.action", @"open", @"pointer"
	] arrayByAddingObjectsFromArray:mrdp_remoteapps_methods()];
}

BOOL mrdp_agent_only_looks(NSString* method)
{
	return [@[ @"info", @"displays", @"screenshot", @"state", @"ui.tree", @"apps.list", @"apps.icon", @"menu" ]
	    containsObject:method];
}

void mrdp_agent_request(const mrdp_agent_context* ctx, NSString* method, NSDictionary* args, NSData* payload,
                        MRDPAgentReply reply)
{
	if (![args isKindOfClass:NSDictionary.class])
		args = @{};
	payload = payload ?: [NSData data];
	const mrdp_agent_context copy = *ctx;
	if ([method isEqualToString:@"pointer"])
		return pointer(ctx, args, reply);
	if ([method isEqualToString:@"info"])
	{
		char host[256] = "Mac";
		gethostname(host, sizeof(host) - 1);
		NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
		reply(YES, nil,
		      @{
			      @"methods" : methods(),
			      @"host" : @(host),
			      @"user" : NSUserName(),
			      @"home" : NSHomeDirectory(),
			      @"macOS" : [NSString stringWithFormat:@"%ld.%ld.%ld", (long)v.majorVersion, (long)v.minorVersion,
			                                            (long)v.patchVersion],
			      @"displays" : displays_info(&copy),
			      @"accessibility" : @(AXIsProcessTrusted() != 0),
		      },
		      nil);
		return;
	}
	if ([method isEqualToString:@"displays"])
		return reply(YES, nil, @{ @"displays" : displays_info(&copy) }, nil);
	if ([method isEqualToString:@"screenshot"])
		return screenshot(&copy, args, reply);
	if ([method isEqualToString:@"clipboard.get"])
		return clipboard_get(args, reply);
	if ([method isEqualToString:@"clipboard.set"])
		return clipboard_set(args, payload, reply);
	if ([method isEqualToString:@"state"])
		return state(copy, reply);
	if ([method isEqualToString:@"ui.tree"] || [method isEqualToString:@"ui.action"] ||
	    [method isEqualToString:@"open"])
	{
		// find_app waits for the main queue: not on the connection's thread.
		dispatch_async(work_queue(), ^{
			if ([method isEqualToString:@"ui.tree"])
				ui_tree(args, reply);
			else if ([method isEqualToString:@"ui.action"])
				ui_action(args, reply);
			else
				open_thing(args, reply);
		});
		return;
	}
	if ([method hasPrefix:@"file."])
	{
		dispatch_async(work_queue(), ^{
			if ([method isEqualToString:@"file.read"])
				file_read(args, reply);
			else if ([method isEqualToString:@"file.write"])
				file_write(args, payload, reply);
			else if ([method isEqualToString:@"file.list"])
				file_list(args, reply);
			else
				fail(reply, [NSString stringWithFormat:@"macrdp does not know %@.", method]);
		});
		return;
	}
	if (mrdp_remoteapps_request(method, args, reply))
		return;
	fail(reply, [NSString stringWithFormat:@"macrdp does not know %@.", method]);
}
