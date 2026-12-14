An RDP server for macOS: connect to this Mac from Windows' Remote Desktop
Connection, Windows App, or FreeRDP, with hardware H.264 video, keyboard and
mouse, the pointer's shape, clipboard text and sound.

**Needs:** a Mac with Apple silicon and macOS 15 or later.

**Install:** open the DMG and drag macrdp onto Applications. It runs in the menu bar.

**First launch:** macrdp is not signed with an Apple Developer ID or notarized.
macOS first refuses to open it: click Done, then System Settings > Privacy &
Security > Open Anyway. It then asks for Screen & System Audio Recording and
Accessibility; turn macrdp on for both. Step by step:
[docs/testing-on-a-mac.md](https://github.com/t0rr3sp3dr0/macrdp/blob/master/docs/testing-on-a-mac.md).

**Sign in** with your Mac's short user name and password (both shown in macrdp's menu).

**What's new in 0.0.2:**
- Windows App on iPhone, iPad and Android can connect. These apps take no H.264, so macrdp sends RemoteFX to them instead of hanging up. RemoteFX uses more CPU and bandwidth than H.264.
- The Mac's screen is scaled down to fit the client's window or screen, and never above 4096x2304, the largest H.264 picture Windows can show.
- When Screen Recording or Accessibility is off, the menu bar icon turns into a warning and the menu says what to turn on.
- A client that sends no user name gets a clear message in the log: enter the Mac's short user name.

This is an early test build.
