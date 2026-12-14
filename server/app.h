// macrdp: running as a menu bar app (macrdp.app opened from Finder).
#pragma once

#include <stdbool.h>

#include "config.h"

// True when this process is macrdp.app opened with no arguments.
bool mrdp_app_mode(int argc);

// Before anything else: sends the log to ~/Library/Logs/macrdp.log in app
// mode, points OpenSSL at the providers inside the app, and loads the
// app's settings into config.
void mrdp_app_prepare(bool appMode, mrdp_config* config);

// Shows the menu bar item, asks for the permissions macrdp needs, and runs
// the app until Quit. config is the server's own: changes apply to new
// connections. listening is false when the port could not be opened.
void mrdp_app_run(mrdp_config* config, long port, bool listening);
