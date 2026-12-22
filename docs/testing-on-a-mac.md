# Trying macrdp on a real Mac

CI runs on virtual Macs with the client and server on the same machine, so it
cannot say whether macrdp feels like Windows RDP on a real network. This test can.
Nothing needs building: download the app from the
[Releases page](https://github.com/0rg4n1z4t10n/macrdp/releases).

It needs a Mac with Apple silicon and macOS 15 or later.

## 1. Install

1. Download `macrdp-<version>.dmg` from the newest release and open it.
2. Drag **macrdp** onto **Applications**.

## 2. First launch: what macOS will ask

macrdp is signed ad hoc, not with an Apple Developer ID, and not notarized, so
macOS asks a few extra questions the first time.

1. **"macrdp" Not Opened.** Double-click macrdp in Applications. macOS says Apple
   could not verify it. Click **Done** (not Move to Trash). Open **System Settings >
   Privacy & Security**, scroll down to the message about macrdp, click **Open Anyway**,
   and confirm with your password or Touch ID. Then open macrdp again and click **Open**.
2. **Screen & System Audio Recording.** macOS asks whether macrdp may record the
   screen and audio. Click **Open System Settings** and turn macrdp on. macOS may ask
   to quit and reopen it: click **Quit & Reopen**.
3. **Accessibility.** macOS asks whether macrdp may control the computer, which is how
   the client's keyboard and mouse reach the Mac. Click **Open System Settings** and
   turn macrdp on.
4. **Incoming connections.** If the macOS firewall is on, it asks whether macrdp may
   accept incoming network connections. Click **Allow**.

macrdp then shows a screen icon in the menu bar. While a permission is missing the icon
is a warning sign, and the menu says at the top which permission is off and what that
breaks; after turning on Screen Recording, choose **Then reopen macrdp** in that menu. Its menu shows the address to
connect to and whether both permissions are on. It needs no window and keeps
running until you choose **Quit macrdp**.

Each new version of the app is signed afresh, so macOS may ask for the two
permissions again after an update. If macrdp shows as on in System Settings but
the menu says it is not allowed, choose **Already on? Clear macrdp's old permissions and
ask again…** in macrdp's menu, turn macrdp on in both lists when macOS asks, and click
**Reopen macrdp**. (By hand: remove macrdp from each list with **−** and add it again.)

## 3. Connect from another computer on the same network

Use the address from macrdp's menu, your Mac's short user name (also in the
menu) and your Mac password.

- **Windows:** Remote Desktop Connection (`mstsc`). Type the address, connect, and
  accept the certificate warning (macrdp makes its own certificate). If Windows
  insists on Network Level Authentication, see the last section.
- **Mac:** Windows App (formerly Microsoft Remote Desktop) from the App Store.
- **iPhone, iPad, Android:** Windows App. Add a user account with your Mac's short user
  name and password to the PC; without a user name macrdp turns the connection away.
  These apps have no H.264 decoder, so macrdp sends RemoteFX Progressive to them instead, which
  costs the Mac more processor time and the network more bandwidth.
- **Linux:** `xfreerdp3 /v:ADDRESS /u:USER /dynamic-resolution /gfx:avc420`.

macrdp scales the Mac's screen down to the size the client asks for (never up). Phones
and tablets get twice the pixels they ask for, so text stays sharp on their screens. If
the client's window has another shape than the Mac's screen (a phone held upright), the
Mac's screen is centred between black bars, and macrdp follows the client when it
rotates or resizes.

Two settings in macrdp's menu apply to the next connection:

- **Resize the Mac's Screen to the Client Window:** gives the session a screen the size
  of the client's window, which follows the window when you resize it. The Mac's own
  screen mirrors it while you are connected and goes back when you disconnect.
- **Full Colour Detail (AVC444):** sharper coloured text, for clients that support it,
  at about twice the encoding work.

## 4. What to compare with Windows RDP and Apple's Screen Sharing

Do each with macrdp, then with Windows RDP to a Windows PC on the same network,
and, if you like, with Screen Sharing in High Performance mode:

1. **Typing:** type fast in TextEdit. Does each letter appear at once?
2. **Scrolling:** scroll a long web page quickly with a trackpad. Smooth, or jumpy?
3. **Dragging:** drag a window around in circles. Does it follow the pointer?
4. **Video:** play a YouTube video full screen. Smooth? How long until it is sharp?
5. **Resizing:** with the resize setting on, resize the client window. How long
   until the Mac's screen matches?
6. **Many changes:** Mission Control, then switching Spaces.

## 5. What to send back

- Which of the six lagged or stuttered, and how it compared with Windows RDP.
- macrdp's log (menu > **Show Log**), or at least its lines containing `sent`
  (frames per second, encode time, and the time until the client acknowledged each
  frame) from the worst moment.
- The Mac model, macOS version, client app, and whether the network was wired or Wi-Fi.

For a precise latency figure, film both screens side by side with a phone's slow-motion
camera while typing, and count frames between the key press showing on each.

## Network Level Authentication

Windows' client prefers Network Level Authentication (NLA). macrdp supports it only
with a separate password for now, because NLA needs a hash of the password that
macOS does not keep for its own accounts. That mode needs the Terminal:

```sh
MACRDP_PASSWORD='something long' /Applications/macrdp.app/Contents/MacOS/macrdp --auth password --nla
```

Quit the menu bar app first, since both use port 3389. Without NLA, Windows'
Remote Desktop Connection still connects after its certificate warning.
