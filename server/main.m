// macrdp: RDP server for macOS.

#include <mach-o/dyld.h>
#import <Foundation/Foundation.h>

#include <getopt.h>
#include <pthread.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include <fcntl.h>
#include <winpr/ntlm.h>
#include <freerdp/freerdp.h>
#include <freerdp/listener.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/wtsvc.h>
#include <winpr/ssl.h>
#include <winpr/winsock.h>
#include <winpr/wtsapi.h>

#import "app.h"
#import "ask.h"
#import "capture.h"
#include "config.h"
#include "input.h"
#include "log.h"
#import "modes.h"
#include "peer.h"
#include "settings.h"
#import "vdisplay.h"
#include "viewer.h"
#import <AppKit/AppKit.h>
#import "latencyclock.h"

extern char** environ;

int mrdp_log_level = 1;

static mrdp_config g_config;

static void usage(const char* app)
{
	fprintf(stderr,
	        "Usage: %s [options]\n"
	        "  --port N          TCP port to listen on (default 3389)\n"
	        "  --bind ADDR       address to listen on (default all)\n"
	        "  --cert FILE       TLS certificate (PEM); generated if not given\n"
	        "  --key FILE        TLS private key (PEM)\n"
	        "  --auth MODE       system (default): the macOS password of this user\n"
	        "                    password: the MACRDP_PASSWORD environment variable\n"
	        "                    none: no password (testing only)\n"
	        "  --ask             let macrdp Viewer ask the person at this Mac to accept it,\n"
	        "                    instead of a password (as in the app's menu)\n"
	        "  --nla             require Network Level Authentication: the password is checked\n"
	        "                    before the session starts (needs --auth password for now)\n"
	        "  --display ID      display to share (default: main display)\n"
	        "  --fps N           frames per second (default 60)\n"
	        "  --max-width N     scale wider screens down to this width (default: native)\n"
	        "  --bitrate KBPS    video bit rate (default: from the resolution)\n"
	        "  --inflight N      frames sent ahead of the client's acknowledgement (default 2;\n"
	        "                    0: don't wait for acknowledgements)\n"
	        "  --no-clipboard    do not share the clipboard with the client\n"
	        "  --no-audio        do not play the Mac's sound on the client\n"
	        "  --avc444          full colour detail (sharper coloured text) for clients\n"
	        "                    that support AVC444; the same as --set codec=h264-444\n"
	        "  --set KEY=VALUE   a picture quality or speed setting (listed below); the\n"
	        "                    app's menu has the same ones\n"
	        "  --virtual-display give the client a screen of its window's size, following\n"
	        "                    its resizes; the Mac's screens mirror it while connected\n"
	        "  --stats FILE      append per-frame timings (frame, encode, send, ack in ms)\n"
	        "  --dump-frame FILE write the last picture captured (RemoteFX only) as a BMP\n"
	        "                    when a session ends, to compare with what the client shows\n"
	        "  --viewer-port N   port for the macrdp viewer app (default %d; 0: off)\n"
	        "  --latency-clock   show the latency clock (as in the app's menu)\n"
	        "  --verbose         debug logging\n",
	        app, MRDP_VIEWER_PORT);
	mrdp_settings_usage();
}

static int run(const char* path, char* const argv[])
{
	pid_t pid = 0;
	if (posix_spawn(&pid, path, NULL, NULL, argv, environ) != 0)
		return -1;
	int status = 0;
	if (waitpid(pid, &status, 0) < 0)
		return -1;
	return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

// Makes a self-signed certificate in ~/Library/Application Support/macrdp the
// first time, and reuses it afterwards so clients can remember it.
static NSString* state_dir(void)
{
	NSString* dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/macrdp"];
	if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
	                               withIntermediateDirectories:YES
	                                                attributes:@{ NSFilePosixPermissions : @0700 }
	                                                     error:nil])
		return nil;
	return dir;
}

// Writes the list NLA checks sign-ins against (WinPR's SAM format,
// "user:domain:LM hash:NT hash:::"): this Mac user's short and full names,
// with the NT hash of the password. Only this user can read it.
static BOOL write_sam_file(const char* password, const char** path)
{
	NSString* dir = state_dir();
	if (!dir || !password || !*password)
		return NO;
	BYTE hash[16] = { 0 };
	if (!NTOWFv1A((LPSTR)password, (UINT32)strlen(password), hash))
		return NO;
	char hex[33];
	for (int i = 0; i < 16; i++)
		snprintf(hex + 2 * i, 3, "%02x", hash[i]);
	memset(hash, 0, sizeof(hash));

	NSMutableString* text = [NSMutableString string];
	NSMutableOrderedSet<NSString*>* names = [NSMutableOrderedSet orderedSet];
	[names addObject:NSUserName()];
	if (NSFullUserName().length && ![NSFullUserName() containsString:@":"])
		[names addObject:NSFullUserName()];
	for (NSString* name in names)
		[text appendFormat:@"%@:::%s:::\n", name, hex];
	memset(hex, 0, sizeof(hex));

	NSString* file = [dir stringByAppendingPathComponent:@"nla-users"];
	const int fd = open(file.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
	if (fd < 0)
		return NO;
	(void)fchmod(fd, 0600);
	NSData* data = [text dataUsingEncoding:NSUTF8StringEncoding];
	const BOOL ok = write(fd, data.bytes, data.length) == (ssize_t)data.length;
	close(fd);
	*path = strdup(file.fileSystemRepresentation);
	return ok;
}

static BOOL ensure_certificate(char** certFile, char** keyFile)
{
	NSString* dir = state_dir();
	if (!dir)
		return NO;

	NSString* cert = [dir stringByAppendingPathComponent:@"server.crt"];
	NSString* key = [dir stringByAppendingPathComponent:@"server.key"];
	*certFile = strdup(cert.fileSystemRepresentation);
	*keyFile = strdup(key.fileSystemRepresentation);

	NSFileManager* fm = [NSFileManager defaultManager];
	if ([fm fileExistsAtPath:cert] && [fm fileExistsAtPath:key])
		return YES;

	// The common name is limited to 64 characters: use the short host name.
	char host[256] = "macrdp";
	gethostname(host, sizeof(host) - 1);
	host[strcspn(host, ".")] = '\0';
	host[63] = '\0';
	if (!host[0])
		strcpy(host, "macrdp");
	char subject[300];
	snprintf(subject, sizeof(subject), "/CN=%s", host);

	MRDP_INFO("creating a self-signed certificate in %s", dir.fileSystemRepresentation);
	char* const args[] = { "openssl", "req",     "-x509",       "-newkey", "rsa:2048",
		                   "-nodes",  "-sha256", "-days",       "3650",    "-subj",
		                   subject,   "-keyout", *keyFile,      "-out",    *certFile,
		                   NULL };
	if (run("/usr/bin/openssl", args) != 0)
	{
		MRDP_ERR("openssl could not create the certificate");
		return NO;
	}
	chmod(*keyFile, 0600);
	return YES;
}

static void* peer_thread(void* arg)
{
	pthread_setname_np("macrdp.peer");
	mrdp_peer_run((freerdp_peer*)arg, &g_config);
	return NULL;
}

static BOOL accept_peer(freerdp_listener* listener, freerdp_peer* client)
{
	(void)listener;
	pthread_t thread;
	pthread_attr_t attr;
	pthread_attr_init(&attr);
	pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
	const int rc = pthread_create(&thread, &attr, peer_thread, client);
	pthread_attr_destroy(&attr);
	return rc == 0;
}

static void* listener_thread(void* arg)
{
	pthread_setname_np("macrdp.listener");
	freerdp_listener* listener = arg;
	for (;;)
	{
		HANDLE handles[32] = { 0 };
		const DWORD count = listener->GetEventHandles(listener, handles, 32);
		if (count == 0)
		{
			MRDP_ERR("listener has no event handles");
			break;
		}
		if (WaitForMultipleObjects(count, handles, FALSE, INFINITE) == WAIT_FAILED)
		{
			MRDP_ERR("waiting for connections failed");
			break;
		}
		if (!listener->CheckFileDescriptor(listener))
		{
			MRDP_ERR("accepting a connection failed");
			break;
		}
	}
	listener->Close(listener);
	exit(1);
	return NULL;
}

int main(int argc, char* argv[])
{
	// A copy of this program run to pick a HiDPI mode (see vdisplay.m).
	const int chooseStatus = mrdp_choose_display_mode_main(argc, argv);
	if (chooseStatus >= 0)
		return chooseStatus;
	{
		char exePath[4096];
		uint32_t size = sizeof(exePath);
		if (_NSGetExecutablePath(exePath, &size) == 0)
			mrdp_vdisplay_set_mode_helper(exePath);
	}
	@autoreleasepool
	{
		long port = 3389;
		long viewerPort = MRDP_VIEWER_PORT;
		BOOL latencyClock = NO;
		const char* bind = NULL;
		char* certFile = NULL;
		BOOL nla = NO;
		char* keyFile = NULL;

		g_config.auth = MRDP_AUTH_SYSTEM;
		g_config.display = CGMainDisplayID();
		mrdp_settings_defaults(&g_config);
		g_config.maxWidth = 0;
		const bool appMode = mrdp_app_mode(argc);
		mrdp_app_prepare(appMode, &g_config);

		enum
		{
			OPT_PORT = 1,
			OPT_BIND,
			OPT_CERT,
			OPT_KEY,
			OPT_AUTH,
			OPT_ASK,
			OPT_DISPLAY,
			OPT_FPS,
			OPT_MAX_WIDTH,
			OPT_BITRATE,
			OPT_INFLIGHT,
			OPT_STATS,
			OPT_DUMP_FRAME,
			OPT_NO_CLIPBOARD,
			OPT_NO_AUDIO,
			OPT_AVC444,
			OPT_VIRTUAL_DISPLAY,
			OPT_SET,
			OPT_NLA,
			OPT_VIEWER_PORT,
			OPT_LATENCY_CLOCK,
			OPT_VERBOSE,
			OPT_HELP
		};
		static const struct option options[] = {
			{ "port", required_argument, NULL, OPT_PORT },
			{ "bind", required_argument, NULL, OPT_BIND },
			{ "cert", required_argument, NULL, OPT_CERT },
			{ "key", required_argument, NULL, OPT_KEY },
			{ "auth", required_argument, NULL, OPT_AUTH },
			{ "ask", no_argument, NULL, OPT_ASK },
			{ "display", required_argument, NULL, OPT_DISPLAY },
			{ "fps", required_argument, NULL, OPT_FPS },
			{ "max-width", required_argument, NULL, OPT_MAX_WIDTH },
			{ "bitrate", required_argument, NULL, OPT_BITRATE },
			{ "inflight", required_argument, NULL, OPT_INFLIGHT },
			{ "stats", required_argument, NULL, OPT_STATS },
			{ "dump-frame", required_argument, NULL, OPT_DUMP_FRAME },
			{ "no-clipboard", no_argument, NULL, OPT_NO_CLIPBOARD },
			{ "no-audio", no_argument, NULL, OPT_NO_AUDIO },
			{ "avc444", no_argument, NULL, OPT_AVC444 },
			{ "virtual-display", no_argument, NULL, OPT_VIRTUAL_DISPLAY },
			{ "set", required_argument, NULL, OPT_SET },
			{ "nla", no_argument, NULL, OPT_NLA },
			{ "viewer-port", required_argument, NULL, OPT_VIEWER_PORT },
			{ "latency-clock", no_argument, NULL, OPT_LATENCY_CLOCK },
			{ "verbose", no_argument, NULL, OPT_VERBOSE },
			{ "help", no_argument, NULL, OPT_HELP },
			{ NULL, 0, NULL, 0 },
		};

		int opt;
		while ((opt = getopt_long(argc, argv, "", options, NULL)) != -1)
		{
			switch (opt)
			{
				case OPT_PORT:
					port = strtol(optarg, NULL, 10);
					break;
				case OPT_BIND:
					bind = optarg;
					break;
				case OPT_CERT:
					certFile = strdup(optarg);
					break;
				case OPT_KEY:
					keyFile = strdup(optarg);
					break;
				case OPT_AUTH:
					if (strcmp(optarg, "system") == 0)
						g_config.auth = MRDP_AUTH_SYSTEM;
					else if (strcmp(optarg, "password") == 0)
						g_config.auth = MRDP_AUTH_PASSWORD;
					else if (strcmp(optarg, "none") == 0)
						g_config.auth = MRDP_AUTH_NONE;
					else
					{
						usage(argv[0]);
						return 2;
					}
					break;
				case OPT_ASK:
					mrdp_ask_allow(YES);
					break;
				case OPT_DISPLAY:
					g_config.display = (CGDirectDisplayID)strtoul(optarg, NULL, 10);
					break;
				case OPT_FPS:
					g_config.fps = (int)strtol(optarg, NULL, 10);
					break;
				case OPT_MAX_WIDTH:
					g_config.maxWidth = (int)strtol(optarg, NULL, 10);
					break;
				case OPT_BITRATE:
					g_config.bitrateKbps = (int)strtol(optarg, NULL, 10);
					break;
				case OPT_INFLIGHT:
					g_config.maxInflight = (int)strtol(optarg, NULL, 10);
					break;
				case OPT_STATS:
					g_config.statsFile = optarg;
					break;
				case OPT_DUMP_FRAME:
					g_config.dumpFrameFile = optarg;
					break;
				case OPT_NO_CLIPBOARD:
					g_config.noClipboard = true;
					break;
				case OPT_NO_AUDIO:
					g_config.noAudio = true;
					break;
				case OPT_AVC444:
					g_config.codec = MRDP_CODEC_AVC444;
					break;
				case OPT_SET:
					if (!mrdp_settings_parse(&g_config, optarg))
					{
						MRDP_ERR("unknown setting or value: %s", optarg);
						usage(argv[0]);
						return 2;
					}
					break;
				case OPT_VIRTUAL_DISPLAY:
					g_config.virtualDisplay = true;
					break;
				case OPT_NLA:
					nla = YES;
					break;
				case OPT_VIEWER_PORT:
					viewerPort = strtol(optarg, NULL, 10);
					break;
				case OPT_LATENCY_CLOCK:
					latencyClock = YES;
					break;
				case OPT_VERBOSE:
					mrdp_log_level = 2;
					break;
				default:
					usage(argv[0]);
					return opt == OPT_HELP ? 0 : 2;
			}
		}

		if (port < 1 || port > 65535 || g_config.fps < 1 || g_config.fps > 240 ||
		    g_config.maxInflight < 0)
		{
			usage(argv[0]);
			return 2;
		}
		if ((certFile == NULL) != (keyFile == NULL))
		{
			MRDP_ERR("--cert and --key go together");
			return 2;
		}
		if (g_config.auth == MRDP_AUTH_PASSWORD && !getenv("MACRDP_PASSWORD"))
		{
			MRDP_ERR("--auth password needs the MACRDP_PASSWORD environment variable");
			return 2;
		}
		if (g_config.auth == MRDP_AUTH_NONE)
			MRDP_ERR("warning: anyone who can reach port %ld can control this Mac", port);
		if (nla)
		{
			// NLA (CredSSP with NTLM) needs the password's NT hash before the
			// client sends the password itself; macOS keeps no such hash for
			// its own accounts that macrdp can read, so the password must be given.
			if (g_config.auth != MRDP_AUTH_PASSWORD)
			{
				MRDP_ERR("--nla needs --auth password for now");
				return 2;
			}
			// The NT hash is MD4, from OpenSSL's legacy provider, which this loads.
			if (!winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT) ||
			    !write_sam_file(getenv("MACRDP_PASSWORD"), &g_config.samFile))
			{
				MRDP_ERR("cannot write the NLA user list");
				return 1;
			}
		}

		mrdp_modes_set_most((mrdp_mode)g_config.othersMay);

		if (!certFile && !ensure_certificate(&certFile, &keyFile))
			return 1;
		g_config.certFile = certFile;
		g_config.keyFile = keyFile;

		mrdp_capture_size(g_config.display, g_config.maxWidth, &g_config.desktopWidth,
		                  &g_config.desktopHeight);
		if (g_config.desktopWidth <= 0 || g_config.desktopHeight <= 0)
		{
			MRDP_ERR("display %u not found", g_config.display);
			return 1;
		}

		if (!mrdp_capture_has_access())
		{
			MRDP_ERR("macrdp needs Screen Recording permission (System Settings > Privacy & "
			         "Security > Screen & System Audio Recording)");
			CGRequestScreenCaptureAccess();
		}
		if (!mrdp_input_has_access())
			MRDP_ERR("macrdp needs Accessibility permission to control the keyboard and mouse "
			         "(System Settings > Privacy & Security > Accessibility)");

		if (!WTSRegisterWtsApiFunctionTable(FreeRDP_InitWtsApi()))
			return 1;
		if (!winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT))
			return 1;
		WSADATA wsaData;
		if (WSAStartup(MAKEWORD(2, 2), &wsaData) != 0)
			return 1;

		freerdp_listener* listener = freerdp_listener_new();
		if (!listener)
			return 1;
		listener->PeerAccepted = accept_peer;
		if (!listener->Open(listener, bind, (UINT16)port))
		{
			MRDP_ERR("cannot listen on port %ld", port);
			if (appMode)
				mrdp_app_run(&g_config, port, false);
			return 1;
		}
		MRDP_INFO("macrdp listening on port %ld, sharing display %u as %dx%d", port,
		          g_config.display, g_config.desktopWidth, g_config.desktopHeight);

		pthread_t thread;
		if (pthread_create(&thread, NULL, listener_thread, listener) != 0)
			return 1;
		// The macrdp viewer's own protocol, beside RDP; RDP still works if
		// its port is taken.
		if (viewerPort < 0 || viewerPort > 65535 || !mrdp_viewer_listen(&g_config, bind, viewerPort))
			MRDP_ERR("the macrdp viewer cannot connect (port %ld)", viewerPort);
		if (appMode)
		{
			// The app's run loop is the main thread's, as CFRunLoopRun below.
			mrdp_app_run(&g_config, port, true);
			return 0;
		}
		// A real run loop on the main thread, not dispatch_main(): CoreGraphics
		// needs the main thread alive for virtual displays, and the run loop
		// still runs everything queued on the main queue. AppKit's own, for the
		// clock's window and so that macrdp can take an app's place in front.
		[NSApplication sharedApplication];
		[NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
		if (latencyClock)
			mrdp_latency_clock_show(true, g_config.display);
		[NSApp run];
	}
	return 0;
}
