// macrdp-modes-bench: watching, pointing things out and controlling through
// macrdp, on this one Mac: what reaches a window here, where the pointer goes,
// and what is seen on the screen and in the viewer's picture.
//
//   macrdp-modes-bench --host-program build/viewerhost --cert C --key K --out DIR
//                      [--app WinTestApp.app]
//   macrdp-modes-bench --gui PID --log FILE --out DIR
//
// It runs macrdp's side itself, to change what it allows. --gui presses
// Connect in a macrdp Viewer that is to start by pointing things out.

import AppKit
import CoreVideo
import Foundation
import Network

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

setvbuf(stdout, nil, _IOLBF, 0)
let out = arg("--out") ?? "/tmp"
let port: UInt16 = 3411
var failures = 0
let began = uptimeNs()

func check(_ ok: Bool, _ what: String) {
    print(String(format: "%6.1f s  %@  %@", Double(uptimeNs() - began) / 1e9, ok ? "ok  " : "FAIL", what))
    if !ok { failures += 1 }
}

func pump(_ seconds: Double) {
    let end = Date().addingTimeInterval(seconds)
    while let e = NSApplication.shared.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
}

@discardableResult
func wait(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let end = uptimeNs() + UInt64(seconds * 2e9)
    while !condition() {
        if uptimeNs() > end { return false }
        pump(0.01)
    }
    return true
}

func realPointer() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

// MARK: Pixels

let displaySize = CGDisplayBounds(CGMainDisplayID()).size

/// Pixels like a colour within a square around a point of the display.
struct Look {
    let width: Int, height: Int, stride: Int
    let bytes: Data
    /// Of red, green and blue in a pixel's four bytes.
    let order: (Int, Int, Int)

    init(_ image: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        width = CVPixelBufferGetWidth(image)
        height = CVPixelBufferGetHeight(image)
        stride = CVPixelBufferGetBytesPerRow(image)
        bytes = Data(bytes: CVPixelBufferGetBaseAddress(image)!, count: stride * height)
        order = (2, 1, 0)
    }

    init?(_ image: CGImage) {
        width = image.width
        height = image.height
        guard let c = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        stride = c.bytesPerRow
        bytes = Data(bytes: c.data!, count: c.bytesPerRow * image.height)
        order = (0, 1, 2)
    }

    /// The share of points around p, up to `reach` away, for which `like` holds.
    func share(_ p: CGPoint, _ reach: Double, _ like: (Int, Int, Int) -> Bool) -> Double {
        let kx = Double(width) / displaySize.width, ky = Double(height) / displaySize.height
        var hits = 0, all = 0
        for y in Int((p.y - reach) * ky)...Int((p.y + reach) * ky) where y >= 0 && y < height {
            for x in Int((p.x - reach) * kx)...Int((p.x + reach) * kx) where x >= 0 && x < width {
                let i = y * stride + x * 4
                all += 1
                if like(Int(bytes[i + order.0]), Int(bytes[i + order.1]), Int(bytes[i + order.2])) { hits += 1 }
            }
        }
        return Double(hits) / Double(max(all, 1))
    }

    func has(_ rgb: UInt32, _ p: CGPoint, _ reach: Double) -> Bool {
        let want = (Int(rgb >> 16 & 255), Int(rgb >> 8 & 255), Int(rgb & 255))
        return share(p, reach) { abs($0 - want.0) + abs($1 - want.1) + abs($2 - want.2) < 130 } > 0.02
    }
    /// Anything but the grey window behind.
    func bare(_ p: CGPoint, _ reach: Double) -> Bool {
        share(p, reach) { abs($0 - 128) > 40 || abs($1 - 128) > 40 || abs($2 - 128) > 40 } < 0.02
    }
}

var shots = 0
func screen(_ name: String) -> Look? {
    shots += 1
    let path = "\(out)/\(shots)-\(name).png"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x", "-m", path]
    try? p.run()
    while p.isRunning { pump(0.01) }
    guard let d = FileManager.default.contents(atPath: path), let image = NSBitmapImageRep(data: d)?.cgImage else { return nil }
    return Look(image)
}

// MARK: A window that notes what it gets

final class Witness: NSWindow {
    var got: [String] = []
    override var canBecomeKey: Bool { true }
    override func sendEvent(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown: got.append("down")
        case .leftMouseUp: got.append("up")
        case .leftMouseDragged: got.append("drag")
        case .mouseMoved: got.append("move")
        case .scrollWheel: got.append("scroll")
        case .keyDown: got.append("key \(e.keyCode)")
        case .keyUp: got.append("keyup \(e.keyCode)")
        case .flagsChanged: got.append(e.modifierFlags.contains(.shift) ? "shift" : "no shift")
        case .magnify: got.append("magnify")
        default: break
        }
        super.sendEvent(e)
    }
}

final class Quiet: NSView {
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func keyDown(with event: NSEvent) {}
}

/// The front window at a place, the menu bar and what is over everything left out.
func topWindow(_ p: CGPoint) -> Int? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.first { w in
        guard w[kCGWindowLayer as String] as? Int == 0, let b = w[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: b as CFDictionary) else { return false }
        return frame.contains(p)
    }?[kCGWindowNumber as String] as? Int
}

// MARK: AX, for the viewer's own window

func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}
func find(_ e: AXUIElement, _ depth: Int = 0, _ match: (String, String) -> Bool) -> AXUIElement? {
    let text = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { value(e, $0) as? String }.joined(separator: " ")
    if match(value(e, kAXRoleAttribute) as? String ?? "", text) { return e }
    if depth > 25 { return nil }
    for c in value(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] { if let f = find(c, depth + 1, match) { return f } }
    return nil
}

func post(_ type: CGEventType, _ p: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    pump(0.05)
}

func finish() -> Never {
    print(failures == 0 ? "all passed" : "\(failures) failed")
    exit(failures == 0 ? 0 : 1)
}

NSApplication.shared.setActivationPolicy(.regular)
NSApp.finishLaunching()

if let pid = arg("--gui").flatMap({ pid_t($0) }) {
    let viewer = AXUIElementCreateApplication(pid), log = arg("--log") ?? ""
    func said(_ what: String) -> Bool { ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").contains(what) }
    var button: AXUIElement?
    wait(10) { button = find(viewer) { $0 == kAXButtonRole && $1.contains("Connect") }; return button != nil }
    _ = screen("viewer-connect")
    guard let connect = button else { check(false, "macrdp Viewer has a Connect button"); finish() }
    AXUIElementPerformAction(connect, kAXPressAction as CFString)
    check(wait(15) { said("mode guide") }, "macrdp Viewer starts by pointing things out, as chosen before connecting")
    pump(3)
    NSRunningApplication(processIdentifier: pid)?.activate()
    pump(1)
    guard let w = (value(viewer, kAXWindowsAttribute) as? [AXUIElement])?.first, let pv = value(w, kAXPositionAttribute),
          let sv = value(w, kAXSizeAttribute) else { check(false, "macrdp Viewer has a window"); finish() }
    var at = CGPoint.zero, size = CGSize.zero
    AXValueGetValue(pv as! AXValue, .cgPoint, &at)
    AXValueGetValue(sv as! AXValue, .cgSize, &size)
    let middle = CGPoint(x: at.x + size.width / 2, y: at.y + size.height / 2)
    post(.mouseMoved, middle)
    post(.leftMouseDown, middle)
    for i in 1...20 { post(.leftMouseDragged, CGPoint(x: middle.x + Double(i) * 6, y: middle.y + 40 * sin(Double(i) / 3))) }
    _ = screen("viewer-guiding")
    post(.leftMouseUp, CGPoint(x: middle.x + 120, y: middle.y))
    let menu = find(viewer) { $0 == kAXMenuButtonRole && $1.contains("Pointing Things Out") }
        ?? find(viewer) { _, t in t.contains("Pointing Things Out") }
    check(menu != nil, "its toolbar says so")
    if let menu {
        AXUIElementPerformAction(menu, kAXPressAction as CFString)
        pump(1)
        _ = screen("viewer-menu")
        if let watch = find(viewer, 0, { $0 == kAXMenuItemRole && $1.contains("Only Watch") }) {
            AXUIElementPerformAction(watch, kAXPressAction as CFString)
            check(wait(5) { said("mode watch") }, "choosing Only Watch there takes effect on the remote Mac")
            pump(0.5)
            _ = screen("viewer-watching")
        } else { check(false, "its menu has Only Watch") }
    }
    finish()
}

// MARK: macrdp's side

let host = Process()
let orders = Pipe()
host.executableURL = URL(fileURLWithPath: arg("--host-program") ?? "build/viewerhost")
host.arguments = ["\(port)", arg("--cert") ?? "", arg("--key") ?? ""]
host.environment = ProcessInfo.processInfo.environment.merging(["MACRDP_MODES": "1"]) { $1 }
host.standardInput = orders
FileManager.default.createFile(atPath: "\(out)/server.log", contents: nil)
host.standardError = FileHandle(forWritingAtPath: "\(out)/server.log")
try! host.run()
func allow(_ m: ViewerMode) { orders.fileHandleForWriting.write(Data("\(m.rawValue)\n".utf8)) }
pump(2)

let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)

final class Client {
    let session: ViewerSession
    var welcome: ViewerWelcome?
    var answers: [UInt32: (Bool, String)] = [:]
    private var newest: CVPixelBuffer?
    private(set) var pictures = 0
    private let lock = NSLock()
    private var requests: UInt32 = 0

    init(_ mode: ViewerMode, name: String) {
        var o = ViewerOptions()
        o.user = NSUserName()
        o.password = ProcessInfo.processInfo.environment["MACRDP_PASSWORD"] ?? ""
        o.decodeBGRA = true
        o.trustNewCertificate = true
        o.readClock = false
        o.mode = mode
        o.name = name
        session = ViewerSession(endpoint: endpoint, hostKey: "modes-bench", options: o, renderer: nil)
        session.onFrame = { [weak self] image, _, _, _ in
            guard let self else { return }
            self.lock.lock()
            self.newest = image
            self.pictures += 1
            self.lock.unlock()
        }
        session.onWelcome = { [weak self] w in self?.welcome = w }
        session.onOtherMessage = { [weak self] type, body in
            guard type == Msg.response else { return }
            var r = MessageReader(body)
            let id = r.u32(), ok = r.u8() == 1, why = r.str()
            DispatchQueue.main.async { self?.answers[id] = (ok, why) }
        }
        session.start()
        if !wait(10, { self.welcome != nil && self.pictures > 0 }) { check(false, "\(name): connected, and got a picture") }
        pump(0.5)
    }

    var picture: Look? {
        lock.lock()
        defer { lock.unlock() }
        return newest.map { Look($0) }
    }

    func px(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x * Double(welcome?.width ?? 1) / displaySize.width, y: p.y * Double(welcome?.height ?? 1) / displaySize.height)
    }
    func move(_ p: CGPoint) { let q = px(p); session.move(x: q.x, y: q.y) }
    func button(_ down: Bool, _ p: CGPoint) { let q = px(p); session.button(0, down: down, x: q.x, y: q.y) }

    /// What a viewer that doesn't keep to its mode would send.
    func force(_ type: UInt8, _ build: (inout MessageWriter) -> Void) {
        var w = MessageWriter(type)
        build(&w)
        session.send(message: w.finished())
    }
    func forceEverything(at p: CGPoint) {
        let q = px(p)
        force(Msg.move) { w in w.f32(Float(q.x)); w.f32(Float(q.y)) }
        for down: UInt8 in [1, 0] { force(Msg.button) { w in w.u8(0); w.u8(down); w.f32(Float(q.x)); w.f32(Float(q.y)) } }
        force(Msg.scroll) { w in w.f32(0); w.f32(20); w.u8(0); w.u8(0) }
        for down: UInt8 in [1, 0] { force(Msg.key) { w in w.u16(2); w.u8(down) } }
        force(Msg.text) { w in w.str("x") }
        force(Msg.gesture) { w in RemoteGesture(RemoteGesture.magnify, phase: 1, value: 0.1).write(&w) }
        force(Msg.gesture) { w in RemoteGesture(RemoteGesture.magnify, phase: 3).write(&w) }
    }

    func ask(_ method: String, _ arguments: [String: Any] = [:]) -> (Bool, String) {
        requests += 1
        let id = requests, json = (try? JSONSerialization.data(withJSONObject: arguments)) ?? Data()
        force(Msg.request) { w in w.u32(id); w.str(method); w.u32(UInt32(json.count)); w.raw(json) }
        wait(5) { self.answers[id] != nil }
        return answers[id] ?? (false, "no answer")
    }
}

let witness = Witness(contentRect: NSScreen.main!.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
witness.title = "Witness"
witness.contentView = Quiet()
witness.backgroundColor = NSColor(srgbRed: 128 / 255, green: 128 / 255, blue: 128 / 255, alpha: 1)
witness.acceptsMouseMovedEvents = true
witness.collectionBehavior = [.fullScreenPrimary]
witness.isReleasedWhenClosed = false
witness.makeKeyAndOrderFront(nil)
witness.makeFirstResponder(witness.contentView)
NSApp.activate(ignoringOtherApps: true)
pump(1)

func got(_ what: String...) -> Bool { what.allSatisfy { witness.got.contains($0) } }
func nothing(_ what: String, _ before: CGPoint) {
    pump(0.7)
    check(witness.got.isEmpty && realPointer() == before,
          "\(what)\(witness.got.isEmpty ? "" : ": the window got \(witness.got)")\(realPointer() == before ? "" : ": the pointer went to \(realPointer())")")
    witness.got = []
}

let w = displaySize.width, h = displaySize.height
let home = CGPoint(x: w * 0.25, y: h * 0.35), a = CGPoint(x: w * 0.6, y: h * 0.4), b = CGPoint(x: w * 0.75, y: h * 0.7), c = CGPoint(x: w * 0.4, y: h * 0.75)
let clip = NSPasteboard.general
clip.clearContents()
clip.setString("before", forType: .string)

// ---- Controlling, as before
let one = Client(.control, name: "First Viewer")
check(one.session.modes.canGuide && one.session.modes.most == .control, "a viewer may control unless told otherwise")
witness.got = []
one.move(home)
one.button(true, home)
one.button(false, home)
one.session.key(2, down: true)
one.session.key(2, down: false)
check(wait(3) { got("down", "up", "key 2", "keyup 2") }, "controlling works the window \(witness.got)")
check(hypot(realPointer().x - home.x, realPointer().y - home.y) < 2, "and moves the pointer")

// ---- Watching
one.button(true, home)
one.session.key(0x38, down: true)
check(wait(3) { got("shift") && witness.got.filter { $0 == "down" }.count == 2 }, "a button and Shift are held")
one.session.setMode(.watch)
check(wait(3) { got("no shift") && witness.got.filter { $0 == "up" }.count == 2 }, "watching lets go of them \(witness.got)")
witness.got = []
pump(0.5)
let still = realPointer()
one.move(a)
one.button(true, a)
one.button(false, a)
one.session.key(2, down: true)
one.session.text("x")
nothing("while watching the viewer sends nothing", still)
one.forceEverything(at: a)
nothing("and macrdp takes nothing from one that does", still)
check(wait(3) { one.picture.map { !$0.bare(CGPoint(x: home.x + 5, y: home.y + 8), 8) } ?? false }, "the Mac's own pointer is in the picture")
let file = "/tmp/modes-bench-file"
try? FileManager.default.removeItem(atPath: file)
for (method, arguments) in [("clipboard.set", ["text": "changed"]), ("file.write", ["path": file]), ("file.read", ["path": "/etc/hosts"]), ("clipboard.get", [:]),
                            ("open", ["path": "/Applications"]), ("pointer", ["x": 5, "y": 5, "action": "down"]), ("ui.action", ["app": "Finder", "path": "m"]),
                            ("menu.press", ["pid": 1])] as [(String, [String: Any])] {
    let (ok, why) = one.ask(method, arguments)
    check(!ok && why.contains("only watching"), "\(method) is refused: \(why)")
}
check(one.ask("state").0 && one.ask("displays").0, "looking at the Mac's state is not")
check(clip.string(forType: .string) == "before" && !FileManager.default.fileExists(atPath: file), "the clipboard and files are as they were")
nothing("nothing of that reached the window or the pointer", still)

// ---- Pointing things out
one.session.setMode(.guide)
one.move(a)
pump(1.2)
let ink = one.session.modes.colour
let arrow = CGPoint(x: a.x + 5, y: a.y + 10)
if let s = screen("guide-pointer"), let p = one.picture {
    check(s.has(ink, arrow, 7), "the guide's pointer is on the screen")
    check(p.bare(CGPoint(x: a.x + 20, y: a.y + 15), 30), "but not in the guide's own picture")
    check(!p.bare(CGPoint(x: home.x + 5, y: home.y + 8), 8), "where the Mac's own is")
}
nothing("the Mac's own pointer stays where it is, and the window sees nothing", still)
let two = Client(.watch, name: "Second Viewer")
pump(1)
check(two.picture.map { $0.has(ink, arrow, 7) } ?? false, "another viewer sees the guide's pointer")

one.button(true, a)
pump(0.8)
let edge = CGPoint(x: a.x, y: a.y - 30)
if let s = screen("guide-ring") { check(s.has(ink, edge, 5), "holding the button puts a ring there") }
check(one.picture.map { $0.has(ink, edge, 5) } ?? false, "which the guide sees too")
one.button(false, a)
pump(2.5)
check(one.picture.map { $0.bare(edge, 5) } ?? false, "and it goes once let go")
one.button(true, b)
one.button(false, b)
pump(0.6)
check(one.picture.map { $0.has(ink, CGPoint(x: b.x, y: b.y - 30), 5) } ?? false, "a quick click's ring stays long enough to see")

one.button(true, b)
for i in 1...20 {
    one.move(CGPoint(x: b.x + (c.x - b.x) * Double(i) / 20, y: b.y + (c.y - b.y) * Double(i) / 20))
    pump(0.02)
}
one.button(false, c)
pump(1)
let half = CGPoint(x: (b.x + c.x) / 2, y: (b.y + c.y) / 2)
if let s = screen("guide-line") { check(s.has(ink, half, 5), "dragging draws a line") }
check(one.picture.map { $0.has(ink, half, 5) } ?? false, "which the guide sees too")
one.forceEverything(at: a)
nothing("all that left the window and the pointer alone, and so does input sent all the same", still)
pump(4.5)
check(one.picture.map { $0.bare(half, 5) } ?? false, "the line is gone after a few seconds")
one.move(a)
two.session.setMode(.control)
pump(0.5)
witness.got = []
two.move(CGPoint(x: a.x + 1, y: a.y + 1))
two.button(true, CGPoint(x: a.x + 1, y: a.y + 1))
two.button(false, CGPoint(x: a.x + 1, y: a.y + 1))
check(wait(3) { got("down", "up") }, "a click goes through the guide's pointer to what is under it \(witness.got)")
two.move(home)
pump(0.3)
one.session.leave()
pump(0.7)
if let s = screen("guide-left") { check(s.bare(CGPoint(x: a.x + 20, y: a.y + 15), 30), "the guide's pointer goes when theirs leaves the picture") }

// Over a full screen app
witness.toggleFullScreen(nil)
pump(3.5)
check(witness.styleMask.contains(.fullScreen), "a window goes full screen")
one.move(b)
one.button(true, b)
pump(1)
if let s = screen("guide-full-screen") {
    check(s.has(ink, CGPoint(x: b.x + 5, y: b.y + 10), 7) && s.has(ink, CGPoint(x: b.x, y: b.y - 30), 5), "the guide's pointer and ring are over a full screen app")
}
one.button(false, b)
witness.toggleFullScreen(nil)
pump(3)

// ---- What this Mac allows
allow(.watch)
check(wait(3) { one.session.modes.most == .watch && two.session.modes.most == .watch }, "this Mac now allows only watching, and tells both viewers")
check(one.session.modes.mode == .watch && two.session.modes.mode == .watch, "neither the one that pointed nor the one that controlled goes on")
pump(0.7)
if let s = screen("limited") { check(s.bare(CGPoint(x: b.x + 20, y: b.y + 15), 30), "the guide's pointer is gone") }
witness.got = []
let then = realPointer()
two.session.setMode(.control)
two.forceEverything(at: a)
one.force(Msg.guide) { w in w.u8(GuideAct.move.rawValue); w.f32(100); w.f32(100) }
nothing("asking for control changes nothing, nor does sending input", then)
let late = Client(.control, name: "Third Viewer")
check(wait(3) { late.session.modes.most == .watch }, "nor for a new viewer")
let (refused, reason) = late.ask("clipboard.set", ["text": "changed"])
check(!refused && reason.contains("That Mac is set"), "a request is refused with the reason: \(reason)")
allow(.guide)
check(wait(3) { late.session.modes.mode == .guide }, "allowed to point things out, one that wants control does that")
allow(.control)
check(wait(3) { two.session.modes.mode == .control && one.session.modes.mode == .guide }, "allowed everything again, each does what it asked for")
witness.got = []
two.move(home)
two.button(true, home)
two.button(false, home)
check(wait(3) { got("down", "up") }, "and control works \(witness.got)")
for v in [one, two, late] { v.session.stop() }
pump(1)

// ---- An app's own windows
if let path = arg("--app") {
    func logText() -> String { (try? String(contentsOfFile: "/tmp/wintestapp.log", encoding: .utf8)) ?? "" }
    final class Apps {
        let session: RemoteAppSession
        var info: RemoteAppInfo?
        var windows: [UInt32: RemoteWindowState] = [:]
        var pictures = 0

        init(_ mode: ViewerMode, _ path: String) {
            var o = RemoteAppSession.Options()
            o.user = NSUserName()
            o.password = ProcessInfo.processInfo.environment["MACRDP_PASSWORD"] ?? ""
            o.trustNewCertificate = true
            o.mode = mode
            o.name = "App Viewer"
            session = RemoteAppSession(endpoint: endpoint, hostKey: "modes-bench", options: o)
            session.onWelcome = { [weak self] _ in self?.session.open(app: path, screen: displaySize, scale: 1) }
            session.onApp = { [weak self] i in self?.info = i }
            session.onWindow = { [weak self] s in self?.windows[s.id] = s }
            session.onWindowGone = { [weak self] id in self?.windows.removeValue(forKey: id) }
            session.onPicture = { [weak self] _ in DispatchQueue.main.async { self?.pictures += 1 } }
            session.start()
        }
        var window: RemoteWindowState? { windows.values.first { !$0.attached && $0.title == "Test Window 1" } }
    }
    let shut = Apps(.watch, path)
    check(wait(8) { shut.info?.state == .failed }, "watching doesn't open an app: \(shut.info?.why ?? "")")
    shut.session.stop()
    check(!NSWorkspace.shared.runningApplications.contains { $0.localizedName == "WinTestApp" }, "it is not open there")

    witness.orderOut(nil)
    let configuration = NSWorkspace.OpenConfiguration()
    var open: NSRunningApplication?
    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: configuration) { app, _ in open = app }
    check(wait(10) { open != nil && logText().contains("opened w1") }, "the app is opened by whoever is at the Mac")
    pump(1)
    let watcher = Apps(.watch, path)
    check(wait(10) { watcher.window != nil && watcher.pictures > 0 }, "a viewer that watches gets its windows")
    if let win = watcher.window {
        pump(1)
        let before = logText().count, p = realPointer(), frame = win.frame
        let middle = CGPoint(x: frame.width / 2, y: frame.height / 2)
        func raw(_ type: UInt8, _ build: (inout MessageWriter) -> Void) {
            var m = MessageWriter(type)
            build(&m)
            watcher.session.send(message: m.finished())
        }
        watcher.session.button(0, down: true, win.id, at: middle)
        watcher.session.button(0, down: false, win.id, at: middle)
        watcher.session.resize(win.id, to: CGSize(width: 300, height: 300))
        watcher.session.act(.quit)
        for down: UInt8 in [1, 0] { raw(Msg.windowButton) { m in m.u32(win.id); m.u8(0); m.u8(down); m.f32(Float(middle.x)); m.f32(Float(middle.y)) } }
        raw(Msg.windowSize) { m in m.u32(win.id); m.f32(300); m.f32(300) }
        raw(Msg.windowAction) { m in m.u32(win.id); m.u8(RemoteWindowAction.close.rawValue) }
        raw(Msg.appAction) { m in m.u8(RemoteAppAction.hide.rawValue) }
        raw(Msg.appAction) { m in m.u8(RemoteAppAction.quit.rawValue) }
        raw(Msg.key) { m in m.u16(2); m.u8(1) }
        raw(Msg.key) { m in m.u16(2); m.u8(0) }
        pump(1.5)
        let since = String(logText().dropFirst(before))
        check(!["down", "up w", "key w", "resized", "closed", "inactive"].contains(where: since.contains) && open?.isTerminated == false && open?.isHidden == false
              && realPointer() == p && watcher.window?.frame.size == frame.size, "and nothing it does reaches the app: [\(since)]")

        watcher.session.setMode(.guide)
        watcher.session.move(win.id, to: middle)
        pump(1.2)
        let at = CGPoint(x: frame.minX + middle.x, y: frame.minY + middle.y)
        let theirs = watcher.session.modes.colour
        func there(_ s: Look?) -> Bool { s?.has(theirs, CGPoint(x: at.x + 5, y: at.y + 10), 7) ?? false }
        check(there(screen("guide-app")), "pointing in the app's window shows there on the screen")
        witness.orderFrontRegardless()
        pump(0.5)
        check(topWindow(at) == witness.windowNumber, "another window comes in front of the app's")
        watcher.session.move(win.id, to: CGPoint(x: middle.x + 1, y: middle.y))
        pump(0.7)
        check(!there(screen("guide-app-covered")), "but not while another window covers the place")
        check(!String(logText().dropFirst(before)).contains("down") && realPointer() == p, "the app saw nothing of it")
        witness.orderOut(nil)
        pump(0.5)
        watcher.session.setMode(.control)
        pump(0.5)
        watcher.session.button(0, down: true, win.id, at: middle)
        watcher.session.button(0, down: false, win.id, at: middle)
        pump(1)
        watcher.session.act(.quit)
        check(wait(5) { open?.isTerminated ?? false }, "controlling again, it works the app")
    }
    watcher.session.stop()
    open?.forceTerminate()
}

pump(0.5)
check(host.isRunning, "macrdp's side is still running")
host.terminate()
finish()
