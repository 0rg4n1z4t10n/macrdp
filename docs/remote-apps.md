# Remote apps: an app of another Mac in windows of its own

macrdp Viewer for Mac can show single apps of a remote Mac instead of its
whole screen. Each of the app's windows is a window on your Mac, and the app
has its own Dock icon, place in the app switcher and menu bar. The app itself
runs on the remote Mac, with that Mac's files. This is what RemoteApp does in
RDP for Windows apps, and Coherence in Parallels.

The whole screen in one window works as before, from the same app: you choose
when you connect.

## Use

1. On the remote Mac, run macrdp (this version or later) with Screen
   Recording and Accessibility on: see [testing-on-a-mac.md](testing-on-a-mac.md).
   Remote apps need both.
2. On your Mac, open macrdp Viewer. Pick the remote Mac or type its address,
   and fill in its user name and password.
3. Under **Show**, choose **Single apps, in windows of their own**, and
   connect.
4. Click an app. It opens on the remote Mac if it isn't open yet, and its
   windows appear on yours. The first time, macOS asks whether the app may
   find devices on your local network: allow it, since that is how it reaches
   the remote Mac. It asks once for each app.

macrdp Viewer can be closed after that; the apps stay. To have an app at
hand, keep it in the Dock (its Dock icon's menu, Options, Keep in Dock): it
opens without the viewer.

Quitting the app (Command-Q or its menu) quits it on the remote Mac. To leave
it running there, choose **Disconnect** in its Dock icon's menu.

**Screen for Apps Opened from macrdp Viewer**, in macrdp's menu under Picture
and Speed on the remote Mac, puts the apps' windows on a virtual screen of
your screen's size and sharpness while you are connected. Use it when the
remote Mac has no display, a smaller one, or one that is not Retina while
yours is.

## What works

Each window is captured on its own, so it is whole even when other windows
cover it on the remote Mac, and it is where you put it on yours.

- **Windows:** their own title bar, buttons, rounded corners and shadow;
  moving, resizing, minimising, zooming, full screen and closing; tabs.
- **What belongs to a window:** menus, pop-up buttons, sheets, popovers,
  tooltips, and open and save panels.
- **The app:** its icon in the Dock and app switcher, its menu bar at the top
  of your screen, its sound, its pointers. Its windows look inactive when you
  use another app.
- **The clipboard,** both ways: text, styled text, pictures and whatever else
  apps copy, up to 12 MB. Not files.
- **Keyboard, mouse and trackpad:** shortcuts go to the app, scrolling is
  smooth and works over windows that aren't in front. Pinches, turns, smart
  zoom, page swipes and Look Up go to the app in use, as on any Mac. Swipes
  for Spaces and Mission Control stay your own Mac's.

## What gives it away, or doesn't work

- **Files are the remote Mac's.** Open and save panels show its folders.
  Dragging files, or anything else, between a remote window and a local one
  doesn't work, nor does copying files.
- **While you resize a window,** its contents follow its edge a few frames
  behind.
- **The keyboard layout is the remote Mac's.** Use the same one on both.
- **Windows of other programs aren't shown:** macOS's permission questions,
  notifications, Spotlight, and an app's icons at the right of the menu bar.
  Connect to the whole screen for those.
- **The remote Mac has to be on,** signed in and unlocked. It plays the
  app's sound too, and shows macOS's screen recording mark in its menu bar.
- **Some apps need the remote Mac's pointer,** and so does dragging something
  from one place to another: see below.
- **A window is no larger than the remote Mac's screen.** The app's own
  screen, above, makes that your screen's size.
- **Mac only.** macrdp Viewer for iPhone and iPad shows the whole screen.

## The remote Mac's pointer is left alone

What you click and type here goes straight to the app, past the remote Mac's
pointer. That pointer stays where it is, the app in use there stays in front,
and what is typed there still goes to it. Somebody can work at that Mac, or
use another remote app of it, at the same time.

macrdp uses that Mac's own pointer, and brings the app to the front there, in
four cases. After the first two, the pointer and the app that was in front go
back at once.

- **Drag and drop,** such as a file into a folder, on macOS 15 and 26: macOS
  runs it by its own pointer. On macOS 27 it needs none.
- **Look Up,** by a tap of three fingers: macOS looks up the word at its own
  pointer.
- **Apps that follow the pointer itself:** those made with Tk or GTK 3, and
  LibreOffice. macrdp knows them by what they load. Games may be among them,
  and other apps that nobody has tried.
- **System Settings:** its panes are drawn by other programs. On macOS 26 one that
  has just come can lose the first clicks: past the pointer 3 of 4 in the
  tests, and with the pointer 2 of 4.

While a menu or an open or save panel is open, macOS sends what is typed at
the remote Mac to it, as it always does.

In an app that was open there before macrdp started, buttons may not light up
under your pointer and tooltips may not come, though clicks work. Quit the app
and open it again, or have macrdp start when you sign in. On macOS 27 tooltips
often don't come in any app; in the tests they were rare with that Mac's own
pointer too.

If an app takes no notice of your clicks, open its Dock icon's menu here and
choose **Use That Mac's Own Pointer**. It is remembered for that app, and turned
off there it leaves the pointer alone in System Settings too. For all
apps, choose **With This Mac's Pointer** under **Mouse and Keyboard for Apps Opened
from macrdp Viewer**, in macrdp's menu on the remote Mac.

macOS offers no public way to do this, so macrdp uses private ones, which a
new version of macOS can change.

## Only watching, or pointing things out

The Dock icon's menu of a remote app has **Control**, **Point Things Out** and
**Only Watch**; see [viewer.md](viewer.md#watch-or-point-things-out-without-taking-over).
What is different for single apps:

- Without control you can't open an app: it has to be open on the remote Mac.
  Quitting it on your Mac leaves it open there.
- Its windows keep the size they have there. You can still move them on your
  screen: by any part while watching, by the title bar while pointing things out.
- What you point out shows on the remote Mac where that window is in sight. Where
  another window covers it, or on a screen of the app's own, nobody would see it,
  so nothing is shown.
- The clipboard isn't shared.

## How fast it is

Measured on GitHub's test Macs, which are virtual machines without a screen,
with macrdp and the viewer on the same Mac, so without a network. Real Macs
should do better, and a cable or good Wi-Fi adds a millisecond or a few. The
times end when the picture is decoded; your screen then shows it at its next
refresh.

| From | To | A quiet Mac | The busiest one |
| --- | --- | --- | --- |
| the app draws | its picture here, one window | 17 ms | 91 ms |
| the same, two windows at once | | 22 ms | 88 ms |
| a key typed here in TextEdit | the letter here | 17 ms | 60 ms |
| a turn of the wheel here in Finder | the list moved here | 30 ms | 0.8 s |
| a click here | the menu here | 56 to 150 ms | 0.35 s |
| an edge dragged here | the contents at that size | 40 ms | 0.4 s |

Those are medians of runs on macOS 15 and 26. The spread is the test Macs'
own: when macOS indexes or updates something in the background there, all of it
slows down, on macOS 26 most of all. No real Mac has been measured yet.

## Why not RDP's RemoteApp

RDP has this built in (RemoteApp, or RAIL), and Windows App and Windows'
Remote Desktop Connection can show such windows, so macrdp could offer Mac
apps to them too. It isn't in this version:

- Those clients resize a window only when you let go of its edge, have no
  place for a Mac app's menu bar, and don't take HEVC, so an app would never
  pass for a local one.
- It is a lot of code: Microsoft's own server for Linux apps (WSLg) needs
  about 10,000 lines for it on top of FreeRDP.
- Nothing says that Microsoft's clients accept it from a Mac. Windows App for
  iPhone and iPad doesn't show single apps at all.

None of that was tried, only read about. If Mac apps on a Windows PC are
wanted, the next step is one window shown in Windows' Remote Desktop
Connection.

## How it is tested

`tools/remoteapps/ci.sh` runs on GitHub's Macs on every push to master. It
opens a test app through macrdp as macrdp Viewer does and checks what the app
saw: clicks, drags, scrolling and typing, on covered windows too; resizing;
context menus, pop-up buttons, popovers, sheets and tooltips; the menu bar;
several windows; the clipboard; hovering, sliders, drag and drop; and how long
pictures take. After each part it checks that the pointer, the app in front and
the order of the windows there are as they were. The Remote apps workflow also
works TextEdit, Safari, Finder, System Settings and Notes, looks at macrdp
Viewer's own windows, and does it all again on a screen of the app's own and
with that Mac's pointer in use.

`tools/background` measures what an app does with each kind of event sent
straight to it, in AppKit, SwiftUI, Safari, Chrome and System Settings. A new
macOS is best tried there first.

`viewerhost`, which the first builds, is macrdp's side alone, without RDP or
FreeRDP, for another program that needs to show a Mac's apps; the messages are in
[viewer-protocol.md](viewer-protocol.md).
