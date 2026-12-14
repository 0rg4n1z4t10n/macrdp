# macrdp research: protocol and stack

Goal: a macOS server that feels like Windows RDP on a local network, usable from
the clients people already have.

## 1. Protocol comparison

| | RDP 10 (GFX pipeline) | VNC / RFB | Moonlight (GameStream) | Apple Screen Sharing (High Performance) |
|---|---|---|---|---|
| Video codec | H.264 AVC420 / AVC444, RemoteFX progressive, planar; HEVC experimental in FreeRDP 3.34 | Raw, Tight (JPEG), ZRLE; H.264 (encoding 50) only in a few clients | H.264 / HEVC / AV1 | HEVC |
| Text sharpness | AVC444 gives full chroma, so text is crisp | Lossless ZRLE is crisp but heavy | 4:2:0 only, text smears | Good |
| Frame rate | 60 fps with GFX | Usually 10 to 30 fps, client pull model | 60 to 120 fps | 60 fps |
| Latency | Low; server push, frame acks for flow control | Higher; client must request each update | Lowest (UDP, FEC) | Low (UDP) |
| Input | Scancodes plus Unicode, relative mouse, touch and pen | Keysyms only, no relative mouse | Built for games | Native |
| Clipboard, audio, resize | Text/image/file clipboard, audio out and in, dynamic resolution, multi-monitor | Text clipboard; audio and resize are rare extensions | Audio only, no clipboard | All |
| Clients | Windows mstsc, Windows App on macOS/iOS/Android, FreeRDP, Remmina, Jump, thin clients | Hundreds, but mostly without H.264 | Moonlight on every platform | Mac to Mac only, both Apple silicon |

Conclusion: RDP with the graphics pipeline is the only option that is both fast
and supported by many clients. VNC has the client count but its pull model and
missing H.264 support in most viewers keep it far from RDP feel. Moonlight is
fast but has no clipboard or desktop features. Apple's own High Performance
mode is excellent but only works between two Apple silicon Macs.

## 2. Existing projects

- **FreeRDP shadow server** (`freerdp-shadow-cli`, Apache-2.0). Its macOS
  subsystem now captures with ScreenCaptureKit (as of the 3.3x releases) and
  injects input with CGEvent. It shares one display, asks ScreenCaptureKit for
  at most 30 fps, and is built as a generic shadow server rather than around
  the Mac's hardware encoder. Good reference for keymaps, input and clipboard,
  not something that already feels like RDP.
- **FreeRDP server libraries** (`libfreerdp-server`, server channels). Mature
  RDP stack with GFX, AVC420/AVC444 helpers, clipboard, audio, display control.
  This is what GNOME Remote Desktop builds on.
- **GNOME Remote Desktop** (Linux). The best reference design: its own capture
  and hardware encode feeding FreeRDP's server libraries over the GFX pipeline.
- **IronRDP** (Rust, MIT/Apache-2.0). `ironrdp-server` 0.13 has clipboard,
  audio and a new `egfx` feature. Promising and memory safe, but its server
  graphics pipeline is very new and less tested against Microsoft clients.
- **KRDP** (KDE). Same FreeRDP-based design, sends AVC420 only.
- **xrdp + ulalaca**. Experimental macOS port; xrdp is built for X11 sessions.
- **Sunshine / Lumen**. Lumen is a macOS Sunshine fork using ScreenCaptureKit,
  VideoToolbox and private CGVirtualDisplay. Useful reference for low-latency
  capture/encode settings and virtual displays, not for desktop use.
- **libvncserver**. Solid VNC library, but see the VNC conclusion above.

No existing open source project gives RDP-like feel to a Mac today.

## 3. Recommended architecture

```
ScreenCaptureKit (SCStream, IOSurface, 60 fps, dirty rects)
        |  zero copy CVPixelBuffer
VideoToolbox (VTCompressionSession, H.264, low-latency rate control, no B-frames)
        |  AVC420 now, AVC444v2 later (two 4:2:0 hardware encodes)
FreeRDP 3.x server libraries (TLS/NLA, GFX pipeline, CLIPRDR, RDPSND, DISP)
        |
Any RDP client
```

- **Language**: Swift/Objective-C for the macOS side, linked against FreeRDP's
  C server libraries. Apache-2.0 throughout.
- **Capture**: ScreenCaptureKit `SCStream` with `minimumFrameInterval` of 1/60
  (or the display refresh), `queueDepth` 3 to 5, `showsCursor = false`,
  pixel format `420v` for the AVC420 path (no colour conversion on the CPU).
  Use `SCStreamFrameInfo` dirty rects and status to skip idle frames.
- **Encode**: VideoToolbox real-time session with
  `EnableLowLatencyRateControl`, `RealTime`, `AllowFrameReordering = false`,
  `MaxFrameDelayCount = 0`, high bitrate ceiling for LAN, forced keyframes
  only on client request. AVC444v2 is two 4:2:0 streams (luma and chroma
  planes), so it can also run on the hardware encoder.
- **Cursor**: sent as RDP pointer updates (shape and position) rather than
  drawn into video, so the local cursor moves without any delay.
- **Input**: RDP scancodes mapped to macOS virtual key codes, Unicode input via
  `CGEventKeyboardSetUnicodeString`, mouse and scroll via `CGEventPost` on the
  HID tap. Needs the Accessibility permission.
- **Clipboard**: NSPasteboard bridged to CLIPRDR (text and images first, files
  later).
- **Audio**: ScreenCaptureKit system audio into RDPSND.
- **Resolution**: DISP channel; match the client window by changing display
  mode, later by creating a virtual display.
- **Security**: TLS plus NLA (CredSSP), checking the macOS account password.
- **Process model**: a per-user LaunchAgent (needs Screen Recording and
  Accessibility). Login-window access needs a LaunchDaemon and is a later
  milestone.

## 4. Testing on GitHub macOS runners

- Build and unit tests on `macos-15` (arm64) for every push.
- Probe job: check whether the runner grants Screen Recording to the test
  binary and whether VideoToolbox gives a hardware H.264 encoder in the VM.
- Integration job: start macrdp, connect with FreeRDP's client from Homebrew,
  check that frames, input and clipboard work, and record encode time and
  frame rate.
- Latency job: draw a changing timestamp on the server screen, read it back on
  the client side, report end-to-end latency and frame rate per run.

## 5. Build plan

1. Repo, Swift package plus FreeRDP dependency, CI with the probe job.
2. Minimum server: TLS, capture, AVC420 over GFX, mouse and keyboard.
3. Pointer shapes, clipboard, audio, dynamic resolution.
4. AVC444v2, NLA with macOS accounts, multi-monitor.
5. Latency measurements against Windows RDP numbers.
