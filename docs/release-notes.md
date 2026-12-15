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

**What's new in 0.0.7:**
- The picture no longer freezes. Windows App pauses frame acknowledgements for a while and then sends them again; macrdp kept counting every frame sent during the pause as unanswered, so once acknowledgements came back it waited forever. It now counts by frame number, and if no acknowledgement comes for a second it keeps sending anyway. The log says so with an error if the screen changes and nothing goes out.
- When macrdp resizes the Mac's screen to the client's window, macOS now draws it at twice the pixels (HiDPI), so text on the Mac is sharp, and the client gets that picture scaled down. If the Mac offers no HiDPI mode at that size, the log lists the modes it does offer.
- A new automatic test acknowledges frames the way Windows App does and fails if the picture stops updating while the screen keeps changing.

**In 0.0.6:** fewer leftovers and smoother animations, above all in Windows App on iPhone and iPad.
- No more ghosts after the Dock, Control Center or a tooltip goes away. macrdp kept captured frames while it encoded them, which could leave macOS's screen capture with no buffer to draw into; it then skipped pictures, and when the screen went still right after, the last one (the Dock shrinking back) never came. Each frame is now copied and handed back at once.
- Animations such as Notification Center sliding in are sent as they happen: at most two frames wait for the network at any time, always the newest ones, and large changes go at standard detail, about half the size and quicker to encode.
- Once the screen is still, whatever went at standard detail is sent again at full detail, and every 10 seconds of stillness the whole picture is sent again.
- The log counts frames captured, frames replaced by newer ones, and RemoteFX frames at each detail with their encoding time.

**In 0.0.5:** Windows App on iPhone and iPad no longer keeps old patches of the screen. RemoteFX Progressive numbers its frames, and macrdp went back to 0 each time it sent the whole picture again; Windows App ignores a frame whose number isn't higher than the last one, so parts of the picture stopped updating. The numbers now only go up.

**What's new in 0.0.4** (for Windows App on iPhone and iPad):
- No more "Allow Paste?" over and over. macrdp used to read the phone's clipboard every time the app announced it; now it reads it only when you paste on the Mac.
- No more patches of old picture: macrdp keeps its own copy of what the phone shows, and once the screen is still it sends the whole picture again.
- Sharper text: phones and tablets get twice the pixels they ask for, and RemoteFX keeps full detail instead of FreeRDP's coarser default.
- Turning the phone upright gives an upright desktop, with the Mac's screen centred between black bars instead of squashed. Every client can now resize the session, not only with the virtual display.
- The log shows how long a key press or click takes to show on the Mac's side, and what the client says about itself (system, size, scale).

**In 0.0.3:** Windows App on iPhone, iPad and Android can connect (RemoteFX Progressive), and the menu offers to clear macrdp's old permissions when macOS and the menu disagree.

**Since 0.0.1:** the Mac's screen is scaled to fit the client, the menu bar icon warns when a permission is off, and a client that sends no user name gets a clear message in the log.

This is an early test build.
