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

Every message is a 32-bit little-endian length (of what follows), a type
byte, then its fields, little-endian. `str` is a 16-bit length and UTF-8.

## Viewer to macrdp

| Type | Name | Fields |
| --- | --- | --- |
| 1 | hello | u16 version (1), u16 flags (1 picture wanted, 2 can decode HEVC, 4 can try HEVC 4:4:4), u8 codec wanted (0 best, 1 HEVC 4:4:4, 2 HEVC 4:2:0, 3 H.264), u8 frames per second, u16 pictures in flight (0: 2), u32 width, u32 height (the largest picture wanted, pixels; 0: the Mac's size), u32 kbit/s (0: chosen by macrdp), str user, str password |
| 2 | ping | u64 viewer's clock (ns) |
| 3 | ack | u32 picture number, u32 decode time (µs) |
| 4 | move | f32 x, f32 y (picture pixels) |
| 5 | button | u8 button (0 left, 1 right, 2 middle, 3 and 4 side), u8 down, f32 x, f32 y |
| 6 | scroll | f32 dx, f32 dy (points, as NSEvent's scrollingDeltaX/Y), u8 phase (0 none, 1 began, 2 changed, 3 ended, 4 cancelled, 5 may begin), u8 momentum (0 none, 1 began, 2 changed, 3 ended) |
| 7 | key | u16 Mac virtual key code, u8 down |
| 8 | text | str (typed as is, for on-screen keyboards) |
| 9 | keyframe | (none) |
| 10 | codec | u8 codec (1 to 3): switch to it |
| 11 | release all | (none): lift every key and button |

The hello is the first message. Everything else waits for the welcome.

## macrdp to viewer

| Type | Name | Fields |
| --- | --- | --- |
| 64 | welcome | u16 version, u8 signed in, str why not, u32 width, u32 height, u8 codec, f32 display width, f32 display height (points), str host name |
| 65 | format | u8 codec, u32 width, u32 height, u8 count, then each parameter set (VPS, SPS, PPS; or SPS, PPS): u16 length and the NAL unit. Comes before every keyframe. |
| 66 | picture | u32 number, u8 flags (1 keyframe, 2 refresh of a still screen), u64 capture time (macrdp's clock, ns), u32 encode time (µs), u32 wait before encoding (µs), then the picture: NAL units, each after a 4-byte big-endian length |
| 67 | pong | u64 the ping's time, u64 macrdp's clock (ns) |
| 68 | pointer shape | u16 width, u16 height, u16 hot spot x, u16 hot spot y, then BGRA pixels (straight alpha, top row first) |
| 69 | pointer position | f32 x, f32 y (picture pixels) |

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
