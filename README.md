# macrdp

A fast RDP server for macOS, aiming to feel like Windows Remote Desktop on a local network.
It speaks the RDP 10 graphics pipeline, so the usual clients work: Microsoft's Windows App
and mstsc, FreeRDP, Remmina and others.

Status: early. It works end to end in CI on GitHub's macOS runners (virtual machines);
it has not yet been measured on real hardware. See [docs/research.md](docs/research.md)
for the protocol choice and architecture.

## What works

- The screen as H.264 (hardware VideoToolbox, low-latency mode), captured with ScreenCaptureKit.
  In CI, from the server drawing to the client showing it: about 25 to 35 ms at the median.
- Optional full colour detail (AVC444v2, `--avc444`) for sharp coloured text.
- Keyboard and mouse, including the scroll wheel.
- The mouse pointer's shape, drawn by the client.
- Clipboard text in both directions.
- The Mac's sound on the client (Opus where the client supports it).
- TLS with a generated self-signed certificate; sign-in with the Mac user's password.

Not yet: resizing the remote screen to the client window, multiple monitors,
Network Level Authentication (NLA), files on the clipboard.

## Build

Needs macOS 14 or later, Xcode command line tools, CMake and Homebrew's FreeRDP 3.

```sh
brew install cmake freerdp
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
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
| `--display ID` | display to share (default: main display) |
| `--fps N` | frames per second (default 60) |
| `--max-width N` | scale wider screens down to this width |
| `--bitrate KBPS` | video bit rate (default: from the resolution) |
| `--inflight N` | frames sent ahead of the client's acknowledgement (default 2) |
| `--avc444` | full colour detail for clients that support AVC444; about twice the encoder work |
| `--no-clipboard` | do not share the clipboard |
| `--no-audio` | do not play the Mac's sound on the client |
| `--stats FILE` | append per-frame timings |
| `--verbose` | debug logging |

## How AVC444 works here

RDP's AVC444v2 sends two H.264 pictures per frame: one with the luma and half the colour,
one with the rest of the colour. Clients decode both with a single decoder, so the two must
form one valid H.264 stream. macrdp encodes them in two hardware sessions and joins their
output into one stream by rewriting slice headers ([server/h264join.c](server/h264join.c)).
The join follows each session's own reference pictures and falls back to plain AVC420 if
the encoder ever does something the join cannot express.
`tools/h264join_test.sh` checks the join bit-exactly against x264 streams.

## Tests

CI ([.github/workflows/ci.yml](.github/workflows/ci.yml)) builds on macOS 15 and 26 runners,
starts the server, connects a headless FreeRDP client (`tools/rdptest.c`) and measures
end-to-end latency, pointer, clipboard, sound and colour detail.
