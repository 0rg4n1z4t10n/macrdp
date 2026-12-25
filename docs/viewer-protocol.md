# The macrdp viewer protocol

The macrdp Viewer (iPhone, iPad, Mac) talks to macrdp over a protocol of its
own, on TCP port 3399 (`--viewer-port`), beside RDP. It exists to send what
RDP clients can't take: HEVC from VideoToolbox's low-latency encoder, in full
colour (4:4:4) where the Mac's encoder and the viewer's decoder can, with the
Mac's own key codes and trackpad scrolling. macrdp announces itself on
Bonjour as `_macrdp._tcp`.

## Transport

TLS 1.2 or later with macrdp's certificate (the RDP one); the viewer
remembers its SHA-256 the first time and refuses a different one after that
unless the user trusts it. TCP with Nagle off, DSCP EF, and a short kernel
send queue (`TCP_NOTSENT_LOWAT`), so pictures wait in macrdp's own queue,
where a newer one replaces them.

A viewer that asks for it gets most messages by UDP, on the same port number,
and sends its own that way: see [viewer-transport.md](viewer-transport.md).

Every message is a 32-bit little-endian length (of what follows), a type
byte, then its fields, little-endian. `str` is a 16-bit length and UTF-8.

## Viewer to macrdp

| Type | Name | Fields |
| --- | --- | --- |
| 1 | hello | u16 version (1), u16 flags (1 picture wanted, 2 can decode HEVC, 4 can try HEVC 4:4:4, 8 an app's windows wanted instead of the screen: see [Windows of an app](#windows-of-an-app), 16 can take messages by UDP, 128 asks to be let in: see [Asking](#asking)), u8 codec wanted (0 best, 1 HEVC 4:4:4, 2 HEVC 4:2:0, 3 H.264), u8 frames per second, u16 pictures in flight (0: 2), u32 width, u32 height (the largest picture wanted, pixels; 0: the Mac's size), u32 kbit/s (0: chosen by macrdp), str user, str password, and with flag 128 str the name of who asks |
| 2 | ping | u64 viewer's clock (ns) |
| 3 | ack | u32 picture number, u32 decode time (µs) |
| 4 | move | f32 x, f32 y (picture pixels) |
| 5 | button | u8 button (0 left, 1 right, 2 middle, 3 and 4 side), u8 down, f32 x, f32 y |
| 6 | scroll | f32 dx, f32 dy (points, as NSEvent's scrollingDeltaX/Y), u8 phase (0 none, 1 began, 2 changed, 3 ended, 4 cancelled, 5 may begin), u8 momentum (0 none, 1 began, 2 changed, 3 ended) |
| 7 | key | u16 Mac virtual key code, u8 down |
| 8 | text | str (typed as is, for on-screen keyboards) |
| 9 | keyframe | (none) |
| 10 | codec | u8 codec (1 to 3): switch to it |
| 11 | release all | (none): lift every key and button, and end every gesture |
| 13 | gesture | u8 what, u8 phase, f32 value, f32 x, f32 y: see [Gestures](#gestures). From version 4. |
| 16 | mode | u8 mode (1 watch, 2 guide, 3 control), str name: see [Modes](#modes). From version 5. |
| 17 | guide | u8 what (0 the pointer is here, 1 pressed, 2 let go, 3 it went out of the picture), f32 x, f32 y (picture pixels). From version 5. |
| 14, 15 | linked, numbered | see [viewer-transport.md](viewer-transport.md) |
| 20 | ask number | 32 bytes |

The hello is the first message. Everything else waits for the welcome.

### Asking

A viewer without a password sets flag 128, leaves user and password empty and
gives a name. macrdp answers with a commitment (80), the viewer with its
number (20), macrdp with the number it had committed to (81). Both now have
the six digits ([asking.md](asking.md) has the sums), and macrdp shows its
popup. Then comes the welcome, or ended (82), which can come at any point
before too. The viewer sends nothing while it waits; closing the connection
takes the request back. A macrdp that doesn't know the flag refuses with an
ordinary welcome. TLS has to be 1.3, for its exporter (`EXPORTER-macrdp-ask`,
no context, 32 bytes).

### Gestures

Sent only to a macrdp of version 4 or later (the welcome's version). They
happen where the pointer is. The phase is as a scroll's.

| What | Name | value | x, y |
| --- | --- | --- | --- |
| 1 | pinch | how much larger since the last one (NSEvent's magnification) | |
| 2 | turn | degrees anticlockwise since the last one | |
| 3 | smart zoom: a double tap of two fingers | | |
| 4 | swipe between pages, not in steps | | 1 left or up, -1 right or down |
| 5 | how hard the button is pressed | 0 to 1 | x: the stage (1 a click, 2 a force click), y: how near the next stage is |
| 6 | look up: a tap of three fingers | | |
| 16 | swipe between spaces | how far since it began: 1 is a space, positive to the next one | x: how fast at the end, spaces a second |
| 17 | swipe up for Mission Control, down for App Exposé | how far since it began, positive up | y: how fast at the end |
| 18 | thumb and three fingers: Launchpad or Apps, and Show Desktop | how far since it began | x: how fast at the end |

16 to 29 are the Dock's: 16 plus macOS's number for the motion
(IOHIDGestureMotion), less one.

### Modes

A connection watches (1), guides (2) or controls (3). It controls unless it
says otherwise with a mode message, at any time and as often as it likes. The
Mac's user sets the most it may do, for everybody or for this connection, also
while it is connected. The lower of the two is in force. macrdp says which one
that is with a mode now message (73): after the welcome, after every mode
message, and whenever the Mac's user changes something.

- **Watching:** macrdp drops everything that would do something on the Mac,
  whoever sent it: pointer, keys, text, scrolling, gestures, the clipboard, and
  what sizes, closes, opens or quits an app's windows. What was held down is let
  go when it starts. Requests are refused but for those that look: info,
  displays, screenshot, state, ui.tree, apps.list, apps.icon and menu. The
  Mac's own pointer is part of the picture, since the viewer's is somewhere
  else.
- **Guiding:** the same, but guide messages (17, and 45 for an app's window)
  show the Mac's user a second pointer with the name on it. A press puts a ring
  there, and moving while pressed draws a line; both fade once let go. They go
  over every space and full screen app, and take no clicks. The rings and lines
  are in the picture of the whole screen. The guide's own pointer is left out of
  it, as the viewer draws that one.

A viewer's settings can't undo this: `server/modes.m` holds the permission, and
every way in asks it. RDP clients and macrdp-mcp go by it too. RDP has no
message for pointing things out, so a client that may do that only watches.

## macrdp to viewer

| Type | Name | Fields |
| --- | --- | --- |
| 73 | mode now | u8 mode in force, u8 the most allowed (as in mode), u32 the colour of the guide's pointer (0xRRGGBB, 0 while it doesn't guide). From version 5. |
| 64 | welcome | u16 version, u8 signed in, str why not, u32 width, u32 height, u8 codec, f32 display width, f32 display height (points), str host name |
| 65 | format | u8 codec, u32 width, u32 height, u8 count, then each parameter set (VPS, SPS, PPS; or SPS, PPS): u16 length and the NAL unit. Comes before every keyframe. |
| 66 | picture | u32 number, u8 flags (1 keyframe, 2 refresh of a still screen), u64 capture time (macrdp's clock, ns), u32 encode time (µs), u32 wait before encoding (µs), then the picture: NAL units, each after a 4-byte big-endian length |
| 67 | pong | u64 the ping's time, u64 macrdp's clock (ns) |
| 68 | pointer shape | u16 width, u16 height, u16 hot spot x, u16 hot spot y, then BGRA pixels (straight alpha, top row first) |
| 69 | pointer position | f32 x, f32 y (picture pixels) |
| 71, 72 | offer, numbered | see [viewer-transport.md](viewer-transport.md) |
| 80 | ask commitment | 32 bytes |
| 81 | ask reveal | 32 bytes, u16 how many seconds the person has to answer |
| 82 | ended | str why: the request was not accepted, or the person at the Mac ended the connection. macrdp closes it next. |

## Pacing

macrdp sends a picture only while fewer than the agreed number (2 unless the
viewer asks) are waiting for their ack, which the viewer sends once it has
decoded the picture. A new capture replaces one that is waiting to be
encoded, so a slow network or decoder means skipped pictures, never a
growing delay. With no ack for a second, macrdp starts again from a
keyframe. When the screen stops changing, macrdp encodes the last picture
three more times (100 ms apart), so what was soft while it moved sharpens.

## Clocks

Both ends use `CLOCK_UPTIME_RAW`. The viewer pings ten times at the start and
then once a second, and takes the offset between the clocks from the ping
with the shortest round trip. Latency is then a picture's decode time minus
its capture time on one clock. The latency clock (macrdp's menu) adds a
second measurement that also covers macOS drawing the screen and
ScreenCaptureKit delivering it: see [viewer.md](viewer.md).

## Requests

From version 2 (the welcome's version), a client can send requests for what
is not a picture or a key press; macrdp-mcp uses them
([mcp.md](mcp.md)). They run on macrdp's side in `server/agent.m`.

| Type | Name | Fields |
| --- | --- | --- |
| 12 | request (viewer to macrdp) | u32 id, str method, u32 length, JSON arguments (an object), then bytes (a file's contents, a picture) |
| 70 | response (macrdp to viewer) | u32 id, u8 ok, str error, u32 length, JSON result, then bytes (a screenshot, a file's contents) |

Messages from the viewer can be up to 16 MB. Display coordinates are points,
global ones with the main display's top left at 0,0, a display's own ones with
its top left at 0,0.

| Method | Arguments | Result |
| --- | --- | --- |
| info | | methods, host, user, home, macOS, displays, accessibility |
| displays | | displays: id, main, builtIn, streamed, frame (global points), pixelWidth, pixelHeight, scale |
| screenshot | display (id; default the streamed one), rect (the display's points), width, height (pixels; default the rect's own), cursor, format (png or jpeg), quality | display, rect, width, height, format; bytes: the image (ScreenCaptureKit, lossless as PNG) |
| clipboard.get | image | text, types, hasImage, changeCount; bytes: a PNG when image is true |
| clipboard.set | text; image true with bytes (PNG, JPEG, TIFF...) | changeCount |
| file.read | path (~ is the user's home), offset, length (up to 8 MB) | size, offset, length, eof, mode, modified; bytes: the data |
| file.write | path, offset, truncate (default: offset is 0), mkdirs, mode; bytes: the data | size, written |
| file.list | path, max | path, type, entries (name, type, size, modified), total; for a file: its type, size and modified |
| state | | frontApp (name, bundleId, pid), pointer (global points), locked, onConsole, displays, windows (id, app, pid, title, frame), accessibility |
| ui.tree | app (name or bundle id) or pid (default the app in front), root (w: focused window, m: menu bar, a: app, or a path), maxDepth, maxNodes | pid, app, tree (path, role, subrole, title, value, description, help, identifier, placeholder, frame, enabled, focused, selected, actions, children), nodes, truncated |
| ui.action | app or pid, path, then value (to set), focus, or action (default AXPress) | done |
| open | app, bundleId, url, path, background, newInstance (as /usr/bin/open) | opened |
| pointer | display, x, y (its points), action (move, down, up), button | display, x, y (global points) |

The pointer request moves in order with the other input on the connection,
and needs a connection that takes the picture (the hello's flag 1).

## Windows of an app

From version 3. A connection whose hello has flag 8 gets no picture of the
screen. It names one app, and gets each of that app's windows as a picture of
its own; several apps are several connections. Requests work as above, and so
do ping, key, text and release all (keys go to the app's key window). The
server's side is `server/remoteapps.m` and `server/windowstream.m`, which know
nothing of the network, and the viewer's is `viewer/Core/RemoteApps.swift`.

Sizes and places are in points. A window's place is from the top left of the
display it is on. Places inside a window are from the window's top left. The
viewer may put a window anywhere on its own screen: macrdp turns a place in
the window into one on its screen.

### Viewer to macrdp

| Type | Name | Fields |
| --- | --- | --- |
| 32 | open | str app (a bundle identifier or a path), f32 width, f32 height, f32 scale of the viewer's screen. Opens the app, or finds it open. |
| 33 | focus | u32 window: make it the key window, with the app in front |
| 34 | size | u32 window, f32 width, f32 height. Only the last of several waiting ones counts. |
| 35 | action | u32 window, u8 (1 close, 2 minimise, 3 restore, 4 zoom, 5 full screen, 6 leave full screen) |
| 36 | window ack | u32 window, u32 picture number, u32 decode time (µs) |
| 37 | window move | u32 window, f32 x, f32 y |
| 38 | window button | u32 window, u8 button, u8 down, f32 x, f32 y |
| 39 | window scroll | u32 window, f32 x, f32 y, then as scroll |
| 40 | window keyframe | u32 window |
| 41 | app action | u8 (1 activate, 2 hide, 3 show, 4 quit, 5 step back: another app is in use on the viewer's side, so this one's windows are to look inactive; 6 use that Mac's own pointer and front app for this app, 7 leave them alone, which is how it starts but for System Settings) |
| 42 | clipboard | what was copied on the viewer's side |
| 43 | window gesture | u32 window, f32 x, f32 y, then as gesture. Not the Dock's (16 and up). From version 4. |
| 44 | window leave | u32 window: the pointer went out of it |
| 45 | window guide | u32 window, then as guide, from the window's top left. Shown on the Mac only where that window is in sight. From version 5. |

### macrdp to viewer

| Type | Name | Fields |
| --- | --- | --- |
| 68 | pointer shape | as above, in the viewer's pixels |
| 96 | app | u8 state (1 running, 2 quit, 3 could not open, 4 hidden, 5 shown), u32 process, str name, str bundle identifier, str why not |
| 97 | window | u32 window, u32 parent (or 0), u32 the window it takes the place of (a tab of it, or 0), u8 kind (0 stands on its own; 1 belongs to its parent: a sheet, popover, menu or tooltip), u16 flags, f32 x, f32 y, f32 width, f32 height, f32 pixels a point, str title. Sent when a window opens and whenever any of it changes. |
| 98 | window gone | u32 window |
| 99 | window format | u32 window, then as format |
| 100 | window picture | u32 window, u16 width, u16 height (pixels: the window is this top left part of the picture), then as picture |
| 101 | window mask | u32 window, u16 width, u16 height, u8 (0 all opaque, 1 LZFSE, 2 as is), then a byte of alpha a pixel. It goes with the picture that follows. |
| 102 | drag | u32 window: the press just sent was on its title bar and has not been passed on. The viewer moves its window itself. |
| 103 | front | u32 window: the app's key window is now this one |
| 104 | clipboard changed | what was copied on macrdp's side |
| 105 | sound | what the app plays: 48 kHz stereo, 16-bit samples, interleaved. Nothing is sent while it is silent. |
| 106 | window still | u32 window, u16 width, u16 height (pixels), u64 when it was captured (ns, macrdp's clock), u8 1: LZFSE, 2: as it is; then the pixels, 4 bytes each: blue, green, red, unused. A new window's first picture, which so needs neither an encoder nor a decoder to be running, and the first of a size that needs new ones. The video that follows starts with the same picture; any older video that arrives after it is not to be shown. Its mask (101) comes before it. Not sent for very large windows. |

Window flags: 1 can be resized, 2 can be minimised, 4 can be closed,
8 minimised, 16 full screen, 32 above ordinary windows, 64 changed because
the viewer asked for a size.

A clipboard is u16 items, each u16 types, each str type (a uniform type
identifier), u32 length and bytes. Files and promises are left out, and so is
anything past 12 MB.

Pictures are paced window by window, as the screen's are.

### Requests

| Method | Arguments | Result |
| --- | --- | --- |
| apps.list | | apps: name, bundleId, path, running |
| apps.icon | path, size (pixels) | bytes: a PNG |
| menu | pid, path ("" for the menu bar), depth | items: title, enabled, mark, char, modifiers and key (the shortcut, as in accessibility), path, submenu, items |
| menu.press | pid, path, title (picked only if it still matches) | |
