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
func spacesBar() -> Bool { find(dock(), "mc.spaces", 4) != nil }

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
    pump(1.5)
    run("/usr/bin/open", ["-a", "Safari", page])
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
    check(sideways(1), "a swipe to the next space")
    check(sideways(-1), "and back")
}
gesture(RemoteGesture.dock + 1, 0.6, velocity: 2)
check(wait(4) { missionControl() && spacesBar() }, "a swipe up opens Mission Control")
pump(1)
gesture(RemoteGesture.dock + 1, -0.6, velocity: -2)
check(wait(4) { !missionControl() }, "a swipe down closes it")

exit(failures == 0 ? 0 : 1)
