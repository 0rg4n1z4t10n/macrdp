// Reads one of Apple's libraries straight from the dyld shared cache: the
// strings, Objective-C classes and selectors it carries, filtered by a regular
// expression. System frameworks are not on disk on recent macOS, so tools like
// strings(1) can't read them; loading the library and reading its sections in
// memory can.
//
//   imagescan PATH REGEX [strings|classes|selectors|all]
//
// Read only: it loads the library and prints, nothing else.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <objc/runtime.h>
#include <regex.h>

static void scan_section(const struct mach_header_64 *h, const char *seg, const char *sect,
                         regex_t *re, NSMutableSet *seen, const char *label) {
	unsigned long size = 0;
	const char *p = (const char *)getsectiondata(h, seg, sect, &size);
	if (!p) return;
	const char *end = p + size;
	while (p < end) {
		size_t n = strnlen(p, end - p);
		if (n > 0 && n < 400 && regexec(re, p, 0, NULL, 0) == 0) {
			NSString *s = [NSString stringWithFormat:@"%s %s", label, p];
			if (![seen containsObject:s]) {
				[seen addObject:s];
				printf("%s\n", s.UTF8String);
			}
		}
		p += n + 1;
	}
}

int main(int argc, char **argv) {
	@autoreleasepool {
		if (argc < 3) {
			fprintf(stderr, "usage: imagescan PATH REGEX [strings|classes|selectors|all]\n");
			return 2;
		}
		const char *path = argv[1];
		const char *mode = argc > 3 ? argv[3] : "all";
		regex_t re;
		if (regcomp(&re, argv[2], REG_EXTENDED | REG_NOSUB) != 0) {
			fprintf(stderr, "bad regex\n");
			return 2;
		}
		void *handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
		if (!handle) {
			printf("not loaded: %s\n", dlerror());
			return 1;
		}
		const struct mach_header_64 *hdr = NULL;
		// Frameworks load under their versioned path (.../Versions/A/Name).
		const char *base = strrchr(path, '/');
		base = base ? base + 1 : path;
		char bundle[512];
		snprintf(bundle, sizeof bundle, "/%s.framework/", base);
		const char *imageName = path;
		for (uint32_t i = 0; i < _dyld_image_count(); i++) {
			const char *name = _dyld_get_image_name(i);
			if (!name) continue;
			const char *nb = strrchr(name, '/');
			if (strcmp(name, path) == 0 || (strstr(name, bundle) && nb && strcmp(nb + 1, base) == 0)) {
				hdr = (const struct mach_header_64 *)_dyld_get_image_header(i);
				imageName = name;
				break;
			}
		}
		if (!hdr) {
			printf("loaded, but not found among the images\n");
			return 1;
		}
		NSMutableSet *seen = [NSMutableSet set];
		BOOL all = strcmp(mode, "all") == 0;
		if (all || strcmp(mode, "strings") == 0) {
			scan_section(hdr, "__TEXT", "__cstring", &re, seen, "str");
			scan_section(hdr, "__TEXT", "__oslogstring", &re, seen, "log");
		}
		if (all || strcmp(mode, "selectors") == 0)
			scan_section(hdr, "__TEXT", "__objc_methname", &re, seen, "sel");
		if (all || strcmp(mode, "classes") == 0) {
			unsigned int count = 0;
			const char **names = objc_copyClassNamesForImage(imageName, &count);
			for (unsigned int i = 0; i < count; i++)
				if (regexec(&re, names[i], 0, NULL, 0) == 0) printf("class %s\n", names[i]);
			free(names);
		}
		return 0;
	}
}
