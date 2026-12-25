// macrdp: requests from the macrdp viewer protocol that are not a picture
// or a key press: what AI agents (macrdp-mcp) and other clients need to work
// the Mac on their own. Lossless screenshots of any display, the clipboard,
// files, the screen's state, the accessibility tree, opening apps and
// pointing on any display. See docs/viewer-protocol.md, "Requests".
//
// The connection is signed in as a user of this Mac, and macrdp runs as
// that user, so a request can do what the user could do at the keyboard.
#pragma once

#import <Foundation/Foundation.h>

#include <CoreGraphics/CoreGraphics.h>

#include "input.h"

typedef struct
{
	CGDirectDisplayID display; // the display the session streams
	CGRect bounds;             // its global points
	uint32_t width;            // the picture, pixels
	uint32_t height;
	mrdp_input* input; // NULL when the session takes no picture (no input either)
} mrdp_agent_context;

// ok NO: error says why. result: JSON-able. payload: bytes after the JSON
// (a screenshot, a file's contents), or nil.
typedef void (^MRDPAgentReply)(BOOL ok, NSString* error, NSDictionary* result, NSData* payload);

// Called on the connection's thread, in order with its other messages.
// Input requests run at once on that thread; the rest run elsewhere and
// reply when done, from any thread.
void mrdp_agent_request(const mrdp_agent_context* ctx, NSString* method, NSDictionary* args,
                        NSData* payload, MRDPAgentReply reply);

// Whether a request changes nothing on this Mac, nor takes anything from it
// that isn't on its screen: what a connection that only watches may ask.
BOOL mrdp_agent_only_looks(NSString* method);
