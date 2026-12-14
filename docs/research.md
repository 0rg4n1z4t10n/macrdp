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

## 6. Capture latency: is ScreenCaptureKit fast enough?

Pedro's point: even Apple's High Performance Screen Sharing lags at times,
unlike RDP on Windows. So capture speed is measured, not assumed.

### Where the delay in a remote session comes from

A change on the remote screen reaches the user through these steps:

1. WindowServer composites the change (waits for the next display refresh).
2. Capture hands the composited frame to us.
3. The encoder compresses it.
4. The network carries it, plus any queue in the sender or the client.
5. The client decodes and displays it (waits for its own refresh).

Capture is only one step. Lag that comes and goes, as Pedro describes, more
often comes from queues (frames piling up while the network or client falls
behind), from bursts of large keyframes, or from the cursor being part of the
video. macrdp's design targets those directly:

- **No queues:** the server keeps at most 2 unacknowledged frames (RDP's GFX
  frame acknowledgements) and only ever encodes the newest captured frame, so
  a slow moment drops stale frames instead of delaying every frame after it.
- **No frame reordering, low-latency rate control, keyframes only on request**
  in VideoToolbox.
- **The cursor is not in the video** (`showsCursor = false`); it will be sent
  as RDP pointer updates so the client draws it locally with no delay.

### How we measure capture

`tools/capturebench` animates a small window (a new colour every 8 ms),
captures the display and reads the colour back from every captured frame. It
reports, per backend:

- **draw to capture**: from committing a new colour to receiving a frame that
  shows it. This includes compositing and is what a user waits for before
  encoding starts.
- **display to arrival**: from the frame's display timestamp to its delivery.
- **frame gaps** (pacing) and frame rate.
- **CPU** used by the process.

The server also logs, every 5 seconds, average time from capture to encoded,
to sent and to acknowledged by the client, and `--stats FILE` writes these per
frame. CI runs both on every push.

### Capture routes to compare

| Route | Status | Notes |
|---|---|---|
| ScreenCaptureKit (`SCStream`) | Public, current | What macrdp uses now. IOSurface frames, no copy, frame status and dirty rects. |
| CGDisplayStream | Deprecated (macOS 14), removed from newer SDKs | Loaded at run time in capturebench for comparison where it still runs. Not a long-term option. |
| Private WindowServer capture (SkyLight) | Private | What Apple's Screen Sharing is believed to use. Could be tried for measurement, but it can break with any macOS update. |
| Virtual display (`CGVirtualDisplay`) | Private API, no driver needed | Lets the server create a display at the client's exact size and refresh rate, then capture it. Useful for resolution matching and headless Macs; capture still goes through WindowServer. |
| DriverKit display driver | No public display driver family | DriverKit does not offer a way to write a display or framebuffer driver today, so a System Extension cannot replace capture. |
| KEXT framebuffer | Not viable on Apple silicon | Displays on Apple silicon are driven by Apple's display coprocessor, and third-party kernel extensions cannot read the real framebuffer. A KEXT would at most add a virtual display, which `CGVirtualDisplay` already does without one, and needs Reduced Security on the Mac. |

My current reading: a kernel or system extension is unlikely to make capture
faster on Apple silicon, because every route still gets its pixels from
WindowServer. The likely gains are in the steps after capture. The benchmark
numbers will confirm or overturn this; if SkyLight-level capture turns out
measurably faster, it can be added behind the same `MRDPFrameSource`
interface the server already uses for ScreenCaptureKit.

### What can only be tested on real hardware

GitHub's macOS runners are virtual machines: they give a paravirtual
H.264 encoder, a virtual display at 60 Hz and no way to load kernel
extensions. These need a real Mac:

- Real Apple silicon encoder latency (the VM's 19 ms per 1080p frame is far
  above what the hardware encoder does).
- High refresh displays (ProMotion, 120 Hz) and Retina scaling.
- Any KEXT or System Extension experiment.
- Whether `CGVirtualDisplay` works and how it affects capture.
- End-to-end latency on a real LAN, side by side with Windows RDP.
