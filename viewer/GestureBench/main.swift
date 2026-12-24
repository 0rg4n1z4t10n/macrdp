// macrdp-gesture-bench: a trackpad's gestures through macrdp to this same Mac,
// as macrdp Viewer sends them, and what they did there.
//
//   macrdp-gesture-bench [--port P] [--user U] [--page FILE-URL] [--tap GESTUREPROBE]
//
// The password comes from MACRDP_PASSWORD. --page is tools/gestures/page.html,
// opened in Safari. With --tap, gestureprobe posts Dock swipes as a trackpad's
// and SwipeTap has to take them.

import AppKit
import Foundation
import Network

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
let began = uptimeNs()

func check(_ ok: Bool, _ what: String) {
    print(String(format: "%6.1f s  %@  %@", Double(uptimeNs() - began) / 1e9, ok ? "ok  " : "FAIL", what))
    if !ok { failures += 1 }
}
func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
@discardableResult
func wait(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let end = uptimeNs() + UInt64(seconds * 1e9)
    while !condition() {
        if uptimeNs() > end { return false }
        pump(0.02)
    }
    return true
}

// MARK: The Dock's state

let skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
typealias ConnectionCall = @convention(c) () -> Int32
typealias SpaceCall = @convention(c) (Int32) -> UInt64
typealias SpacesCall = @convention(c) (Int32) -> Unmanaged<CFArray>?
func call<T>(_ name: String, _ type: T.Type) -> T { unsafeBitCast(dlsym(skylight, name), to: type) }
let connection = call("SLSMainConnectionID", ConnectionCall.self)()

func space() -> UInt64 { call("SLSGetActiveSpace", SpaceCall.self)(connection) }
func spaces() -> [UInt64] {
    let all = call("SLSCopyManagedDisplaySpaces", SpacesCall.self)(connection)?.takeRetainedValue() as? [[String: Any]] ?? []
    return all.flatMap { ($0["Spaces"] as? [[String: Any]] ?? []).compactMap { ($0["id64"] as? NSNumber)?.uint64Value } }
}

func attribute(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}
func find(_ e: AXUIElement, _ identifier: String, _ depth: Int) -> AXUIElement? {
    if attribute(e, "AXIdentifier") as? String == identifier { return e }
    guard depth > 0 else { return nil }
    for c in attribute(e, "AXChildren") as? [AXUIElement] ?? [] {
        if let f = find(c, identifier, depth - 1) { return f }
    }
    return nil
}
func dock() -> AXUIElement {
    AXUIElementCreateApplication(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier ?? 0)
}
func missionControl() -> Bool { find(dock(), "mc", 1) != nil }

func run(_ path: String, _ args: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    try? p.run()
    p.waitUntilExit()
}

// MARK: The session

var o = ViewerOptions()
o.user = arg("--user") ?? NSUserName()
o.password = ProcessInfo.processInfo.environment["MACRDP_PASSWORD"] ?? ""
o.trustNewCertificate = true
let port = NWEndpoint.Port(rawValue: UInt16(arg("--port") ?? "3399") ?? 3399)!
let session = ViewerSession(endpoint: .hostPort(host: "127.0.0.1", port: port), hostKey: "gesture-bench", options: o, renderer: nil)
var welcome: ViewerWelcome?
var closed: String?
session.onWelcome = { welcome = $0 }
session.onClose = { message, _ in closed = message ?? "closed" }
session.start()
guard wait(15, { welcome != nil || closed != nil }), let w = welcome else {
    print("no session: \(closed ?? "no answer")")
    exit(1)
}
check(w.takesGestures, "macrdp takes gestures (protocol \(w.version))")

func pixel(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * Double(w.width) / w.displayWidth, y: p.y * Double(w.height) / w.displayHeight) }
func move(_ p: CGPoint) { let q = pixel(p); session.move(x: q.x, y: q.y) }

/// As fingers do it: 60 ms or more, 8 ms apart.
func gesture(_ kind: UInt8, _ total: Double, velocity: Double = 0, steps: Int = 20) {
    let relative = kind < RemoteGesture.dock
    let vertical = kind == RemoteGesture.dock + 1
    session.gesture(RemoteGesture(kind, phase: 1, value: relative ? 0 : total / Double(steps)))
    for i in 1...steps {
        pump(0.008)
        session.gesture(RemoteGesture(kind, phase: 2, value: relative ? total / Double(steps) : total * Double(i) / Double(steps)))
    }
    pump(0.008)
    session.gesture(RemoteGesture(kind, phase: 3, value: relative ? 0 : total, x: vertical ? 0 : velocity, y: vertical ? velocity : 0))
}

// MARK: Safari

if let page = arg("--page") {
    run("/usr/bin/open", ["-a", "Safari", page])
    var safari: AXUIElement?
    func title() -> String {
        if safari == nil {
            safari = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first.map { AXUIElementCreateApplication($0.processIdentifier) }
        }
        guard let s = safari, let all = attribute(s, "AXWindows") as? [AXUIElement] else { return "" }
        return all.compactMap { attribute($0, "AXTitle") as? String }.first { $0.contains("page ") } ?? ""
    }
    func number(_ after: String) -> Double {
        let words = title().split(separator: " ").map(String.init)
        guard let i = words.firstIndex(of: after), i + 1 < words.count else { return .nan }
        return Double(words[i + 1]) ?? .nan
    }
    check(wait(60) { title().contains("page 1") }, "Safari shows the page: \(title())")
    pump(2)
    let middle = CGPoint(x: w.displayWidth / 2, y: w.displayHeight / 2)
    move(middle)
    pump(0.3)
    func owners() -> [String: Int] {
        let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return all.reduce(into: [:]) { $0["\($1["kCGWindowOwnerName"] ?? "?")", default: 0] += 1 }
    }
    func picture(_ name: String) {
        let file = NSTemporaryDirectory() + "look.jpg"
        run("/usr/sbin/screencapture", ["-x", "-t", "jpg", file])
        run("/usr/bin/sips", ["-Z", "900", "-s", "formatOptions", "35", file])
        if let d = FileManager.default.contents(atPath: file) { print("IMAGE \(name.replacingOccurrences(of: " ", with: "-")) \(d.base64EncodedString())") }
    }
    var line = 0
    /// Each on another word. Whatever an earlier one opened is closed first, so that a new window counts.
    @discardableResult
    func popup(_ title: String, _ act: (CGPoint) -> Void) -> Bool {
        let there = CGPoint(x: middle.x, y: middle.y - 120 + Double(line) * 60)
        line += 1
        move(there)
        pump(0.5)
        let before = owners()
        act(there)
        var new: [String] = []
        let ok = wait(4) { new = owners().filter { $0.value > before[$0.key] ?? 0 }.map(\.key); return !new.isEmpty }
        check(ok, "\(title): new windows of \(new)")
        if !ok { picture(title) }
        session.key(0x35, down: true); session.key(0x35, down: false)
        if ok, !wait(2, { owners() == before }) {
            let away = pixel(CGPoint(x: 60, y: middle.y))
            session.button(0, down: true, x: away.x, y: away.y)
            session.button(0, down: false, x: away.x, y: away.y)
            print("          closed by a click elsewhere: \(wait(2) { owners() == before })")
        }
        pump(0.5)
        return ok
    }
    picture("page")
    popup("a tap of three fingers looks a word up") { _ in session.gesture(RemoteGesture(RemoteGesture.lookUp)) }
    let forced = popup("a force click does") { there in
        let p = pixel(there)
        session.button(0, down: true, x: p.x, y: p.y)
        session.gesture(RemoteGesture(RemoteGesture.pressure, phase: 1, value: 0.3, x: 1, y: 0.1))
        for i in 1...12 {
            pump(0.016)
            session.gesture(RemoteGesture(RemoteGesture.pressure, phase: 2, value: Double(i) / 12, x: 1, y: Double(i) / 12))
        }
        for i in 1...12 {
            pump(0.016)
            session.gesture(RemoteGesture(RemoteGesture.pressure, phase: 2, value: Double(i) / 12, x: 2, y: 0))
            if i == 1 { session.gesture(RemoteGesture(RemoteGesture.lookUp)) }
        }
        pump(0.1)
        session.gesture(RemoteGesture(RemoteGesture.pressure, phase: 3))
        session.button(0, down: false, x: p.x, y: p.y)
    }

    if !forced {
        func click(_ at: CGPoint, times: Int = 1) {
            let p = pixel(at)
            for _ in 0..<times {
                session.button(0, down: true, x: p.x, y: p.y)
                pump(0.03)
                session.button(0, down: false, x: p.x, y: p.y)
                pump(0.03)
            }
        }
        let look = { session.gesture(RemoteGesture(RemoteGesture.lookUp)) }
        popup("a second look up, with no click") { _ in look() }
        popup("one half a second after a click") { click($0); pump(0.5); look() }
        popup("one on a selected word") { click($0, times: 2); pump(0.5); look() }
        popup("one with the keys held for it") { _ in
            for k: UInt16 in [0x3B, 0x37, 0x02] { session.key(k, down: true); pump(0.02) }
            for k: UInt16 in [0x02, 0x37, 0x3B] { session.key(k, down: false); pump(0.02) }
        }
    }

    move(middle)
    pump(0.3)
    gesture(RemoteGesture.magnify, 0.5)
    check(wait(5) { number("zoom") > 1.2 }, "a pinch zooms the page: \(title())")
    gesture(RemoteGesture.magnify, -0.9)
    check(wait(5) { number("zoom") < 1.05 }, "and back: \(title())")
    gesture(RemoteGesture.rotate, 40)
    check(wait(5) { abs(number("turn")) > 20 }, "the page sees a turn: \(title())")
    session.gesture(RemoteGesture(RemoteGesture.smartMagnify))
    let smart = wait(5) { number("zoom") > 1.05 }
    print("          smart zoom: \(smart) \(title())")
    session.gesture(RemoteGesture(RemoteGesture.smartMagnify))
    wait(3) { number("zoom") < 1.05 }
    pump(1)

    picture("page-after-zooms")
    func other() {
        session.key(0x2D, down: true)
        session.key(0x2D, down: false)
    }
    other()
    if wait(8, { title().contains("page 2") }) {
        move(middle)
        pump(1)
        // Two fingers to the right: the previous page, on macOS's own terms.
        session.scroll(dx: 0, dy: 0, phase: 5)
        session.scroll(dx: 4, dy: 0, phase: 1)
        for _ in 0..<30 { pump(0.008); session.scroll(dx: 25, dy: 0, phase: 2) }
        session.scroll(dx: 0, dy: 0, phase: 3)
        check(wait(5) { title().contains("page 1") }, "two fingers to the side go back a page: \(title())")
        if title().contains("page 1") { other(); wait(8) { title().contains("page 2") } }
        pump(1)
        session.gesture(RemoteGesture(RemoteGesture.pageSwipe, x: 1))
        check(wait(5) { title().contains("page 1") }, "three fingers do: \(title())")
    } else {
        print("          no second page: \(title())")
    }
}

// MARK: The Dock

run("/System/Applications/Mission Control.app/Contents/MacOS/Mission Control", [])
if wait(5, missionControl) {
    pump(1)
    for _ in 0..<2 where spaces().count < 3 {
        if let add = find(dock(), "mc.spaces.add", 6) { AXUIElementPerformAction(add, "AXPress" as CFString) }
        pump(1)
    }
    session.key(0x35, down: true); session.key(0x35, down: false)
    wait(3) { !missionControl() }
    pump(1)
}
// A window in full screen has a space of its own, after the desktops.
let alone = spaces().count < 2
var tall: AXUIElement?
func fullScreen(_ on: Bool) {
    if tall == nil, let safari = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first {
        tall = (attribute(AXUIElementCreateApplication(safari.processIdentifier), "AXWindows") as? [AXUIElement])?.first
    }
    guard let tall else { return }
    AXUIElementSetAttributeValue(tall, "AXFullScreen" as CFString, on ? kCFBooleanTrue : kCFBooleanFalse)
    wait(6) { (spaces().count > 1) == on }
    pump(2)
}
if alone { fullScreen(true) }
let all = spaces()
print("          spaces \(all), now \(space())")
move(CGPoint(x: w.displayWidth / 2, y: w.displayHeight / 2))

func sideways(_ n: Double) -> Bool {
    let from = space()
    guard let i = all.firstIndex(of: from), all.indices.contains(i + Int(n)) else { return false }
    let t = uptimeNs()
    gesture(RemoteGesture.dock, n * 0.6, velocity: n * 2)
    let ok = wait(4) { space() == all[i + Int(n)] }
    print(String(format: "          space %llu to %llu, wanted %llu, %.0f ms", from, space(), all[i + Int(n)], Double(uptimeNs() - t) / 1e6))
    pump(1)
    return ok
}
if all.count >= 2 {
    if space() == all.last { check(sideways(-1), "a swipe to the space before") }
    check(sideways(1), "a swipe to the next space")
    check(sideways(-1), "and back")
} else {
    check(false, "there is a second space")
}
if alone { fullScreen(false) }
gesture(RemoteGesture.dock + 1, 0.6, velocity: 2)
check(wait(4) { missionControl() }, "a swipe up opens Mission Control")
pump(1)
gesture(RemoteGesture.dock + 1, -0.6, velocity: -2)
check(wait(4) { !missionControl() }, "a swipe down closes it")
pump(1)

func appExpose() -> Bool { find(dock(), "appexpose", 1) != nil }
gesture(RemoteGesture.dock + 1, -0.6, velocity: -2)
check(wait(4, appExpose), "a swipe down opens App Expose")
pump(1)
gesture(RemoteGesture.dock + 1, 0.6, velocity: 2)
check(wait(4) { !appExpose() }, "a swipe up closes it")
pump(1)

func places() -> [Int: CGFloat] {
    let all = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    return all.reduce(into: [:]) {
        guard $1["kCGWindowOwnerName"] as? String == "Safari", $1["kCGWindowLayer"] as? Int == 0, let b = $1["kCGWindowBounds"] as? [String: CGFloat],
              (b["Height"] ?? 0) > 200, let n = $1["kCGWindowNumber"] as? Int else { return }
        $0[n] = b["Y"]
    }
}
let still = places()
gesture(RemoteGesture.dock + 2, 0.6, velocity: 2)
check(wait(4) { places() != still }, "spreading the fingers shows the desktop: \(still) to \(places())")
pump(1)
gesture(RemoteGesture.dock + 2, -0.6, velocity: -2)
check(wait(4) { places() == still }, "and back")
pump(1)

func launcher() -> String {
    let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return all.map { "\($0["kCGWindowOwnerName"] ?? ""):\($0["kCGWindowName"] ?? ""):\($0["kCGWindowLayer"] ?? "")" }.sorted().joined(separator: " ")
}
let closedLauncher = launcher()
gesture(RemoteGesture.dock + 2, -0.6, velocity: -2)
check(wait(4) { launcher() != closedLauncher }, "closing the fingers opens the apps: \(closedLauncher) / \(launcher())")
pump(1)
gesture(RemoteGesture.dock + 2, 0.6, velocity: 2)
if wait(4, { launcher() == closedLauncher }) {
    check(true, "and back")
} else {
    print("          spreading them doesn't close it")
    session.key(0x35, down: true); session.key(0x35, down: false)
}
pump(1)

if let probe = arg("--tap") {
    var taken: [RemoteGesture] = []
    let tap = SwipeTap(wanted: { true }, send: { taken.append($0) })
    check(tap != nil, "an event tap for swipes")
    if alone { fullScreen(true) }
    let from = space()
    let way: Double = from == spaces().first ? 1 : -1
    let p = Process()
    p.executableURL = URL(fileURLWithPath: probe)
    p.arguments = ["send", "sideways", "\(way * 0.6)", "\(Int(w.displayWidth / 2))", "\(Int(w.displayHeight / 2))"]
    try? p.run()
    wait(3) { taken.last?.phase == 3 }
    pump(1.5)
    check(taken.first?.phase == 1 && taken.last?.phase == 3 && abs((taken.last?.value ?? 0) - way * 0.6) < 0.01 && abs((taken.last?.x ?? 0) - way * 2) < 0.01,
          "it takes a swipe whole: \(taken.count) steps, last \(taken.last.map { "\($0)" } ?? "none")")
    check(space() == from, "which does nothing on this Mac")
    tap?.stop()
    pump(0.3)
    run(probe, p.arguments!)
    check(wait(4) { space() != from }, "and once it stops, the next one moves this Mac's space")
}

exit(failures == 0 ? 0 : 1)
