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
   windows appear on yours.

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
