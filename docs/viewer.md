# macrdp Viewer, and comparing it with Windows App

macrdp Viewer is a client written for macrdp alone, for iPhone, iPad and Mac.
Where Windows App on iPhone gets RemoteFX Progressive over RDP, the viewer
gets HEVC from the Mac's low-latency hardware encoder: in full colour (4:4:4)
when the Mac's encoder and the device's decoder can, else HEVC 4:2:0, else
H.264. It falls back by itself when a device can't decode 4:4:4 fast enough.

## Install

From the [release](https://github.com/0rg4n1z4t10n/macrdp/releases), next to
the macrdp DMG:

- **Mac:** `macrdp-viewer-VERSION.dmg`. Drag macrdp Viewer to Applications.
  It is signed ad hoc, so the first launch needs System Settings > Privacy &
  Security > Open Anyway.
- **iPhone and iPad:** `macrdp-viewer-VERSION.ipa`, unsigned. Sign it with
  your Apple Developer account, as you do your other apps, then install it.
  The bundle identifier is `io.github.t0rr3sp3dr0.macrdp.viewer`; change it
  if your signing needs one of your own.

Update macrdp on the Mac being controlled to the same version: the viewer
connects to macrdp's port 3399, TCP and UDP, beside RDP's 3389. Without UDP it
works too, but a lossy Wi-Fi shows more; the numbers at the top left say which
of the two is in use. To compare them, switch Picture and Speed > macrdp
Viewer's Network in macrdp's menu to TCP Only and connect again.

## Use

The viewer lists the Macs running macrdp nearby; pick one (or type an
address), sign in with the Mac's user name and password, and connect. Without
the password, the person at that Mac can let you in: see [asking.md](asking.md).

- **Mac:** the keyboard, mouse and trackpad work as on the Mac itself
  (Command shortcuts go to the remote Mac; trackpad scrolling keeps its
  momentum). The pointer is drawn locally, in the remote Mac's shape.
- **iPhone and iPad:** the screen is a trackpad. Drag one finger to move the
  pointer, tap to click, tap with two fingers to right-click, drag two
  fingers to scroll, touch and hold then drag to drag. Pinch, turn and swipe
  as below. The buttons at the
  bottom right show the keyboard, send Escape, copy the numbers, and
  disconnect. An iPad's mouse or trackpad moves the pointer directly.

### Watch, or point things out, without taking over

Choose **Start by** before you connect, or change it at any time while you are
connected: with the first button in the window's toolbar on a Mac, with the
first of the buttons at the bottom right on an iPhone or iPad.

- **Control:** you work the Mac, as before.
- **Point Things Out:** the person at the Mac keeps their pointer and keyboard,
  and sees a second pointer in a colour of its own, with your name on it. Click,
  or press and hold, to put a ring around something. Drag to draw; the lines
  fade four seconds after you let go. Nothing else that you do reaches the Mac.
- **Only Watch:** you see the screen and the Mac's own pointer. Nothing that you
  do reaches the Mac.

Both ends hold to it: the viewer sends nothing, and macrdp takes nothing. For an
app in windows of its own, the choice is in its Dock icon's menu.

**On the Mac being controlled,** macrdp's menu has **People Who Connect May**:
Control This Mac, Point Things Out or Only Watch. It holds for macrdp Viewer,
Windows App and every other client, whatever they ask for, and applies at once.
Under it is a line for each connection, to let one of them do more or less than
the others. With Windows App and other RDP clients, Point Things Out is the same
as Only Watch: they have no way to show where they point.

macrdp has to be 0.0.16 or later on the remote Mac to point things out. With an
older one Only Watch works, but you don't see that Mac's pointer.

### Trackpad and Magic Mouse gestures

macrdp on the remote Mac has to be as new as the viewer. RDP has no gestures,
so Windows App doesn't send any.

| Gesture | On a Mac | On an iPhone or iPad |
| --- | --- | --- |
| Pinch to zoom, turn | the same | two fingers |
| Smart zoom | double tap with two fingers (trackpad), one (Magic Mouse) | double tap with two fingers |
| Previous and next page | two or three fingers to the side; one on a Magic Mouse | two fingers to the side |
| Force click, Look Up | press harder; tap with three fingers | |
| Between spaces | the same | three fingers to the side |
| Mission Control, App Exposé | the same | three fingers up, down |
| Launchpad or Apps, Show Desktop | thumb and three fingers | |

What a gesture does is up to the remote Mac's own Trackpad settings: App
Exposé's swipe, for one, is off until you switch it on there. As on any Mac,
gestures go to the app in front. A force click looks up what is under the
pointer, whatever else the app has for one.

**Swipes for the whole Mac** (the last three rows) are normally taken by the
Mac in front of you. When you connect, and in the window's toolbar, you choose
who gets them: the remote Mac while the viewer is in full screen (as it
comes), the remote Mac whenever the pointer is in its window, or this Mac. To
take them, macrdp Viewer has to be allowed under System Settings > Privacy &
Security > Accessibility on your own Mac; it asks when you press Allow. In
full screen, move the pointer to the top edge for the toolbar.

Single apps, in windows of their own, get every gesture but those: Spaces and
Mission Control stay your own Mac's.

The numbers at the top left (switch them off before connecting, under
Picture) are for each second:

- the latency from macrdp capturing a picture to the viewer decoding it,
  median and 95th percentile, on the Mac's clock (synchronised with pings);
- frames per second, bit rate, video format;
- how that splits into encoding, the network and decoding, and the ping;
- **clock**, when macrdp shows the latency clock: the latency from the Mac's
  screen itself to the viewer, read from the picture (see below).

Showing a picture takes up to one more screen refresh after decoding (about
8 ms at 120 Hz, 17 ms at 60 Hz), on the viewer as on any client.

## Comparing it with Windows App

Everything below runs on the Mac being controlled (with macrdp) and the
iPhone or Mac you connect from. Use the same network for both clients, and
the same picture size if you can (Windows App's resolution settings).

1. On the Mac being controlled, open macrdp's menu and choose
   **Show the Latency Clock**. A window shows the time to the millisecond, a
   green square that moves every 60th of a second, and a patch of one-pixel
   red and blue lines. A strip of black and white squares appears at the
   screen's top-left corner: it carries the same time for the viewer to read.
2. **macrdp Viewer:** connect. The numbers show **clock: screen to here**,
   the latency from the Mac's screen to decoded on the iPhone, measured on
   every picture. Tap the clipboard button (Copy the Numbers on the Mac) to
   copy the last minute's figures.
3. **Both clients, the same way:** put the iPhone next to the Mac's screen,
   both showing the clock window, and take photos (or a slow-motion video,
   which gives many readings at once). In each photo, the Mac's time minus
   the iPhone's time is the whole latency, glass to glass, including the
   iPhone's own display. Take ten or so and use the median. Do this once
   connected with Windows App and once with macrdp Viewer.
4. **Frame rate:** in a slow-motion video, the green square should step
   through every position; jumps of two or more mean skipped pictures.
   macrdp's log (menu > Show Log) also has a line every few seconds per
   session: `sent N fps` for Windows App, `viewer …: N fps captured, N sent`
   for the viewer.
5. **Picture quality:** look at text and the red and blue lines. With full
   colour (macrdp Viewer's HEVC 4:4:4, or AVC444 for clients that take it)
   the lines stay red and blue; with 4:2:0 they blend into purple.
   Windows App on iPhone gets RemoteFX Progressive, which is full colour
   once the screen is still and softer while it moves.

Things that change the result: Wi-Fi versus Ethernet on the Mac being
controlled, the picture size (Picture > Size in the viewer; Windows App's
display settings), and frames per second (the viewer can ask for 120 on a
120 Hz iPhone; the Mac's screen refresh caps what macrdp can capture).

## What CI measures

CI starts macrdp on GitHub's macOS virtual machines and runs `macrdp-bench`,
the viewer without its window, on the same machine: it checks the picture,
each video format, the pointer, a wrong password, and reading the latency
clock, and prints the latency by timestamps and by pixels (a square that
changes colour every 8 ms, drawn by `capturebench`). Those machines have no
GPU of their own, so real hardware should do better.
