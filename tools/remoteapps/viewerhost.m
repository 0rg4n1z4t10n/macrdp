// viewerhost: macrdp's side of the viewer's protocol alone, without RDP or
// FreeRDP: what tests, or another program, need to serve a Mac's apps.
//
//   viewerhost PORT CERTIFICATE KEY [--set KEY=VALUE]...
//
// With MACRDP_MODES set, each digit on its input is the most that those who
// connect may do from then on (modes.h). The password is MACRDP_PASSWORD. Built by build-viewerhost.sh.

#import <AppKit/AppKit.h>

#include "config.h"
#include "log.h"
#import "modes.h"
#include "settings.h"
#include "vdisplay.h"
#include "viewer.h"

int mrdp_log_level = 2;

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		const int chosen = mrdp_choose_display_mode_main(argc, argv);
		if (chosen >= 0)
			return chosen;
		if (argc < 4)
			return 2;
		static mrdp_config config;
		config.auth = MRDP_AUTH_PASSWORD;
		config.display = CGMainDisplayID();
		config.certFile = argv[2];
		config.keyFile = argv[3];
		mrdp_settings_defaults(&config);
		for (int i = 4; i + 1 < argc; i += 2)
			if (strcmp(argv[i], "--set") || !mrdp_settings_parse(&config, argv[i + 1]))
				return 2;
		mrdp_modes_set_most((mrdp_mode)config.othersMay);
		if (getenv("MACRDP_MODES"))
			[NSThread detachNewThreadWithBlock:^{
				for (int c; (c = getchar()) != EOF;)
					if (c >= '1' && c <= '3')
						mrdp_modes_set_most((mrdp_mode)(c - '0'));
			}];
		setvbuf(stderr, NULL, _IOLBF, 0);
		mrdp_vdisplay_set_mode_helper(NSBundle.mainBundle.executablePath.fileSystemRepresentation);
		if (!mrdp_viewer_listen(&config, NULL, atol(argv[1])))
			return 1;
	}
	NSApplication.sharedApplication.activationPolicy = NSApplicationActivationPolicyAccessory;
	[NSApp run];
	return 0;
}
