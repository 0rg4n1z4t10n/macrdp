# macrdp

A fast RDP server for macOS, aiming to feel like Windows Remote Desktop on a local network.
It speaks the RDP 10 graphics pipeline, so the usual clients work: Microsoft's Windows App
and mstsc, FreeRDP, Remmina and others.

Status: early. It works end to end in CI on GitHub's macOS runners (virtual machines);
it has not yet been measured on real hardware. See [docs/research.md](docs/research.md)
for the protocol choice and architecture.

## macrdp Viewer

macrdp also has a client of its own for iPhone, iPad and Mac, built for speed: HEVC from the
Mac's low-latency hardware encoder, in full colour (4:4:4) where the devices can, over its own
protocol on port 3399. Each release has `macrdp-viewer-VERSION.dmg` for the Mac and
`macrdp-viewer-VERSION.ipa` (unsigned) for iPhone and iPad. See [docs/viewer.md](docs/viewer.md),
which also shows how to compare it with Windows App using macrdp's latency clock, and
[docs/viewer-protocol.md](docs/viewer-protocol.md).

Pictures and input go by UDP where it gets through, encrypted with keys from the TLS
connection, so a lost packet does not hold up the ones behind it, and by TCP where it does not:
see [docs/viewer-transport.md](docs/viewer-transport.md).

### Without a password

The person at the remote Mac can let macrdp Viewer in by accepting a popup, once its owner turns on
**Let People Ask to Connect** in macrdp's menu. See [docs/asking.md](docs/asking.md).

### Single apps, in windows of their own

macrdp Viewer for Mac can also show single apps of the remote Mac, as RemoteApp does for Windows
apps: each window of the app is a window on your Mac, with the app's own Dock icon and menu bar.
See [docs/remote-apps.md](docs/remote-apps.md).

## AI agents: macrdp-mcp

`macrdp-mcp` is an MCP server that connects AI agents to Macs running macrdp, so they can see the
screen, type, click, use the clipboard and files, read the accessibility tree and open apps on
their own. Each release has `macrdp-mcp-VERSION.pkg`; then `claude mcp add macrdp -- /usr/local/bin/macrdp-mcp`.
See [docs/mcp.md](docs/mcp.md).

## Install

Download the DMG from [Releases](https://github.com/0rg4n1z4t10n/macrdp/releases) and drag macrdp
to Applications (Apple silicon, macOS 15 or later). It runs as a menu bar app. The build is not
notarized, so the first launch needs System Settings > Privacy & Security > Open Anyway;
[docs/testing-on-a-mac.md](docs/testing-on-a-mac.md) walks through it and the permissions it asks for.

## What works

- The screen as H.264 (hardware VideoToolbox, low-latency mode), captured with ScreenCaptureKit.
  In CI, from the server drawing to the client showing it: about 25 to 35 ms at the median.
- Optional full colour detail (AVC444v2, `--avc444`) for sharp coloured text.
- RemoteFX Progressive for clients with no H.264, such as Windows App on iPhone, iPad and Android
  (encoded on the CPU at full detail, only the 64x64 tiles that changed, and the whole
  picture again once the screen is still).
- Phones and tablets get twice the pixels they ask for, so text stays sharp on their screens.
- The Mac's screen scaled down to the size the client asks for, and never past the
  4096x2304 that H.264 decoders accept; a client window of another shape (a phone held
  upright) gets the Mac centred between black bars. Clients can resize the session
  (RDP display control) with or without the virtual display.
- Keyboard and mouse, including the scroll wheel.
- The mouse pointer's shape, drawn by the client.
- Clipboard text in both directions, fetched only when someone pastes (so iPhones and iPads
  don't ask "Allow Paste?" every time the app comes to the front).
- The Mac's sound on the client (Opus where the client supports it).
- TLS with a generated self-signed certificate; sign-in with the Mac user's password.
- Optional virtual display (`--virtual-display`) the size of the client's window, which
  follows the window when it is resized (RDP display control, `/dynamic-resolution` in FreeRDP).
- Optional Network Level Authentication (`--nla`, with `--auth password` for now): the password
  is checked before a session starts, and clients that offer only TLS are turned away.
- Optional RDP over UDP (MS-RDPEUDP), as Windows' own server uses on a LAN: `--set transport=udp`
  or Picture and Speed > Network Transport. Experimental; the session stays on TCP if UDP fails.
  CI builds FreeRDP 3.35 with UDP for this ([tools/build-freerdp.sh](tools/build-freerdp.sh)).

Not yet: multiple monitors, NLA with the Mac account's own password, files on the clipboard,
HiDPI on the virtual display (the CI virtual machines offer no HiDPI modes, so it is untested).

## Build

Needs macOS 14 or later, Xcode command line tools, CMake and FreeRDP 3.35 built with UDP.

```sh
brew install cmake pkgconf openssl@3 ffmpeg
tools/build-freerdp.sh ~/freerdp-udp   # FreeRDP 3.35 with UDP
PKG_CONFIG_PATH=~/freerdp-udp/lib/pkgconfig cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j
```

## Run

```sh
./build/macrdp
```

The first run asks for Screen Recording and Accessibility permission (for capture and for
input). Then connect a client to the Mac's address, port 3389, and sign in as the Mac user.

Options:

| Option | Meaning |
| --- | --- |
| `--port N` | TCP port (default 3389) |
| `--bind ADDR` | address to listen on (default all) |
| `--cert FILE`, `--key FILE` | TLS certificate and key (PEM); generated if not given |
| `--auth system\|password\|none` | the Mac user's password (default), the `MACRDP_PASSWORD` environment variable, or none (testing only) |
| `--ask` | macrdp Viewer can ask the person at this Mac to accept it instead of giving a password |
| `--display ID` | display to share (default: main display) |
| `--fps N` | frames per second (default 60) |
| `--max-width N` | scale wider screens down to this width |
| `--bitrate KBPS` | video bit rate (default: from the resolution) |
| `--inflight N` | frames sent ahead of the client's acknowledgement (default 2) |
| `--nla` | require Network Level Authentication; needs `--auth password` for now, since NLA's NTLM exchange needs the password's NT hash, which macOS does not keep for its accounts in a form macrdp can read |
| `--virtual-display` | give the session a virtual display of the client's size, mirror the Mac's screens to it, and resize it when the client's window changes; removed when the client leaves |
| `--avc444` | full colour detail for clients that support AVC444; about twice the encoder work |
| `--no-clipboard` | do not share the clipboard |
| `--no-audio` | do not play the Mac's sound on the client |
| `--stats FILE` | append per-frame timings |
| `--dump-frame FILE` | write the last picture captured as a BMP when a session ends (RemoteFX only; for tests) |
| `--viewer-port N` | port for macrdp Viewer, TCP and UDP (default 3399; 0: off) |
| `--latency-clock` | show the latency clock (as the menu's Show the Latency Clock) |
| `--verbose` | debug logging |

## How AVC444 works here

RDP's AVC444v2 sends two H.264 pictures per frame: one with the luma and half the colour,
one with the rest of the colour. Clients decode both with a single decoder, so the two must
form one valid H.264 stream. macrdp encodes them in two hardware sessions and joins their
output into one stream by rewriting slice headers ([server/h264join.c](server/h264join.c)).
The join follows each session's own reference pictures and falls back to plain AVC420 if
the encoder ever does something the join cannot express.
`tools/h264join_test.sh` checks the join bit-exactly against x264 streams.

## How the virtual display works here

With `--virtual-display`, macrdp creates a display with CoreGraphics' virtual display classes
(the ones Sidecar and AirPlay use; private API, no extension needed), sets it to the size the
client asked for at sign-in, and mirrors the Mac's own screens to it, so windows show there.
When the client's window changes size, the client sends a new layout over the display control
channel; macrdp changes the display's mode, then resets the graphics surface and the encoder.
In CI a resize takes about 2 to 3.5 s, most of it macOS changing the mirror set. Things learnt:

- CoreGraphics gives no mode for a display added after the process used ScreenCaptureKit,
  so the size comes from the display's bounds.
- The mirror set does not follow a new mode, so mirroring stops for the change.
- After that, macOS 26 shows the old size to CoreGraphics for seconds; ScreenCaptureKit's
  list of displays has the new size sooner.

`tools/vdisplayprobe.m` creates, resizes, captures and mirrors a virtual display and times each step.

## Research

`.github/workflows/research.yml` reads how Apple's own fast paths (Screen Sharing's High
Performance mode, Sidecar, iPhone Mirroring, CoreDevice) are built on GitHub's macOS 15, 26 and 27
runners, and benchmarks H.264 against HEVC (`tools/vtbench.m`, also in the app's menu as
Test the Video Encoder). Read only; findings are in the job log.

## Tests

To try it on a real Mac and compare it with Windows RDP, see
[docs/testing-on-a-mac.md](docs/testing-on-a-mac.md).


CI ([.github/workflows/ci.yml](.github/workflows/ci.yml)) checks every push on Linux. Before a
release it builds on macOS 15 and 26, starts the server, connects a headless FreeRDP client
(`tools/rdptest.c`) and measures end-to-end latency, pointer, clipboard, sound and colour detail.
[docs/ci.md](docs/ci.md) has what runs when, and how to try a branch on a Mac.
