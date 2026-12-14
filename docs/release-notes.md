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

**What's new in 0.0.3:**
- Windows App on iPhone, iPad and Android can connect. 0.0.2 sent them plain RemoteFX, which these apps cannot decode (error 0x200d); macrdp now sends RemoteFX Progressive, as Windows servers do. It uses more CPU and bandwidth than H.264.
- If macOS shows macrdp as allowed but the menu still says a permission is off (common after an update), the menu offers to clear macrdp's old permissions and ask again.

**Since 0.0.1:** the Mac's screen is scaled to fit the client, the menu bar icon warns when a permission is off, and a client that sends no user name gets a clear message in the log.

This is an early test build.
