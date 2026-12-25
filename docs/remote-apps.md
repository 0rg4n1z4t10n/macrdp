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
- **A short sound after a long silence** can get lost. The next one plays.
- **While you resize a window,** its contents follow its edge a few frames
  behind.
- **The keyboard layout is the remote Mac's.** Use the same one on both.
- **Windows of other programs aren't shown:** macOS's permission questions,
  notifications, Spotlight, and an app's icons at the right of the menu bar.
  Connect to the whole screen for those.
- **The remote Mac is really being used:** its pointer moves, it plays the
  sound too, and macOS shows its screen recording mark in its menu bar. It has
  to be on, signed in and unlocked.
- **A window is no larger than the remote Mac's screen.** The app's own
  screen, above, makes that your screen's size.
- **Mac only.** macrdp Viewer for iPhone and iPad shows the whole screen.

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
several windows; the clipboard; and how long pictures take. The Remote apps
workflow also works TextEdit, Safari, Finder, System Settings and Notes, looks
at macrdp Viewer's own windows, and does it all again on a screen of the app's
own. `viewerhost` there is macrdp's side alone, without RDP or FreeRDP, for
another program that needs to show a Mac's apps; the messages are in
[viewer-protocol.md](viewer-protocol.md).
