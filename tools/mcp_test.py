#!/usr/bin/env python3
"""End-to-end test of macrdp-mcp against a real macrdp on this Mac (CI).

    tools/mcp_test.py MCP_BINARY PORT TESTAPP OUTDIR

It speaks MCP to macrdp-mcp over stdio as an agent's client would, works
tools/mcp-testapp.swift's window through it, and checks what the window
logged (/tmp/macrdp-mcp-testapp.log) and what the Mac's clipboard and files
hold. The password is MACRDP_PASSWORD. Standard library only.
"""

import base64
import hashlib
import json
import os
import queue
import re
import struct
import subprocess
import sys
import threading
import time

mcp_bin, port, testapp, outdir = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
os.makedirs(outdir, exist_ok=True)
LOG = "/tmp/macrdp-mcp-testapp.log"
failures = []
warnings = []


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    if not ok:
        failures.append(what)
    return ok


def warn(what):
    print("warn " + what, flush=True)
    warnings.append(what)


class MCP:
    def __init__(self):
        self.err = open(os.path.join(outdir, "mcp-stderr.log"), "w")
        self.p = subprocess.Popen([mcp_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err)
        self.next = 1
        self.replies = {}
        self.cv = threading.Condition()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.p.stdout:
            try:
                m = json.loads(line)
            except Exception:
                print("bad line from macrdp-mcp:", line[:200])
                continue
            if "id" in m:
                with self.cv:
                    self.replies[m["id"]] = m
                    self.cv.notify_all()

    def rpc(self, method, params=None, timeout=90):
        i = self.next
        self.next += 1
        msg = {"jsonrpc": "2.0", "id": i, "method": method}
        if params is not None:
            msg["params"] = params
        self.p.stdin.write((json.dumps(msg) + "\n").encode())
        self.p.stdin.flush()
        end = time.time() + timeout
        with self.cv:
            while i not in self.replies:
                left = end - time.time()
                if left <= 0:
                    raise TimeoutError(f"{method} took over {timeout} s")
                self.cv.wait(left)
            return self.replies.pop(i)

    def notify(self, method):
        self.p.stdin.write((json.dumps({"jsonrpc": "2.0", "method": method}) + "\n").encode())
        self.p.stdin.flush()

    def call(self, tool, **args):
        """A tool call; the tool's own arguments are the keywords (one may be called name)."""
        t = time.time()
        r = self.rpc("tools/call", {"name": tool, "arguments": args}, 120)
        res = r.get("result") or {}
        text = "\n".join(c.get("text", "") for c in res.get("content", []) if c.get("type") == "text")
        images = [base64.b64decode(c["data"]) for c in res.get("content", []) if c.get("type") == "image"]
        short = text if len(text) < 600 else text[:600] + "..."
        print(f"  {tool} {json.dumps(args)[:160]} -> {'ERROR ' if res.get('isError') else ''}"
              f"{short!r} {len(images)} image(s) in {time.time() - t:.2f} s", flush=True)
        return res.get("isError", False), text, images


def png_size(data):
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    return struct.unpack(">II", data[16:24])


def log_lines():
    try:
        with open(LOG) as f:
            return [l.rstrip("\n") for l in f]
    except FileNotFoundError:
        return []


def wait_log(pattern, timeout=5):
    end = time.time() + timeout
    while time.time() < end:
        for l in log_lines():
            if re.search(pattern, l):
                return l
        time.sleep(0.1)
    return None


def clear_log():
    open(LOG, "a").close()
    lines_before[0] = len(log_lines())


lines_before = [0]


def new_log_lines():
    return log_lines()[lines_before[0]:]


def wait_new(pattern, timeout=5):
    end = time.time() + timeout
    while time.time() < end:
        for l in new_log_lines():
            if re.search(pattern, l):
                return l
        time.sleep(0.1)
    return None


def first_number_pair(text):
    m = re.search(r"at points (-?\d+),(-?\d+)", text)
    return (int(m.group(1)), int(m.group(2))) if m else None


m = MCP()
r = m.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                         "clientInfo": {"name": "macrdp-ci", "version": "1"}})
check(r.get("result", {}).get("serverInfo", {}).get("name") == "macrdp-mcp", "initialize names macrdp-mcp")
print("  server:", json.dumps(r.get("result", {}).get("serverInfo")))
m.notify("notifications/initialized")
tools = [t["name"] for t in m.rpc("tools/list")["result"]["tools"]]
print("  tools:", ", ".join(tools))
for t in ["connect", "screenshot", "click", "type_text", "press_keys", "clipboard_get", "clipboard_set",
          "upload_file", "download_file", "wait_for_idle", "find_text", "ui_tree", "open", "drag", "scroll"]:
    check(t in tools, f"tool {t} is listed")

err, text, _ = m.call("list_hosts", seconds=3)
if not re.search(r"^- ", text, re.M):
    warn("Bonjour found no macrdp (local network privacy may hide it from a command line tool)")

err, text, _ = m.call("connect", host="127.0.0.1", port=port, user="runner", password="wrong", name="bad")
check(err and "not right" in text, "a wrong password is refused")

err, text, _ = m.call("connect", host=f"127.0.0.1:{port}", user="runner", name="a")
check(not err and "session a" in text, "connect signs in (password from MACRDP_PASSWORD)")
check("older than 0.0.11" not in text, "macrdp speaks requests (protocol 2)")

err, text, _ = m.call("get_screen_state")
state = {}
try:
    state = json.loads(text)
except Exception:
    pass
check(not err and state.get("displays"), "get_screen_state lists the displays")
check("pointer" in state and "frontApp" in state, "get_screen_state has the pointer and the app in front")
accessibility = bool(state.get("accessibility"))
if not accessibility:
    warn("macrdp has no Accessibility permission here: ui_tree and ui_action are skipped")
display = state["displays"][0] if state.get("displays") else {}
dw, dh = int(display.get("frame", {}).get("width", 0)), int(display.get("frame", {}).get("height", 0))

err, text, images = m.call("screenshot")
size = png_size(images[0]) if images else None
check(not err and size is not None, "screenshot returns a PNG")
if size:
    check(f"{size[0]}x{size[1]}" in text, f"screenshot says its size ({size[0]}x{size[1]})")
    check(size[0] <= 1280 and size[1] <= 800, "screenshot fits 1280x800 by default")
    with open(os.path.join(outdir, "mcp-screen.png"), "wb") as f:
        f.write(images[0])

err, text, images = m.call("screenshot", full_resolution=True, format="jpeg", quality=0.7)
check(not err and images and images[0][:2] == b"\xff\xd8", "screenshot as JPEG at full resolution")

err, text, images = m.call("screenshot", region={"x": 10, "y": 20, "width": 200, "height": 100}, space="points")
s = png_size(images[0]) if images else None
check(s is not None and abs(s[0] / s[1] - 2.0) < 0.05, f"screenshot of a region keeps its shape ({s})")

# The test window.
clear_log()
err, text, _ = m.call("open", path=testapp)
check(not err, "open launches the test app")
err, text, _ = m.call("wait_for_text", text="Press me", timeout_ms=40000)
check(not err and text.startswith("Found"), "wait_for_text sees the window's button")
check(wait_log(r"^ready$", 10) is not None, "the test app is up")
m.call("wait_for_idle", quiet_ms=500, timeout_ms=8000)
err, text, images = m.call("screenshot")
if images:
    with open(os.path.join(outdir, "mcp-testapp.png"), "wb") as f:
        f.write(images[0])

clear_log()
err, text, _ = m.call("click_text", text="Press me")
check(not err, "click_text clicks the button")
check(wait_new(r"^button 1$") is not None, "the button got the click")
err, text, _ = m.call("wait_for_text", text="Pressed 1", timeout_ms=5000)
check(not err and text.startswith("Found"), "wait_for_text sees the result")

# The text field: through the accessibility tree when macrdp may use it, else by its placeholder.
field = None
if accessibility:
    err, tree, _ = m.call("ui_tree", app="MCPTestApp")
    check(not err and "AXButton" in tree and "Press me" in tree, "ui_tree shows the window's controls")
    for line in tree.splitlines():
        if "AXTextField" in line and "input" in line:
            mm = re.search(r"^\s*(\S+) .*\[(-?\d+),(-?\d+) (\d+)x(\d+)\]", line)
            if mm:
                field = (mm.group(1), int(mm.group(2)) + int(mm.group(4)) // 2, int(mm.group(3)) + int(mm.group(5)) // 2)
    check(field is not None, "ui_tree finds the text field with its frame")
clear_log()
if field:
    err, text, _ = m.call("click", x=field[1], y=field[2], space="global")
else:
    err, text, _ = m.call("click_text", text="Type here")
check(not err, "click into the text field")
time.sleep(0.3)
err, text, _ = m.call("type_text", text="Hello from MCP 42!")
check(not err, "type_text")
check(wait_new(r"^text Hello from MCP 42!$") is not None, "the field got the typed text")
err, text, _ = m.call("find_text", text="Hello from MCP")
check(not err and text.startswith("Found"), "find_text reads what was typed")

clear_log()
err, text, _ = m.call("press_keys", keys="cmd+a delete")
check(not err and wait_new(r"^text $") is not None, "press_keys cmd+a then delete empties the field")
err, text, _ = m.call("type_text", text="Keys: typed (1)", method="keys")
check(wait_new(r"^text Keys: typed \(1\)$") is not None, "type_text by key presses, with shifted characters")
clear_log()
err, text, _ = m.call("press_keys", keys=["shift+left", "shift+left", "delete"])
check(wait_new(r"^text Keys: typed \($") is not None, "press_keys with a list: shift-select two characters and delete them")

print("  the app's log since the key tests:", new_log_lines()[-30:])
if os.path.exists("build/keyprobe"):
    # Which way of posting keys types here (a diagnostic, not a check).
    clear_log()
    print(subprocess.run(["build/keyprobe"], capture_output=True, text=True).stdout)
    time.sleep(0.5)
    print("  keyprobe's keys in the app's log:", new_log_lines())

if accessibility and field:
    err, text, _ = m.call("ui_action", app="MCPTestApp", path=field[0], value="set by accessibility")
    check(not err, "ui_action sets the field's value")
    err, tree, _ = m.call("ui_tree", app="MCPTestApp")
    check("set by accessibility" in tree, "the tree shows the new value")
    button = next((l.split()[0] for l in tree.splitlines() if "AXButton" in l and "Press me" in l), None)
    check(button is not None, "ui_tree has the button's path")
    if button:
        clear_log()
        err, text, _ = m.call("ui_action", app="MCPTestApp", path=button)
        check(not err and wait_new(r"^button 2$") is not None, "ui_action presses the button")

# The pad: every kind of pointer event.
err, text, _ = m.call("find_text", text="PAD AREA")
pad = first_number_pair(text)
check(pad is not None, "find_text finds the pad")
if pad:
    px, py = pad
    clear_log()
    m.call("click", x=px, y=py, space="points", modifiers=["cmd"])
    check(wait_new(r"^down 1 cmd ") is not None, "cmd-click reaches the pad with Command held")
    time.sleep(0.6)
    clear_log()
    m.call("click", x=px, y=py, space="points", count=2)
    check(wait_new(r"^down 2 ") is not None, "a double click counts two clicks")
    clear_log()
    m.call("click", x=px, y=py, space="points", button="right")
    check(wait_new(r"^right ") is not None, "a right click")
    clear_log()
    m.call("click", x=px, y=py, space="points", button="middle")
    check(wait_new(r"^other 2$") is not None, "a middle click")
    clear_log()
    m.call("drag", from_x=px - 150, from_y=py - 40, to_x=px + 150, to_y=py + 40, space="points", duration_ms=500)
    up = wait_new(r"^up \d+ ")
    check(up is not None and int(up.split()[1]) >= 5, f"a drag moves with the button held ({up})")
    clear_log()
    m.call("mouse_button", action="down", x=px - 50, y=py, space="points")
    m.call("move_mouse", x=px + 50, y=py, space="points")
    m.call("mouse_button", action="up", x=px + 50, y=py, space="points")
    up = wait_new(r"^up \d+ ")
    check(up is not None and int(up.split()[1]) >= 1, f"mouse_button down, move, up drags ({up})")
    clear_log()
    m.call("scroll", direction="down", amount=200, x=px, y=py, space="points")
    sc = None
    end = time.time() + 5
    while time.time() < end:
        lines = [l for l in new_log_lines() if l.startswith("scroll ")]
        if lines and int(lines[-1].split()[1]) <= -150:
            sc = lines[-1]
            break
        time.sleep(0.1)
    check(sc is not None, f"scroll down reaches the pad ({new_log_lines()[-1:] if new_log_lines() else 'nothing'})")
    err, text, _ = m.call("get_screen_state", windows=False)
    try:
        ptr = json.loads(text)["pointer"]
        check(abs(ptr["x"] - (display.get("frame", {}).get("x", 0) + px)) < 3, f"the pointer is where the tools left it ({ptr})")
    except Exception as e:
        check(False, f"get_screen_state's pointer ({e})")

# Screenshot coordinates: click the button at its place in a screenshot.
err, text, images = m.call("screenshot", max_width=640, max_height=400)
err, text, _ = m.call("find_text", text="Press me")
mm = re.search(r"screenshot pixel (\d+),(\d+)", text)
check(mm is not None, "find_text gives the place in the latest screenshot")
if mm:
    clear_log()
    m.call("click", x=int(mm.group(1)), y=int(mm.group(2)))
    check(wait_new(r"^button \d+$") is not None, "click in screenshot pixels (a 640-wide screenshot) hits the button")

# Waiting.
m.call("wait_for_idle", quiet_ms=400, timeout_ms=5000)
m.call("click_text", text="Press me")
err, text, _ = m.call("wait_for_change", timeout_ms=5000)
check(not err and "changed" in text, "wait_for_change sees the label change after a click")
err, text, _ = m.call("wait_for_idle", quiet_ms=400, timeout_ms=8000)
check(not err and "still" in text, "wait_for_idle")
err, text, images = m.call("press_keys", keys="escape", screenshot_after=True)
check(not err and images, "screenshot_after returns a screenshot")

# The clipboard both ways.
err, text, _ = m.call("clipboard_set", text="clipboard from the agent ✓")
time.sleep(0.3)
mac = subprocess.run(["pbpaste"], capture_output=True, text=True).stdout
check(mac == "clipboard from the agent ✓", f"clipboard_set reaches the Mac's clipboard ({mac!r})")
subprocess.run(["pbcopy"], input="copied on the Mac", text=True)
err, text, _ = m.call("clipboard_get")
check(text == "copied on the Mac", "clipboard_get reads the Mac's clipboard")
shot = os.path.join(outdir, "mcp-screen.png")
if os.path.exists(shot):
    err, text, _ = m.call("clipboard_set", image_path=shot)
    check(not err, "clipboard_set with a picture")
    err, text, images = m.call("clipboard_get", image=True)
    check(images and png_size(images[0]) is not None, "clipboard_get returns the picture")

# Files.
home = os.path.expanduser("~")
err, text, _ = m.call("upload_file", remote_path="~/mcp-test/notes/hello.txt", content="hello from the agent\n")
check(not err and open(os.path.join(home, "mcp-test/notes/hello.txt")).read() == "hello from the agent\n",
      "upload_file from text, making the folders")
big = os.path.join(outdir, "big.bin")
with open(big, "wb") as f:
    f.write(os.urandom(9 * 1024 * 1024 + 123))
digest = hashlib.sha256(open(big, "rb").read()).hexdigest()
err, text, _ = m.call("upload_file", local_path=big, remote_path="~/mcp-test/big.bin", mode="600")
remote_big = os.path.join(home, "mcp-test/big.bin")
check(not err and os.path.exists(remote_big) and hashlib.sha256(open(remote_big, "rb").read()).hexdigest() == digest,
      "upload_file of 9 MB arrives whole")
check(oct(os.stat(remote_big).st_mode & 0o777) == "0o600", "upload_file sets the mode")
back = os.path.join(outdir, "back.bin")
err, text, _ = m.call("download_file", remote_path="~/mcp-test/big.bin", local_path=back)
check(not err and hashlib.sha256(open(back, "rb").read()).hexdigest() == digest, "download_file of 9 MB comes back whole")
err, text, _ = m.call("download_file", remote_path="~/mcp-test/notes/hello.txt")
check(text == "hello from the agent\n", "download_file returns small text")
err, text, _ = m.call("list_remote_files", path="~/mcp-test")
check("notes/" in text and "big.bin" in text, "list_remote_files")
err, text, _ = m.call("download_file", remote_path="~/no/such/file")
check(err, "download_file of a missing file is an error")

# A second session at the same time.
err, text, _ = m.call("connect", host="127.0.0.1", port=port, user="runner", name="b")
check(not err, "a second session connects")
err, text, _ = m.call("screenshot")
check(err and "Several sessions" in text, "with two sessions, the session must be named")
err, text, images = m.call("screenshot", session="b")
check(not err and images, "screenshot through the second session")
err, text, _ = m.call("list_sessions")
check("a:" in text and "b:" in text, "list_sessions shows both")
err, text, _ = m.call("disconnect", session="b")
check(not err, "disconnect the second session")
err, text, _ = m.call("read_screen_text", session="a")
check(not err and "macrdp MCP test" in text, "read_screen_text reads the window's title")

err, text, _ = m.call("disconnect")
check(not err, "disconnect")
m.p.stdin.close()
try:
    m.p.wait(5)
except subprocess.TimeoutExpired:
    m.p.kill()
    check(False, "macrdp-mcp exits when its input closes")

subprocess.run(["cp", LOG, outdir])
for f in (big, back):
    try:
        os.remove(f)
    except OSError:
        pass
print(f"\n{len(failures)} failed, {len(warnings)} warnings")
for f in failures:
    print("::error::macrdp-mcp: " + f)
for w in warnings:
    print("::warning::macrdp-mcp: " + w)
sys.exit(1 if failures else 0)
