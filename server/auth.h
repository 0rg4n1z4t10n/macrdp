// macrdp: client authentication.
#pragma once

#include <stdbool.h>

typedef enum
{
	MRDP_AUTH_SYSTEM,   // the macOS password of the user running macrdp
	MRDP_AUTH_PASSWORD, // a fixed password from the MACRDP_PASSWORD environment variable
	MRDP_AUTH_NONE      // anyone (only for testing on a trusted machine)
} mrdp_auth_mode;

bool mrdp_authenticate(mrdp_auth_mode mode, const char* user, const char* domain,
                       const char* password);
