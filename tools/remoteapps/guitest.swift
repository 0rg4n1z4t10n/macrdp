// guitest: opens a remote app with macrdp Viewer itself and looks at the
// windows, menu bar and process it makes on this Mac.
//
//   guitest VIEWER-PROGRAM WinTestApp.app PORT USER
//
// Both ends are on this one Mac, so the app and its likeness are both on the
// screen, and the keyboard goes to whichever is in front.

import AppKit
import ApplicationServices

setvbuf(stdout, nil, _IOLBF, 0)
let a = CommandLine.arguments
let viewer = a[1], app = a[2], port = Int(a[3])!, user = a[4]
let name = "Remote Test"
var failures = 0

func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL")  \(what)")
    if !ok { failures += 1 }
}

func wait(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > end { return false }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    return true
}

func pause(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

struct Window {
    let number: Int, layer: Int, frame: CGRect, title: String
}

func windows(of pid: pid_t) -> [Window] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { w in
        guard w[kCGWindowOwnerPID as String] as? pid_t == pid, let b = w[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b) else { return nil }
        return Window(number: w[kCGWindowNumber as String] as? Int ?? 0, layer: w[kCGWindowLayer as String] as? Int ?? 0, frame: r,
                      title: w[kCGWindowName as String] as? String ?? "")
    }
}

func logText() -> String { (try? String(contentsOfFile: "/tmp/wintestapp.log", encoding: .utf8)) ?? "" }
func command(_ c: String) {
    if let f = FileHandle(forWritingAtPath: "/tmp/wintestapp.cmd") { f.write(Data((c + "\n").utf8)); try? f.close() }
}

func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}
func children(_ e: AXUIElement) -> [AXUIElement] { value(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func title(_ e: AXUIElement) -> String { value(e, kAXTitleAttribute) as? String ?? "" }

func picture(_ label: String, _ rect: CGRect, side: Int = 520) {
    let path = "/tmp/guitest-\(label).png"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x", "-R\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))", path]
    try? p.run()
    p.waitUntilExit()
    let s = Process()
    s.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
    s.arguments = ["-Z", "\(side)", path]
    s.standardOutput = FileHandle.nullDevice
    try? s.run()
    s.waitUntilExit()
    if let d = FileManager.default.contents(atPath: path) { print("IMAGE \(label) \(Int(rect.width))x\(Int(rect.height)) \(d.base64EncodedString())") }
}

NSApplication.shared.setActivationPolicy(.accessory)
let backdrop = NSWindow(contentRect: NSScreen.main!.frame, styleMask: .borderless, backing: .buffered, defer: false)
backdrop.backgroundColor = NSColor(white: 0.85, alpha: 1)
backdrop.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
backdrop.orderFrontRegardless()

let config: [String: Any] = ["host": "127.0.0.1", "port": port, "user": user, "app": app, "name": name,
                             "password": ProcessInfo.processInfo.environment["MACRDP_PASSWORD"] ?? ""]
let open = Process()
open.executableURL = URL(fileURLWithPath: viewer)
open.arguments = ["--open-app"]
let pipe = Pipe()
open.standardInput = pipe
try! open.run()
pipe.fileHandleForWriting.write(try! JSONSerialization.data(withJSONObject: config))
try! pipe.fileHandleForWriting.close()
open.waitUntilExit()
check(open.terminationStatus == 0, "macrdp Viewer started the app")

var local: NSRunningApplication?
check(wait(10) {
    local = NSWorkspace.shared.runningApplications.first { $0.localizedName == name }
    return local != nil
}, "an app named \(name) runs here, as \(local?.bundleIdentifier ?? "?")")
guard let local else { exit(1) }
check(local.activationPolicy == .regular, "it has a place in the Dock")
let pid = local.processIdentifier
let bundle = local.bundleURL!

var w: Window?
check(wait(15) { w = windows(of: pid).first { $0.layer == 0 && $0.title == "Test Window 1" }; return w != nil },
      "its window is here: \(windows(of: pid).map { "\($0.title) \($0.frame) layer \($0.layer)" })")
guard let first = w else {
    for a in NSWorkspace.shared.runningApplications where a.bundleIdentifier == "io.github.t0rr3sp3dr0.macrdp.wintest" {
        print("there: \(a.processIdentifier) hidden \(a.isHidden) \(windows(of: a.processIdentifier).map { "\($0.title) \($0.frame) layer \($0.layer)" })")
    }
    picture("nothing", CGDisplayBounds(CGMainDisplayID()), side: 700)
    exit(1)
}
pause(1.5)
let remote = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "io.github.t0rr3sp3dr0.macrdp.wintest" }
let remotePid = remote?.processIdentifier ?? 0
command("move 1 420 330")
pause(0.8)
var here = windows(of: pid).first { $0.number == first.number }?.frame ?? .zero
let there = windows(of: remotePid).first { $0.title == "Test Window 1" }?.frame ?? .zero
check(here.size == there.size, "it is the size of the remote one: \(here.size) and \(there.size)")
check(here.origin != first.frame.origin, "it moved with the remote one")

let ax = AXUIElementCreateApplication(pid)
var titles: [String] = []
check(wait(6) {
    titles = (value(ax, kAXMenuBarAttribute).map { children($0 as! AXUIElement) } ?? []).map(title)
    return titles.contains("Test")
}, "the menu bar is the remote app's: \(titles)")
if let bar = value(ax, kAXMenuBarAttribute), let test = children(bar as! AXUIElement).first(where: { title($0) == "Test" }),
   let menu = children(test).first {
    let items = children(menu)
    check(items.map(title).contains("Say Hello"), "with its items: \(items.map(title))")
    if let hello = items.first(where: { title($0) == "Say Hello" }) {
        AXUIElementPerformAction(hello, kAXPressAction as CFString)
        check(wait(3) { logText().contains("menu 'Say Hello'") }, "picking one picks it in the remote app")
    }
}

let axWindow = (value(ax, kAXWindowsAttribute) as? [AXUIElement])?.first
var settable = DarwinBoolean(false)
if let axWindow { AXUIElementIsAttributeSettable(axWindow, kAXSizeAttribute as CFString, &settable) }
check(settable.boolValue, "it can be resized here")
if let axWindow {
    var size = CGSize(width: 560, height: 360)
    AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
    check(wait(4) { logText().contains("resized w1 560x360") }, "resizing it resizes the remote one")
    pause(1)
    here = windows(of: pid).first { $0.number == first.number }?.frame ?? .zero
    check(here.size == size, "and it keeps that size: \(here.size)")
}

func click(_ p: CGPoint) {
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
        e.post(tap: .cghidEventTap)
        pause(0.05)
    }
}
local.activate(options: [])
pause(0.5)
let before = logText().components(separatedBy: "down w1 pad").count
click(CGPoint(x: here.minX + 200, y: here.minY + 110))
check(wait(3) { logText().components(separatedBy: "down w1 pad").count > before }, "a click on it reaches the remote app")

if let probe = ProcessInfo.processInfo.environment["GESTUREPROBE"] {
    for (what, amount, there) in [("magnify", "0.25", "magnify w1 0.250"), ("rotate", "7", "rotate w1 7.00"),
                                  ("smart", "0", "smartmagnify w1"), ("swipe", "1", "swipe w1 1,0")] {
        // The remote app, on this same Mac, came in front of its window's app here.
        AXUIElementSetAttributeValue(ax, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        check(wait(3) { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }, "its app is in front here")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: probe)
        p.arguments = ["send", what, amount, "\(Int(here.minX + 200))", "\(Int(here.minY + 110))"]
        try? p.run()
        p.waitUntilExit()
        let ok = wait(3) { logText().contains(there) }
        check(ok, "a \(what) gesture on it reaches the remote app")
        if !ok {
            let at = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
            print("      gestureprobe ended with \(p.terminationStatus); the pointer is at \(NSEvent.mouseLocation), over window \(at), this one is \(first.number); front \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "")")
            print("      the app logged " + logText().split(separator: "\n").suffix(4).joined(separator: " | "))
        }
    }
}

command("sheet 1")
check(wait(4) { windows(of: pid).filter { $0.frame.width > 60 && $0.layer == 0 }.count >= 2 }, "a sheet comes with it: \(windows(of: pid).map { "\($0.frame) layer \($0.layer)" })")
pause(0.8)
remote?.hide()
_ = remote
NSApplication.shared.setActivationPolicy(.accessory)
remote?.unhide()
pause(0.8)
local.activate(options: [])
pause(0.5)
here = windows(of: pid).first { $0.number == first.number }?.frame ?? here
picture("viewer-window", here.insetBy(dx: -50, dy: -50))

command("unsheet 1")
pause(0.8)
command("quit")
check(wait(6) { local.isTerminated }, "it ends when the remote app does")

// Again, from its icon in the Dock or Finder, with the password it kept.
pause(1)
let verify = Process()
verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
verify.arguments = ["--verify", "--verbose", bundle.appendingPathComponent("Contents/MacOS/macrdp-app").path]
try? verify.run()
verify.waitUntilExit()
var again: NSRunningApplication?
var trouble = ""
NSWorkspace.shared.openApplication(at: bundle, configuration: NSWorkspace.OpenConfiguration()) { a, e in
    again = a
    trouble = e?.localizedDescription ?? ""
}
check(wait(20) { again.map { windows(of: $0.processIdentifier).contains { $0.title == "Test Window 1" } } ?? false },
      "opened by itself, it shows its window again \(trouble)")
if let again, windows(of: again.processIdentifier).isEmpty { picture("again", CGDisplayBounds(CGMainDisplayID()), side: 700) }
command("quit")
check(wait(6) { again?.isTerminated ?? false }, "and ends again")
print(failures == 0 ? "all passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
