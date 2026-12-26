An RDP server for macOS: connect to this Mac from Windows' Remote Desktop
Connection, Windows App, or FreeRDP, with hardware H.264 video, keyboard and
mouse, the pointer's shape, clipboard text and sound.

**Needs:** a Mac with Apple silicon and macOS 15 or later.

**Install:** open the DMG and drag macrdp onto Applications. It runs in the menu bar.

**First launch:** macrdp is not signed with an Apple Developer ID or notarized.
macOS first refuses to open it: click Done, then System Settings > Privacy &
Security > Open Anyway. It then asks for Screen & System Audio Recording and
Accessibility; turn macrdp on for both. Step by step:
[docs/testing-on-a-mac.md](https://github.com/0rg4n1z4t10n/macrdp/blob/master/docs/testing-on-a-mac.md).

**Sign in** with your Mac's short user name and password (both shown in macrdp's menu).

**What's new in 0.0.17:**
- **Connect without the password, when someone is at the Mac.** Turn on **Let People Ask to Connect** in macrdp's menu there. In macrdp Viewer, choose **Ask the person there** under Sign in. A popup on that Mac shows your name and a six-digit code, the same one you see. The person compares them, picks how much you may do and accepts, or declines. A small panel shows that you are connected, with **Stop** beside it. The password still works as before, and is the only way in for Windows App, AI agents and single apps. [How it works and what protects it](https://github.com/0rg4n1z4t10n/macrdp/blob/master/docs/asking.md).
- Both sides need this version for it.

**Known in 0.0.17:**
- Tested on GitHub's virtual Macs only: not yet with a real mouse or trackpad, two people, or an iPhone or iPad.

**In 0.0.16:**
- **Only watch, or point things out, without taking over.** In macrdp Viewer, choose before you connect or at any time while connected. While you point things out, the person at the Mac keeps their pointer and sees yours beside it, with your name: click or hold for a ring, drag to draw. While you only watch, nothing you do reaches the Mac. For a single app, the choice is in its Dock icon's menu. [How it works](https://github.com/0rg4n1z4t10n/macrdp/blob/master/docs/viewer.md#watch-or-point-things-out-without-taking-over).
- **The Mac decides what others may do.** **People Who Connect May**, in macrdp's menu, limits everyone to pointing things out or watching, Windows App and AI agents too. A line for each connection there changes it for that one. Both apply at once.
- Both sides need this version to point things out.

**Known in 0.0.16:**
- Tested on GitHub's virtual Macs only: not yet with two people, one at each Mac, nor on a real iPhone or iPad.
- Windows App and other RDP clients can only watch or control. If the Mac allows pointing things out at most, they watch.

**In 0.0.15:**
- **A remote app leaves the remote Mac alone.** What you click, type and scroll in an app's window goes straight to that app. The remote Mac's pointer stays where it is, the app in use there stays in front, and its windows keep their order, so somebody can go on working at it.
- That Mac's pointer is still used for a moment for Look Up, and for drag and drop on macOS 15 and 26. System Settings, LibreOffice, and apps made with Tk or GTK 3 use it all the time.
- If another app takes no notice of your clicks, choose **Use That Mac's Own Pointer** in its Dock icon's menu, on your Mac. **With This Mac's Pointer**, in macrdp's menu on the remote Mac, does the same for every app. [How it works](https://github.com/0rg4n1z4t10n/macrdp/blob/master/docs/remote-apps.md).
- **Covered windows keep updating.** In tests on a busy Mac, about 1 in 50 windows stopped updating when another one covered it there. macrdp now wakes them.

**Known in 0.0.15:**
- Tested on GitHub's virtual Macs only: not yet with two people at one Mac, several displays, a real trackpad, Firefox or Electron apps.
- Now and then a remote app's window comes in front of the others on the remote Mac for a moment before macrdp puts it back.
- In System Settings on macOS 26, the first clicks in a pane that has just opened can get lost, whichever way they are sent. Wait a few seconds and click again.
- On macOS 27, tooltips in a remote app often don't come.
- In an app that was open before macrdp started, buttons may not light up under the pointer and tooltips may not come, though clicks work.

**In 0.0.14:**
- **macrdp Viewer streams by UDP.** On a network that loses packets, such as Wi-Fi, a lost packet no longer holds up the pictures behind it: most are repaired without asking for them again. In tests that lost 3% of the packets, 95% of the pictures arrived within 31 ms instead of 365, and the longest freeze was 0.14 seconds instead of 0.94. On a network that loses nothing it is as quick as before.
- It is encrypted, for the whole screen and for single apps, and there is nothing to set up. Where UDP is blocked, macrdp Viewer goes on by TCP. The latency display in macrdp Viewer says which one is in use, and **macrdp Viewer's Network** in macrdp's Picture and Speed menu can keep it to TCP.
- Both sides need this version; with an older one on either side it stays on TCP. If a firewall stands between them, let port 3399 through for UDP as well as TCP. [How it works, and every measurement](https://github.com/0rg4n1z4t10n/macrdp/blob/master/docs/viewer-transport.md).

**Known since 0.0.14:**
- UDP was measured on GitHub's virtual Macs with made-up networks, not yet between two real Macs, on an iPhone or iPad, or on real Wi-Fi.
- On a link that can carry less than the picture needs (30 Mbit/s in the test), TCP was slightly smoother.

**In 0.0.13:**
- **Trackpad and Magic Mouse gestures** in macrdp Viewer, for the whole screen and for single apps: pinch, turn, smart zoom, swipes between pages and Look Up. On an iPhone or iPad, pinch and turn with two fingers, and double-tap with two for smart zoom.
- **Swipes for Spaces, Mission Control, App Exposé, Show Desktop, and Launchpad or Apps** go to the remote Mac while macrdp Viewer is in full screen; a setting makes them always the remote Mac's, or always your own. On a Mac, macrdp Viewer has to be allowed under System Settings > Privacy & Security > Accessibility for it. On an iPhone or iPad, swipe with three fingers. Single apps leave these swipes to your own Mac.
- Both sides need this version. RDP has no gestures, so Windows App doesn't send any. [Every gesture, and how to do it](https://github.com/0rg4n1z4t10n/macrdp/blob/master/docs/viewer.md#trackpad-and-magic-mouse-gestures).
- The gestures have been tested on GitHub's virtual Macs with macOS 15, 26 and 27, not yet on a real trackpad or Magic Mouse, nor on an iPhone or iPad.
- A force click looks up what is under the pointer, whatever else the app has for one.

**In 0.0.12:**
- **Remote apps:** macrdp Viewer for Mac can show single apps of a remote Mac, each window as a window of its own on yours, with the app's icon in your Dock and its menu bar at the top of your screen. Windows move and resize, menus, sheets and dialogs open where they belong, the clipboard goes both ways and the app's sound plays. Under **Show** in macrdp Viewer, choose **Single apps, in windows of their own**; the whole screen in one window stays as it was. The remote Mac needs this version of macrdp. [How to use it, and what still gives it away](https://github.com/0rg4n1z4t10n/macrdp/blob/master/docs/remote-apps.md).
- **Screen for Apps Opened from macrdp Viewer,** in the Picture and Speed menu: puts such apps on a virtual screen of your screen's size and sharpness, for a remote Mac with a smaller display or none.

**In 0.0.11:**
- **macrdp-mcp**, for AI agents: an MCP server that connects Claude Code (or any MCP client) to Macs running macrdp, so an agent can work them on its own. It finds Macs nearby, signs in, takes lossless screenshots of any display, clicks, drags, scrolls, types and presses key combinations, reads and sets the clipboard (text and pictures), copies files both ways, waits for the screen to change or settle, finds and clicks text on screen, reads and works apps' accessibility trees, and opens apps and URLs, with several sessions at once. Install `macrdp-mcp-0.0.11.pkg` (unsigned) on the agent's Mac, store each Mac's password once with `macrdp-mcp set-password HOST USER`, then `claude mcp add macrdp -- /usr/local/bin/macrdp-mcp`. [Setup and the list of tools](https://github.com/0rg4n1z4t10n/macrdp/blob/master/docs/mcp.md).
- The Macs being controlled need this version of macrdp for screenshots, the clipboard, files, the accessibility tree and opening apps; older ones give agents the picture, keyboard and mouse only.

**In 0.0.10:**
- **macrdp Viewer**, a client of macrdp's own for iPhone, iPad and Mac: `macrdp-viewer-0.0.10.dmg` for the Mac, `macrdp-viewer-0.0.10.ipa` for iPhone and iPad (unsigned: sign it with your Apple Developer account). It gets HEVC from the Mac's low-latency hardware encoder, in full colour (4:4:4) where the devices can, over macrdp's own protocol on port 3399, finds Macs running macrdp by itself, and shows its latency, frame rate and bit rate as it runs. RDP clients work as before. [How to use it and compare it with Windows App](https://github.com/0rg4n1z4t10n/macrdp/blob/master/docs/viewer.md).
- **Show the Latency Clock** in the menu: the time to the millisecond, to photograph beside any client (Windows App, Screen Sharing, macrdp Viewer) and read the latency off the two clocks; macrdp Viewer also reads it from the picture by itself.

**In 0.0.9:**
- **Network Transport (Experimental)** in the Picture and Speed menu. UDP sends the picture over RDP's own UDP transport, the way Windows' RDP server does on a local network, when the client offers it; if UDP can't start, the session stays on TCP. The log says "UDP transport: ready" when the picture moves to UDP, and reports the round trip. It is off (TCP only) by default until it has been tried with Windows App.
- **Test the Video Encoder** in the menu: about a minute of H.264 and HEVC encoding on this Mac's own video encoder, with the timings written to the log. GitHub's test Macs are virtual and can't measure this.
- macrdp now ships with FreeRDP 3.35.0, built with UDP support, instead of Homebrew's build.

**In 0.0.8:**
- A Picture and Speed menu, so you can try every setting that changes latency, sharpness or frame rate yourself, without a new build. Each change applies to the next connection, and the log lists the settings at the start of every session.
  - **Retina:** off draws the resized Mac screen at 1x, as 0.0.6 did. Less work for the Mac; softer on the Mac's own screen.
  - **Picture size:** Automatic, the client's size, or twice the client's size (sharp text on any client that stretches the picture, when Retina is on).
  - **Capture:** ScreenCaptureKit or the older CGDisplayStream (no sound), and ScreenCaptureKit's detail and buffer count.
  - **Codec:** Automatic, H.264, H.264 Full Colour (AVC444) or RemoteFX Progressive.
  - **Once the screen is still:** the exact pixels (new, lossless), full detail, or nothing; and how long to wait first.
  - **Detail while moving, frame rate, frames queued, frames sent ahead of the client, and H.264 bitrate.**
- New default once the screen is still: whatever changed is sent again losslessly (Planar), so a still picture on the client is pixel for pixel the Mac's. This works with H.264 too.
- The same settings work from the command line: `--set retina=off`, and so on (`macrdp --help` lists them).
- The log no longer reports a frozen picture while a resize briefly stops capture.

**In 0.0.7:** the picture no longer freezes when Windows App pauses frame acknowledgements, and the Mac's screen stays HiDPI when macrdp resizes it to the client's window.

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
