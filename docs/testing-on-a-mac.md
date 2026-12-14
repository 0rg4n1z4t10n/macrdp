# Trying macrdp on a real Mac

CI runs on virtual Macs with no GPU display and no network between client and
server, so it cannot say whether macrdp feels like Windows RDP on a real LAN.
This is the test that can.

## 1. Build and start the server (on the Mac)

```sh
brew install cmake freerdp
git clone https://github.com/t0rr3sp3dr0/macrdp && cd macrdp
cmake -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build -j
./build/macrdp --virtual-display --verbose --stats /tmp/macrdp-frames.csv
```

The first run asks for two permissions in System Settings > Privacy & Security:
**Screen & System Audio Recording** and **Accessibility**, for the terminal you run it from.
Start it again after granting them.

Sign in with the Mac account's short name and password. For NLA, which Windows'
own client prefers, use a separate password instead:

```sh
MACRDP_PASSWORD='something long' ./build/macrdp --auth password --nla --virtual-display --verbose
```

## 2. Connect (from another computer on the same network)

- **Windows:** Remote Desktop Connection (`mstsc`), computer = the Mac's IP address.
  Accept the certificate warning (macrdp makes its own certificate).
- **Mac:** Windows App (formerly Microsoft Remote Desktop) from the App Store.
- **Linux:** `xfreerdp3 /v:IP /u:USER /dynamic-resolution /gfx:avc420`.

Try `--avc444` too if text in colour looks soft; it doubles the encoder work.

## 3. What to compare with Windows RDP and Apple's Screen Sharing

Do each with macrdp, then with Windows RDP to a Windows PC on the same network,
and, if you like, with Screen Sharing in High Performance mode:

1. **Typing:** type fast in TextEdit. Does each letter appear at once?
2. **Scrolling:** scroll a long web page quickly with a trackpad. Smooth, or jumpy?
3. **Dragging:** drag a window around in circles. Does it follow the pointer?
4. **Video:** play a YouTube video full screen. Smooth? How long until it is sharp?
5. **Resizing:** resize the client window. How long until the Mac's screen matches?
6. **Many changes:** Mission Control, then switching Spaces.

## 4. What to send back

- Which of the six lagged or stuttered, and how it compared with Windows RDP.
- The server's log lines that start with `sent` (frames per second, encode time,
  and the time until the client acknowledged each frame) during the worst moment.
- The Mac model, macOS version, client app, and whether the network was wired or Wi-Fi.

For a precise latency figure, film both screens side by side with a phone's slow-motion
camera while typing, and count frames between the key press showing on each.
