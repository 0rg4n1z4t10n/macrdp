# macrdp-mcp: AI agents on Macs running macrdp

`macrdp-mcp` is an [MCP](https://modelcontextprotocol.io) server that is a macrdp
client. An AI agent (Claude Code, Claude Desktop, or any MCP client) uses it to
find Macs running macrdp, sign in, look at their screens and work them with
the keyboard and mouse on its own, as a person at the Mac would, along with
the clipboard, files, the accessibility tree and opening apps.

It runs on the agent's Mac and connects to macrdp's viewer protocol (port 3399,
TLS), the same way macrdp Viewer does.

## Install

1. On each Mac to be controlled: macrdp 0.0.11 or later (earlier ones work
   with screenshots from the video stream, the streamed display and the keyboard
   and mouse only).
2. On the agent's Mac: open `macrdp-mcp-VERSION.pkg` from the
   [release](https://github.com/0rg4n1z4t10n/macrdp/releases). It installs
   `/usr/local/bin/macrdp-mcp`. The package is unsigned: sign it with your
   Developer ID Installer certificate (`productsign`), or open it with
   right-click > Open.
3. Store each Mac's password in the agent Mac's Keychain once, so agents
   never see it:

   ```
   macrdp-mcp set-password studio.local pedro
   ```

4. Add it to Claude Code:

   ```
   claude mcp add macrdp -- /usr/local/bin/macrdp-mcp
   ```

   Any other MCP client: the command is `/usr/local/bin/macrdp-mcp`, over stdio.

Then ask the agent, for example: "Connect to studio.local with macrdp, open
TextEdit and write a haiku in it."

## Passwords and settings

`connect` takes the password from its `password` argument, else the Keychain
(service `macrdp`, account `USER@HOST`, as `set-password` stores it), else the
`MACRDP_PASSWORD` environment variable. The user name is the `user` argument,
else the settings file, else `MACRDP_USER`, else the agent Mac's own user name.

Optional settings, in `~/Library/Application Support/macrdp-mcp/config.json`:

```json
{
  "user": "pedro",
  "hosts": {
    "studio": { "host": "192.168.1.20", "port": 3399, "user": "pedro" }
  }
}
```

The certificate of each Mac is remembered the first time (in macrdp-mcp's own
preferences, `~/Library/Preferences/macrdp-mcp.plist`), and a changed one is
refused unless `connect` is given `trust_new_certificate`.

## Tools

| Tool | What it does |
| --- | --- |
| `list_hosts` | Macs running macrdp nearby (Bonjour), and the saved hosts |
| `connect`, `disconnect`, `list_sessions` | Sessions; several can be open at once (pass `session` then) |
| `get_screen_state` | The app in front, the windows and their frames, the pointer, the displays, whether the screen is locked |
| `screenshot` | A lossless screenshot of any display or region, scaled to fit 1280x800 by default (or full resolution), PNG or JPEG, or saved to a file |
| `move_mouse`, `click`, `mouse_button`, `drag`, `scroll` | The pointer: any button, double and triple clicks, modifiers held, drags, trackpad scrolling |
| `type_text`, `press_keys`, `hold_keys` | Typing (Unicode, or key by key on a US layout), combinations like `cmd+shift+t`, keys held |
| `clipboard_get`, `clipboard_set` | Text and pictures, both ways |
| `upload_file`, `download_file`, `list_remote_files` | Files of any size, both ways |
| `wait_for_change`, `wait_for_idle` | Waiting for the screen, from the video stream (no polling) |
| `read_screen_text`, `find_text`, `click_text`, `wait_for_text` | The screen's text, read with Vision on the agent's Mac |
| `ui_tree`, `ui_action` | An app's accessibility tree, and pressing, focusing or setting its elements |
| `open` | Apps, files, folders and URLs |

Coordinates: the pointer tools take the pixel coordinates of the latest
`screenshot` of that display, so an agent can click what it sees. `space:
"points"` takes the display's own points instead (what `find_text` and
`read_screen_text` report), and `space: "global"` takes macOS global points
(what `ui_tree` and `get_screen_state` report). Actions take
`screenshot_after: true` to wait for the screen to settle and return a
screenshot.

## When the Mac lets others only watch

macrdp's menu on the controlled Mac has **People Who Connect May**. While it says
Only Watch or Point Things Out, an agent can take screenshots and read the screen's
state and the accessibility tree. Input, the clipboard, files and opening things
fail with an error that says why. It can be changed at any time, for one
connection too; the agent's is called macrdp-mcp there.

## What macrdp needs on the controlled Mac

Screen Recording and Accessibility, as for any client. The accessibility tree
needs Accessibility too. File and clipboard requests act as the signed-in
user, the one macrdp runs as: an agent can do what that user can do at the
keyboard.

## How it works

macrdp-mcp is built from `mcp/` and the viewer's shared client code
(`viewer/Core`), by `tools/build-mcp.sh`. It keeps a video stream open (HEVC
or H.264, 30 fps by default) to see when the screen changes, and sends
requests over the same connection for the rest: lossless screenshots with
ScreenCaptureKit, the clipboard, files, the screen's state, the accessibility
tree, opening apps and the pointer on any display. Those are in
[viewer-protocol.md](viewer-protocol.md#requests) and `server/agent.m`.

Before every release, CI tests it end to end on GitHub's Macs against a real macrdp
(`tools/mcp_test.py`, with a test window from `tools/mcp-testapp.swift`):
every tool, the clipboard both ways, a 9 MB file both ways, two sessions at
once and a wrong password. Those machines have one display, so the pointer
on a second display is untested there.
