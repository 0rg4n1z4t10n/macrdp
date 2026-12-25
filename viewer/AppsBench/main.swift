// macrdp-apps-bench: works an app's windows through macrdp as macrdp Viewer
// does, checks what the app saw, and measures how long pictures take.
//
//   macrdp-apps-bench --app PATH-TO-WinTestApp.app [--host H] [--port P]
//                     [--user U] [--json FILE] [--images]
//   macrdp-apps-bench --tour BUNDLE-IDENTIFIER [the same options]
//
// The app is tools/remoteapps/wintestapp.m, on this same Mac. The password
// comes from MACRDP_PASSWORD. --images prints pictures as base64 PNGs. --tour
// opens one of the Mac's own apps, resizes it and, in TextEdit, types.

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
let appPath = arg("--app") ?? ""
let port = UInt16(arg("--port") ?? "3399") ?? 3399
let images = CommandLine.arguments.contains("--images")
var results: [String: Any] = [:]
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

// GitHub's Macs can be busy with something of their own.
let patience = 3.0

@discardableResult
func wait(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let end = uptimeNs() + UInt64(seconds * patience * 1e9)
    while !condition() {
        if uptimeNs() > end { return false }
        pump(0.002)
    }
    return true
}

// MARK: What the app reports (tools/remoteapps/winshm.h)

struct Shm {
    static let windowSize = 24 + 50 * 8
    let base: UnsafeRawPointer
    init?() {
        let fd = open("/tmp/wintestapp.shm", O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard let m = mmap(nil, 16 + 24 * Self.windowSize, PROT_READ, MAP_SHARED, fd, 0), m != MAP_FAILED,
              m.load(as: UInt32.self) == 0x77696e31 else { return nil }
        base = UnsafeRawPointer(m)
    }
    private func at(_ n: Int) -> UnsafeRawPointer { base + 16 + (n - 1) * Self.windowSize }
    func number(_ n: Int) -> UInt32 { at(n).load(as: UInt32.self) }
    func patch(_ n: Int) -> CGPoint {
        CGPoint(x: Double((at(n) + 4).load(as: Float.self)), y: Double((at(n) + 8).load(as: Float.self)))
    }
    func size(_ n: Int) -> CGSize {
        CGSize(width: Double((at(n) + 12).load(as: Float.self)), height: Double((at(n) + 16).load(as: Float.self)))
    }
    func drawn(_ n: Int, _ level: Int) -> UInt64 { (at(n) + 24 + level * 8).load(as: UInt64.self) }
}

func logText() -> String { (try? String(contentsOfFile: "/tmp/wintestapp.log", encoding: .utf8)) ?? "" }
var logSeen = 0
func mark() { logSeen = logText().utf8.count }
func logged(_ what: String) -> Bool { String(decoding: Data(logText().utf8).dropFirst(logSeen), as: UTF8.self).contains(what) }
func newLog() -> String {
    String(decoding: Data(logText().utf8).dropFirst(logSeen), as: UTF8.self).split(separator: "\n")
        .map { $0.split(separator: " ", maxSplits: 1).last.map(String.init) ?? "" }.suffix(10).joined(separator: " | ")
}
func expect(_ what: String, _ title: String, within: Double = 2) {
    let ok = wait(within) { logged(what) }
    check(ok, ok ? title : "\(title): the app logged [\(newLog())], not [\(what)]")
    let now = MacState().others
    if now != lastOrder { print("          the windows there are \(now) now, not \(lastOrder)") }
    lastOrder = now
}
var lastOrder: [Int] = []
func command(_ c: String) {
    if let f = FileHandle(forWritingAtPath: "/tmp/wintestapp.cmd") {
        f.write(Data((c + "\n").utf8))
        try? f.close()
    }
}
func layout(_ window: Int, _ name: String) -> CGPoint {
    guard let d = FileManager.default.contents(atPath: "/tmp/wintestapp.json"),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]],
          let r = j["\(window)"]?[name] as? [Double] else { return .zero }
    return CGPoint(x: r[0] + r[2] / 2, y: r[1] + r[3] / 2)
}

// MARK: The session

final class Seen {
    var state: RemoteWindowState
    var pictures = 0
    var firstNs: UInt64 = 0
    var openedNs = uptimeNs()
    var width = 0, height = 0
    var last: CVPixelBuffer?
    var mask: CGImage?
    init(_ s: RemoteWindowState) { state = s }
}

var windows: [UInt32: Seen] = [:]
var order: [UInt32] = []
var gone: Set<UInt32> = []
var app: RemoteAppInfo?
var lastApp: RemoteAppInfo?
var welcome: ViewerWelcome?
var closed: String?
var front: UInt32 = 0
var drags: [UInt32] = []
var clipboard: Data?
var cursors = 0
var soundBytes = 0
let lock = NSLock()
var early: [UInt32: RemoteWindowPicture] = [:]

var measured: [UInt32: Int] = [:] // window: the app's number for it
var pixelMs: [UInt32: [Double]] = [:]
var stampMs: [Double] = []
var counts: [UInt32: Int] = [:]
var encodeUs: [Double] = [], decodeUs: [Double] = []
var lastLevel: [UInt32: Int] = [:]
var sizes: [(ns: UInt64, window: UInt32, width: Int, height: Int)] = []
var fresh: [(ns: UInt64, window: UInt32)] = [] // pictures that show something new
var shm: Shm?

func level(_ grey: Int) -> Int? {
    let i = (grey - 20 + 2) / 4
    return grey >= 18 && i >= 0 && i < 50 ? i : nil
}

func pixel(_ image: CVPixelBuffer, _ x: Int, _ y: Int) -> (Int, Int, Int) {
    CVPixelBufferLockBaseAddress(image, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
    guard x >= 0, y >= 0, x < CVPixelBufferGetWidth(image), y < CVPixelBufferGetHeight(image),
          let b = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return (-1, -1, -1) }
    let p = b + y * CVPixelBufferGetBytesPerRow(image) + x * 4
    return (Int(p[2]), Int(p[1]), Int(p[0]))
}

func received(_ p: RemoteWindowPicture) {
    lock.lock()
    defer { lock.unlock() }
    counts[p.window, default: 0] += 1
    if p.capturedNs > 0, !p.refresh, p.decodedNs > p.capturedNs { stampMs.append(Double(p.decodedNs - p.capturedNs) / 1e6) }
    encodeUs.append(Double(p.encodeUs))
    decodeUs.append(Double(p.decodeUs))
    sizes.append((p.decodedNs, p.window, p.width, p.height))
    if !p.refresh { fresh.append((p.decodedNs, p.window)) }
    if let n = measured[p.window], let shm {
        let at = shm.patch(n), size = shm.size(n)
        let k = Double(p.width) / max(size.width, 1)
        let (_, g, _) = pixel(p.image, Int(at.x * k), Int(at.y * k))
        if let l = level(g), l != lastLevel[p.window] {
            lastLevel[p.window] = l
            let drawn = shm.drawn(n, l)
            if drawn > 0, p.decodedNs > drawn, p.decodedNs - drawn < 1_000_000_000 {
                pixelMs[p.window, default: []].append(Double(p.decodedNs - drawn) / 1e6)
            }
        }
    }
    DispatchQueue.main.async {
        guard let w = windows[p.window] else { return }
        w.pictures += 1
        if w.firstNs == 0 { w.firstNs = p.decodedNs }
        (w.width, w.height, w.last) = (p.width, p.height, p.image)
        if p.maskChanged { w.mask = p.mask }
    }
}

func percentile(_ v: [Double], _ p: Double) -> Double {
    let s = v.sorted()
    return s.isEmpty ? -1 : s[min(s.count - 1, Int(Double(s.count) * p))]
}

func resetMeasures() {
    lock.lock()
    pixelMs = [:]; stampMs = []; counts = [:]; encodeUs = []; decodeUs = []; sizes = []; fresh = []
    lock.unlock()
}

@discardableResult
func measure(_ name: String, _ ids: [UInt32], seconds: Double = 3) -> Double {
    resetMeasures()
    pump(seconds)
    lock.lock()
    let all = ids.flatMap { pixelMs[$0] ?? [] }
    let fps = Double(ids.reduce(0) { $0 + (counts[$1] ?? 0) }) / seconds / Double(max(ids.count, 1))
    let line = String(format: "drawn there to decoded here p50 %.1f p95 %.1f ms (%d changes), captured to decoded p50 %.1f p95 %.1f ms, "
        + "encode %.1f, decode %.1f ms, %.1f fps a window", percentile(all, 0.5), percentile(all, 0.95), all.count,
        percentile(stampMs, 0.5), percentile(stampMs, 0.95), percentile(encodeUs, 0.5) / 1000, percentile(decodeUs, 0.5) / 1000, fps)
    results[name] = ["p50": percentile(all, 0.5), "p95": percentile(all, 0.95), "fps": fps, "stamp50": percentile(stampMs, 0.5)]
    lock.unlock()
    if all.count <= 10 && seconds < 10 {
        lock.lock()
        print("          pictures of each window: \(counts)")
        lock.unlock()
        return measure(name + ", longer", ids, seconds: 10)
    }
    check(all.count > 10, "\(name): \(line)")
    return percentile(all, 0.5)
}

/// The picture with its transparency, on pink.
func printImage(_ name: String, _ w: Seen, side: Int = 420) {
    guard images, let image = w.last else { return }
    let k = min(1, Double(side) / Double(max(w.width, w.height)))
    let ow = Int(Double(w.width) * k), oh = Int(Double(w.height) * k)
    CVPixelBufferLockBaseAddress(image, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let src = CGContext(data: CVPixelBufferGetBaseAddress(image), width: w.width, height: w.height, bitsPerComponent: 8,
                              bytesPerRow: CVPixelBufferGetBytesPerRow(image), space: srgb, bitmapInfo: info)?.makeImage(),
          let out = CGContext(data: nil, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
    let r = CGRect(x: 0, y: 0, width: ow, height: oh)
    out.setFillColor(CGColor(red: 1, green: 0.4, blue: 0.7, alpha: 1))
    out.fill(r)
    if let m = w.mask, let d = m.dataProvider?.data, let p = CGDataProvider(data: d),
       let grey = CGImage(width: m.width, height: m.height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: m.bytesPerRow,
                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: p, decode: nil, shouldInterpolate: true,
                          intent: .defaultIntent) { out.clip(to: r, mask: grey) }
    out.draw(src, in: r)
    guard let result = out.makeImage(), let png = NSBitmapImageRep(cgImage: result).representation(using: .png, properties: [:]) else { return }
    print("IMAGE \(name) \(w.width)x\(w.height) \(png.base64EncodedString())")
}

func alpha(_ w: Seen, _ x: Int, _ y: Int) -> Int {
    guard let m = w.mask, let d = m.dataProvider?.data, let p = CFDataGetBytePtr(d) else { return 255 }
    return x < m.width && y < m.height ? Int(p[y * m.bytesPerRow + x]) : -1
}

/// The app's windows there that are macOS's sharing badge over title-bar buttons.
func badges() -> Int {
    let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return all.filter {
        guard ($0[kCGWindowOwnerPID as String] as? Int) == app?.pid, let b = $0[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b) else { return false }
        return r.width > 44 && r.width < 80 && r.height > 16 && r.height < 24 && $0[kCGWindowName as String] as? String == "Window"
    }.count
}

// MARK: The Mac there is left alone

/// macrdp there works apps with that Mac's own pointer (its setting apps-input).
let byPointer = ProcessInfo.processInfo.environment["APPS_INPUT"] == "pointer"
/// The app's windows are on a display of their own, where they cover nobody's.
let ownScreen = ProcessInfo.processInfo.environment["APPS_SCREEN"] == "own"

struct MacState: Equatable {
    var pointer = CGEvent(source: nil)?.location ?? .zero
    var front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "nothing"
    var others: [Int] = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
        .filter { $0[kCGWindowLayer as String] as? Int == 0 }.compactMap { $0[kCGWindowNumber as String] as? Int }
}

var before = MacState()

/// Since the last time: its pointer, front app and the order of its windows.
func undisturbed(_ what: String) {
    pump(0.1)
    if !byPointer { check(NSApp.isActive && theirs.isKeyWindow && theirText.stringValue.isEmpty, "\(what) took no key from the app in front there") }
    var now = MacState()
    if !byPointer {
        var kept: [Int] { before.others.filter(now.others.contains) }
        var order: [Int] { now.others.filter(before.others.contains) }
        if kept != order && !ownScreen {
            let start = uptimeNs()
            wait(1) { now = MacState(); return kept == order }
            print(String(format: "          a window was over another for a moment, %.0f ms more after the look", Double(uptimeNs() - start) / 1e6))
        }
        check(now.pointer == before.pointer && now.front == before.front && (kept == order || ownScreen),
              "\(what) left that Mac's pointer, front app and window order alone"
                  + (now.pointer == before.pointer ? "" : ": the pointer went from \(before.pointer) to \(now.pointer)")
                  + (now.front == before.front ? "" : ": \(now.front) is in front, not \(before.front)")
                  + (kept == order ? "" : ": the order is \(order), not \(kept)"))
    }
    before = now
}

func newWindow(attached: Bool, after known: Set<UInt32>, within: Double = 3) -> Seen? {
    var found: Seen?
    wait(within) {
        found = order.reversed().compactMap { known.contains($0) ? nil : windows[$0] }
            .first { $0.state.attached == attached && $0.pictures > 0 }
        return found != nil
    }
    return found
}

NSApplication.shared.setActivationPolicy(.accessory)
NSApp.finishLaunching()

var options = RemoteAppSession.Options()
options.user = arg("--user") ?? NSUserName()
options.password = ProcessInfo.processInfo.environment["MACRDP_PASSWORD"] ?? ""
options.trustNewCertificate = true
options.udp = !CommandLine.arguments.contains("--tcp")
let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(arg("--host") ?? "127.0.0.1"), port: NWEndpoint.Port(rawValue: port)!)
let session = RemoteAppSession(endpoint: endpoint, hostKey: "apps-bench:\(port)", options: options)
session.onWelcome = { welcome = $0 }
session.onClose = { closed = $0 ?? "closed" }
session.onApp = { info in
    lastApp = info
    if info.state == .running { app = info }
}
session.onWindow = { s in
    if let w = windows[s.id] { w.state = s } else {
        windows[s.id] = Seen(s)
        order.append(s.id)
    }
}
session.onWindowGone = { id in windows.removeValue(forKey: id); gone.insert(id) }
session.onFront = { front = $0 }
session.onDrag = { drags.append($0) }
session.onClipboard = { clipboard = $0 }
session.onCursorShape = { _, _ in cursors += 1 }
session.onPicture = received
session.onSound = { d in lock.lock(); soundBytes += d.count; lock.unlock() }
session.start()

func finishUp() -> Never {
    if options.udp { check(session.linkStats?.usable == true, "by UDP: \(session.linkStats.map { "\($0)" } ?? "no")") }
    session.stop()
    if let f = arg("--json"), let d = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]) {
        try? d.write(to: URL(fileURLWithPath: f))
    }
    print(failures == 0 ? "all passed" : "\(failures) failed")
    exit(failures == 0 ? 0 : 1)
}

// MARK: One of the Mac's own apps

func strike(_ code: UInt16, command: Bool = false) {
    if command { session.key(0x37, down: true) }
    session.key(code, down: true)
    session.key(code, down: false)
    if command { session.key(0x37, down: false) }
}

func describe(_ w: Seen) -> String {
    "'\(w.state.title)' \(Int(w.state.frame.width))x\(Int(w.state.frame.height))\(w.state.attached ? " attached" : "")\(w.state.flags.contains(.onTop) ? " on top" : "")"
}

/// Milliseconds from sending each event to the next new picture of the window.
func answers(_ window: UInt32, _ count: Int, _ send: (Int) -> Void) -> [Double] {
    var ms: [Double] = []
    for i in 0..<count {
        resetMeasures()
        let t = uptimeNs()
        send(i)
        var hit: UInt64?
        wait(1) {
            lock.lock()
            hit = fresh.first { $0.window == window && $0.ns > t }?.ns
            lock.unlock()
            return hit != nil
        }
        if let hit { ms.append(Double(hit - t) / 1e6) }
        pump(0.12)
    }
    return ms
}

func tour(_ id: String) -> Never {
    let short = id.split(separator: ".").last.map(String.init) ?? id
    let asked = uptimeNs()
    session.open(app: id, screen: CGSize(width: 1440, height: 900), scale: 2)
    check(wait(20) { app != nil }, "\(short) opened: \(app?.name ?? lastApp?.why ?? "no answer")")
    guard app != nil else { finishUp() }
    var w = newWindow(attached: false, after: [], within: 6)
    if w == nil { strike(0x2D, command: true); w = newWindow(attached: false, after: [], within: 6) }
    guard let w else {
        check(false, "\(short) shows a window: \(windows.values.map(describe))")
        finishUp()
    }
    check(true, String(format: "its window came %.0f ms after asking", Double(w.firstNs - asked) / 1e6))
    pump(2)
    check(true, "its windows: \(windows.values.map(describe).joined(separator: ", "))")
    printImage(short, w, side: 640)
    let one = w.state.id
    if w.state.flags.contains(.resizable) {
        let t = uptimeNs()
        let size = CGSize(width: 760, height: 520)
        let before = w.state.frame.size
        session.resize(one, to: size)
        wait(8) { w.state.frame.size != before && abs(Double(w.width) / w.state.scale - w.state.frame.width) < 1 }
        check(abs(Double(w.width) / w.state.scale - Double(w.state.frame.width)) < 1.5,
              String(format: "asked for 760x520, it is %.0fx%.0f, its picture %dx%d, %.0f ms after", w.state.frame.width, w.state.frame.height,
                     w.width, w.height, Double(uptimeNs() - t) / 1e6))
    }
    if short == "TextEdit" {
        session.focus(one)
        pump(0.5)
        let letters: [UInt16] = [0x04, 0x0E, 0x25, 0x25, 0x1F, 0x31, 0x0D, 0x1F, 0x0F, 0x25, 0x02, 0x31]
        let ms = answers(one, 24) { strike(letters[$0 % letters.count]) }
        results["typing"] = ["p50": percentile(ms, 0.5), "p95": percentile(ms, 0.95)]
        check(ms.count > 18, String(format: "typing: key sent to picture shown p50 %.1f p95 %.1f ms (%d of 24)", percentile(ms, 0.5), percentile(ms, 0.95), ms.count))
        session.text("Olá, こんにちは 👋 — typed as text")
        pump(0.6)
        printImage("TextEdit-typed", w, side: 640)
        for (what, code) in [("an open panel", UInt16(0x1F)), ("a save question", UInt16(0x0D))] {
            let known = Set(windows.keys)
            let t = uptimeNs()
            strike(code, command: true)
            var n: Seen?
            wait(6) { n = windows.values.first { !known.contains($0.state.id) && $0.pictures > 0 }; return n != nil }
            check(n != nil, "\(what): \(n.map(describe) ?? "nothing")" + (n.map { String(format: " after %.0f ms", Double($0.firstNs - t) / 1e6) } ?? ""))
            pump(1.2)
            if let n { printImage(what.replacingOccurrences(of: " ", with: "-"), n, side: 560) }
            if code == 0x1F, let n {
                strike(0x35)
                check(wait(3) { gone.contains(n.state.id) }, "Escape closes it")
                let again = Set(windows.keys)
                strike(code, command: true)
                wait(6) { windows.values.contains { !again.contains($0.state.id) && $0.pictures > 0 } }
                pump(1.2)
                if let m = windows.values.first(where: { !again.contains($0.state.id) }) {
                    let cancel = CGPoint(x: m.state.frame.width - 136, y: m.state.frame.height - 32)
                    session.button(0, down: true, m.state.id, at: cancel); session.button(0, down: false, m.state.id, at: cancel)
                    check(wait(3) { gone.contains(m.state.id) }, "and a click on Cancel")
                    pump(1)
                }
            }
        }
        strike(0x33, command: true)
        pump(1.5)
        check(badges() == 0, "no sharing badge")
    } else if short != "Notes" {
        if short == "finder" {
            session.key(0x38, down: true)
            strike(0x00, command: true)
            session.key(0x38, down: false)
            check(wait(4) { w.state.title == "Applications" }, "it shows a full folder: \(w.state.title)")
            pump(1.5)
        }
        let middle = CGPoint(x: w.state.frame.width * 0.6, y: w.state.frame.height * 0.6)
        let ms = answers(one, 12) { session.scroll(one, at: middle, dx: 0, dy: $0 % 2 == 0 ? -60 : 40, phase: 0, momentum: 0) }
        check(ms.count >= 9, String(format: "scrolling: sent to picture shown p50 %.1f p95 %.1f ms (%d of 12)", percentile(ms, 0.5), percentile(ms, 0.95), ms.count))
        printImage(short + "-resized", w, side: 640)
        if short == "systempreferences" {
            session.focus(one)
            for _ in 0..<8 { session.scroll(one, at: middle, dx: 0, dy: 200, phase: 0, momentum: 0); pump(0.05) }
            pump(1.5)
            func pane() -> [Int] {
                guard let image = w.last else { return [] }
                return stride(from: 0.35, to: 0.95, by: 0.01).flatMap { x in
                    stride(from: 0.2, to: 0.95, by: 0.02).map { y in pixel(image, Int(Double(w.width) * x), Int(Double(w.height) * y)).1 }
                }
            }
            func click(_ p: CGPoint) -> (changed: Int, of: Int) {
                let before = pane()
                session.move(one, to: p)
                pump(0.3)
                session.button(0, down: true, one, at: p)
                pump(0.08)
                session.button(0, down: false, one, at: p)
                pump(4)
                let after = pane()
                return before.count == after.count ? (zip(before, after).filter { abs($0 - $1) > 12 }.count, before.count) : (0, 1)
            }
            let row = CGPoint(x: middle.x, y: 250), item = CGPoint(x: 90, y: 388)
            // macOS 26 can lose the first clicks in a pane that has just come, the pointer's too.
            var opened = click(row), clicks = 1
            while opened.changed * 20 <= opened.of, clicks < 3 { opened = click(row); clicks += 1 }
            check(opened.changed * 20 > opened.of, "a click on a row in the pane opens it: \(opened.changed) of \(opened.of) points changed, click \(clicks)")
            printImage(short + "-row", w, side: 640)
            let other = click(item)
            check(other.changed * 20 > other.of, "a click in the sidebar opens another pane: \(other.changed) of \(other.of) points changed")
            if !byPointer {
                session.act(.sparePointer)
                session.focus(one)
                pump(1)
                let back = click(CGPoint(x: 90, y: 374))
                let first = click(row), second = first.changed * 20 > first.of ? (changed: 1, of: 1) : click(row)
                print("          past the pointer: the sidebar \(back.changed * 20 > back.of ? "answers" : "does not"), "
                    + "a row \(first.changed * 20 > first.of ? "opens" : second.changed * 20 > second.of ? "opens at the second click" : "does not open")")
            }
            printImage(short + "-sidebar", w, side: 640)
        }
    }
    check(badges() == 0, "no sharing badge over its title-bar buttons")
    if short == "finder" {
        // The viewer goes away with the pointer there borrowed and a button held; the next app shows that macrdp lives.
        let empty = CGPoint(x: w.state.frame.width * 0.6, y: w.state.frame.height - 60)
        session.gesture(RemoteGesture(RemoteGesture.lookUp, phase: 0), one, at: empty)
        session.button(0, down: true, one, at: empty)
        session.gesture(RemoteGesture(RemoteGesture.lookUp, phase: 0), one, at: empty)
        pump(0.45)
        finishUp()
    }
    let quit = uptimeNs()
    session.act(.quit)
    check(wait(15) { lastApp?.state == .gone }, String(format: "it quits, after %.1f s: ", Double(uptimeNs() - quit) / 1e9) + "\(windows.values.map(describe))")
    finishUp()
}

// MARK: The apps there

check(wait(10) { welcome != nil || closed != nil } && welcome != nil, "signed in (\(closed ?? "protocol \(welcome?.version ?? 0)"))")
if welcome == nil { finishUp() }
if let id = arg("--tour") { tour(id) }
var list: [[String: Any]] = []
session.request("apps.list") { r in
    if case .success(let (j, _)) = r { DispatchQueue.main.async { list = j["apps"] as? [[String: Any]] ?? [] } }
}
wait(10) { !list.isEmpty }
let textEdit = list.first { $0["bundleId"] as? String == "com.apple.TextEdit" }
check(textEdit != nil, "TextEdit is among the \(list.count) apps listed")
var icon = Data()
session.request("apps.icon", ["path": textEdit?["path"] as? String ?? "", "size": 128]) { r in
    if case .success(let (_, png)) = r { DispatchQueue.main.async { icon = png } }
}
check(wait(5) { !icon.isEmpty } && NSBitmapImageRep(data: icon)?.pixelsWide == 128, "TextEdit's icon")

// MARK: One window

let opening = uptimeNs()
session.open(app: appPath, screen: CGSize(width: 1440, height: 900), scale: 2)
check(wait(15) { app != nil }, "the app opened: \(app?.name ?? lastApp?.why ?? "no answer")")
if app == nil { finishUp() }
guard let first = newWindow(attached: false, after: [], within: 10) else {
    check(false, "its window came")
    finishUp()
}
check(true, String(format: "its window came %.0f ms after asking", Double(first.firstNs - opening) / 1e6))
wait(3) { shm = Shm(); return shm != nil }
pump(1)
let one = first.state.id
check(shm?.number(1) == one, "it is window number \(one)")
check(first.state.title == "Test Window 1", "its title: \(first.state.title)")
check(first.state.flags.contains([.resizable, .minimisable, .closable]), "it can be resized, minimised and closed")
check(wait(2) { first.width == Int((first.state.frame.width * first.state.scale).rounded()) && first.height == Int((first.state.frame.height * first.state.scale).rounded()) },
      "its picture is \(first.width)x\(first.height) for \(first.state.frame.size) at \(first.state.scale)x")
check(alpha(first, 0, 0) == 0 && alpha(first, first.width / 2, first.height / 2) == 255,
      "its corner is clear (\(alpha(first, 0, 0))) and its middle is not (\(alpha(first, first.width / 2, first.height / 2)))")
printImage("window", first)
lock.lock(); measured[one] = 1; lock.unlock()

// Somebody at that Mac is using another app, over the lower right of this one.
let theirs = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
theirs.title = "Theirs"
theirs.isReleasedWhenClosed = false
let theirText = NSTextField(frame: NSRect(x: 20, y: 40, width: 260, height: 24))
theirs.contentView?.addSubview(theirText)
if !byPointer {
    theirs.setFrameTopLeftPoint(NSPoint(x: first.state.frame.maxX - 60, y: NSScreen.screens[0].frame.maxY - first.state.frame.maxY + 50))
    theirs.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    theirs.makeFirstResponder(theirText)
    check(wait(3) { NSApp.isActive && theirs.isKeyWindow }, "another app is in front there")
    CGWarpMouseCursorPosition(CGPoint(x: theirs.frame.midX, y: NSScreen.screens[0].frame.maxY - theirs.frame.midY))
}
measure("one window", [one])

let cover = NSWindow(contentRect: NSScreen.main!.frame, styleMask: .borderless, backing: .buffered, defer: false)
cover.backgroundColor = .orange
cover.isReleasedWhenClosed = false
cover.level = .normal
mark()
cover.orderFrontRegardless()
pump(1.5)
measure("covered by another app", [one])
print("          the app logged [\(newLog())]")
let k = first.state.scale
let pad1 = layout(1, "pad")
let padColour = pixel(first.last!, Int(pad1.x * k), Int(pad1.y * k))
check(padColour.2 > 230 && padColour.0 < 235, "the picture is the window's, not the cover's: \(padColour)")

// MARK: Input

mark()
session.focus(one)
pump(0.3)
before = MacState()
session.button(0, down: true, one, at: pad1)
session.button(0, down: false, one, at: pad1)
expect("down w1 pad 170,60 clicks 1", "a click reaches the covered window, where it was made")
expect("up w1 pad 170,60", "and its release")
print("          the app logged [\(newLog())]")
undisturbed("a click in a covered window")
cover.orderOut(nil)
pump(0.3)
mark()
for _ in 0..<2 { session.button(0, down: true, one, at: pad1); session.button(0, down: false, one, at: pad1) }
expect("clicks 2", "a double click")
mark()
session.button(0, down: true, one, at: pad1)
for i in 1...10 { session.move(one, to: CGPoint(x: pad1.x + Double(i * 4), y: pad1.y)); pump(0.01) }
session.button(0, down: false, one, at: CGPoint(x: pad1.x + 40, y: pad1.y))
expect("drag w1 pad 210,60", "a drag inside the window")
mark()
session.scroll(one, at: pad1, dx: 0, dy: -30, phase: 0, momentum: 0)
expect("scroll w1", "a scroll")
mark()
session.gesture(RemoteGesture(RemoteGesture.magnify, phase: 1), one, at: pad1)
session.gesture(RemoteGesture(RemoteGesture.magnify, phase: 2, value: 0.25), one, at: pad1)
session.gesture(RemoteGesture(RemoteGesture.magnify, phase: 3), one, at: pad1)
expect("magnify w1 0.250 phase 4", "a pinch")
session.gesture(RemoteGesture(RemoteGesture.rotate, phase: 1), one, at: pad1)
session.gesture(RemoteGesture(RemoteGesture.rotate, phase: 2, value: 7), one, at: pad1)
session.gesture(RemoteGesture(RemoteGesture.rotate, phase: 3), one, at: pad1)
expect("rotate w1 7.00 phase 4", "a turn")
session.gesture(RemoteGesture(RemoteGesture.smartMagnify), one, at: pad1)
expect("smartmagnify w1", "a double tap for smart zoom")
session.gesture(RemoteGesture(RemoteGesture.pageSwipe, x: 1), one, at: pad1)
expect("swipe w1 1,0", "a swipe to the previous page")
mark()
session.key(0x00, down: true); session.key(0x00, down: false)
expect("key w1 0 'a'", "a key")
mark()
let press = layout(1, "Press")
session.button(0, down: true, one, at: press); session.button(0, down: false, one, at: press)
expect("pressed w1", "a button")
mark()
let field = layout(1, "field")
session.button(0, down: true, one, at: field); session.button(0, down: false, one, at: field)
pump(0.2)
for c: UInt16 in [0x04, 0x22] { session.key(c, down: true); session.key(c, down: false) }
expect("text w1 'hi'", "typing in a field")
undisturbed("all that")
mark()
for x in stride(from: -40.0, through: 0, by: 8) {
    session.move(one, to: CGPoint(x: pad1.x + x, y: pad1.y))
    pump(0.03)
}
expect("move w1 pad 170,60", "hovering")
mark()
session.leave(one)
if !byPointer { expect("exited w1 pad", "hovering ends outside the window") }
undisturbed("hovering")

drags = []
mark()
let title = CGPoint(x: first.state.frame.width / 2 + 60, y: 14)
let asked = uptimeNs()
session.button(0, down: true, one, at: title)
check(wait(1) { drags.contains(one) }, String(format: "a press on the title bar moves the window here, told in %.1f ms", Double(uptimeNs() - asked) / 1e6))
session.button(0, down: false, one, at: title)
drags = []
session.button(0, down: true, one, at: press); session.button(0, down: false, one, at: press)
pump(0.3)
check(drags.isEmpty, "a press on a button does not")

// MARK: Size

mark()
let from = uptimeNs()
resetMeasures()
session.resize(one, to: CGSize(width: 600, height: 430))
expect("resized w1 600x430", "the window takes a new size")
let want = (Int(600 * k), Int(430 * k))
check(wait(2) { first.width == want.0 && first.height == want.1 }, "its picture has it: \(first.width)x\(first.height)")
if let hit = sizes.first(where: { $0.width == want.0 && $0.height == want.1 }) {
    let ms = Double(hit.ns - from) / 1e6
    results["resize"] = ms
    check(ms < 3000, String(format: "the first picture of that size came after %.0f ms", ms))
}
resetMeasures()
var wanted: [(UInt64, Int)] = []
for i in 0..<60 {
    let w = 600 + i * 3
    session.resize(one, to: CGSize(width: Double(w), height: 430 + Double(i)))
    wanted.append((uptimeNs(), Int(Double(w) * k)))
    pump(1.0 / 60)
}
check(wait(3) { first.width == Int(777 * k) && first.height == Int(489 * k) }, "a window dragged to 777x489 ends there: \(first.width)x\(first.height)")
lock.lock()
let during = sizes.filter { $0.window == one }
lock.unlock()
var behind: [Double] = []
for s in during { if let w = wanted.last(where: { $0.1 <= s.width }), s.ns > w.0 { behind.append(Double(s.ns - w.0) / 1e6) } }
let distinct = Set(during.map(\.width)).count
results["live resize"] = ["behind50": percentile(behind, 0.5), "sizes": distinct]
check(distinct >= 3, String(format: "while it was dragged: %d different sizes shown in 1 s, p50 %.0f ms behind", distinct, percentile(behind, 0.5)))
mark()
session.resize(one, to: CGSize(width: 100, height: 100))
expect("resized w1 300x", "it does not go under its smallest size")
session.resize(one, to: CGSize(width: 460, height: 328))
wait(2) { first.width == Int(460 * k) }

check(badges() == 0, "no sharing badge over its title-bar buttons")

// MARK: What belongs to a window

func openAttached(_ what: String, _ act: () -> Void) -> Seen? {
    let known = Set(windows.keys)
    let t = uptimeNs()
    act()
    guard let w = newWindow(attached: true, after: known) else {
        check(false, "\(what) came: \(windows.values.map { "\($0.state.id) \($0.state.attached) \($0.pictures)" }.joined(separator: ", "))")
        return nil
    }
    let ms = Double(w.firstNs - t) / 1e6
    results[what] = ms
    let size = w.state.frame.size, scale = w.state.scale
    check(abs(Double(w.width) - size.width * scale) < 2 && abs(Double(w.height) - size.height * scale) < 2 || w.pictures == 0,
          "its picture is \(w.width)x\(w.height) for \(size) at \(scale)x")
    check(w.state.parent == one, String(format: "%@ came, attached to its window, %.0f ms after the click (%dx%d at %.0f,%.0f from it)", what, ms, w.width, w.height,
                                        w.state.frame.minX - first.state.frame.minX, w.state.frame.minY - first.state.frame.minY))
    pump(0.6)
    check(abs(Double(w.width) - size.width * scale) < 2 && abs(Double(w.height) - size.height * scale) < 2,
          "and stays so: \(w.width)x\(w.height)")
    printImage(what.replacingOccurrences(of: " ", with: "-"), w, side: 300)
    return w
}

/// The pointer comes to a place as a hand brings it.
func reach(_ p: CGPoint) {
    for x in stride(from: -40.0, through: 0, by: 8) {
        session.move(one, to: CGPoint(x: p.x + x, y: p.y))
        pump(0.03)
    }
}
func tellState() {
    command("state 1")
    pump(0.3)
    print("          the app logged [\(newLog())]")
}
mark()
if let menu = openAttached("a context menu", {
    session.button(1, down: true, one, at: pad1); session.button(1, down: false, one, at: pad1)
}) {
    check(menu.state.flags.contains(.onTop), "it goes above everything")
    let item = CGPoint(x: 50, y: menu.state.frame.height * 0.42)
    session.move(menu.state.id, to: item)
    pump(0.2)
    session.button(0, down: true, menu.state.id, at: item); session.button(0, down: false, menu.state.id, at: item)
    expect("picked w1 'Context 3'", "a click picks its item")
    check(wait(2) { gone.contains(menu.state.id) }, "it goes away")
}
mark()
let popup = layout(1, "popup")
if let menu = openAttached("a pop-up button's menu", { session.button(0, down: true, one, at: popup); session.button(0, down: false, one, at: popup) }) {
    pump(0.2)
    session.key(0x7D, down: true); session.key(0x7D, down: false)
    pump(0.1)
    session.key(0x24, down: true); session.key(0x24, down: false)
    expect("popup w1", "the keyboard picks from it")
    wait(2) { gone.contains(menu.state.id) }
}
let pop = layout(1, "Popover")
if let p = openAttached("a popover", { session.button(0, down: true, one, at: pop); session.button(0, down: false, one, at: pop) }) {
    session.button(0, down: true, one, at: pad1); session.button(0, down: false, one, at: pad1)
    check(wait(2) { gone.contains(p.state.id) }, "it closes when its window is clicked")
}
mark()
let sheetButton = layout(1, "Sheet")
if let s = openAttached("a sheet", { session.button(0, down: true, one, at: sheetButton); session.button(0, down: false, one, at: sheetButton) }) {
    session.key(0x24, down: true); session.key(0x24, down: false)
    expect("sheet w1 closed 1000", "Return answers it")
    check(wait(2) { gone.contains(s.state.id) }, "it goes away")
}
let tip = layout(1, "Press")
mark()
if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
    // There they come now and then, with that Mac's own pointer too.
    let known = Set(windows.keys)
    reach(tip)
    print("          a tooltip: \(newWindow(attached: true, after: known) == nil ? "none" : "came")")
    tellState()
    session.move(one, to: CGPoint(x: tip.x, y: tip.y + 60))
    pump(1)
} else if let t = openAttached("a tooltip", { reach(tip) }) {
    let off = CGPoint(x: t.state.frame.minX - first.state.frame.minX - tip.x, y: t.state.frame.minY - first.state.frame.minY - tip.y)
    check(abs(off.x) < 80 && abs(off.y) < 80, String(format: "it is by the pointer here: %.0f,%.0f from it", off.x, off.y))
    session.move(one, to: CGPoint(x: tip.x, y: tip.y + 60))
    check(wait(3) { gone.contains(t.state.id) }, "it goes once the pointer has left the button")
} else {
    tellState()
}

undisturbed("menus, a popover, a sheet and a tooltip")

func slide(from: CGPoint, to: CGPoint) {
    session.move(one, to: from)
    session.button(0, down: true, one, at: from)
    pump(0.05)
    for i in 1...12 {
        session.move(one, to: CGPoint(x: from.x + (to.x - from.x) * Double(i) / 12, y: from.y + (to.y - from.y) * Double(i) / 12))
        pump(0.02)
    }
    session.button(0, down: false, one, at: to)
}
mark()
let knob = layout(1, "slider")
slide(from: knob, to: CGPoint(x: knob.x + 60, y: knob.y))
expect("slider w1 100", "a slider follows a drag")
undisturbed("a slider")
mark()
slide(from: layout(1, "card"), to: layout(1, "drop"))
expect("dropped w1 'a card'", "drag and drop inside a window")
wait(4) { let now = MacState(); return now.pointer == before.pointer && now.front == before.front && now.others == before.others }
undisturbed("a drag and drop, once it ended,")

// MARK: The menu bar

var bar: [[String: Any]] = []
let menuAsked = uptimeNs()
var menuMs = 0.0
session.request("menu", ["pid": app!.pid]) { r in
    let ns = uptimeNs()
    if case .success(let (j, _)) = r { DispatchQueue.main.async { bar = j["items"] as? [[String: Any]] ?? []; menuMs = Double(ns - menuAsked) / 1e6 } }
}
wait(5) { !bar.isEmpty }
let test = bar.first { $0["title"] as? String == "Test" }
let items = test?["items"] as? [[String: Any]] ?? []
check(items.contains { $0["title"] as? String == "Say Hello" }, String(format: "the menu bar: %@ (%.0f ms)", bar.compactMap { $0["title"] as? String }.joined(separator: ", "), menuMs))
check(items.contains { $0["title"] as? String == "Not Now" && $0["enabled"] as? Bool == false }, "an item that can't be picked says so")
mark()
if let hello = items.first(where: { $0["title"] as? String == "Say Hello" }) {
    session.request("menu.press", ["pid": app!.pid, "path": hello["path"]!, "title": "Say Hello"]) { _ in }
    expect("menu 'Say Hello'", "picking an item picks it there")
}
mark()
session.key(0x37, down: true); session.key(0x11, down: true); session.key(0x11, down: false); session.key(0x37, down: false)
expect("menu 'Toggle Me' on", "a Command shortcut")

undisturbed("the menu bar")
mark()
session.act(.stepBack)
expect("resigned-key w1", "its window looks inactive while another app is used here")
mark()
session.focus(one)
expect("became-key w1", "and active again")

// MARK: Several windows

var known = Set(windows.keys)
mark()
session.key(0x37, down: true); session.key(0x2D, down: true); session.key(0x2D, down: false); session.key(0x37, down: false)
if let second = newWindow(attached: false, after: known, within: 4) {
    let two = second.state.id
    check(wait(2) { front == two }, "a second window came, in front")
    lock.lock(); measured[two] = 2; lock.unlock()
    pump(0.5)
    measure("two windows", [one, two])
    mark()
    session.focus(one)
    expect("became-key w1", "going back to the first")
    check(wait(2) { front == one }, "and it is in front there")
    mark()
    let pad2 = layout(2, "pad")
    session.scroll(two, at: pad2, dx: 0, dy: -30, phase: 0, momentum: 0)
    expect("scroll w2", "a scroll reaches the window behind")
    pump(1.2)
    check(front == one, "which stays behind here")
    mark()
    session.key(0x01, down: true); session.key(0x01, down: false)
    expect("key w1 1 's'", "and keys still go to the one in front")
    command("shift 2 -66 -57")
    command("size 2 1000 700")
    command("front 2")
    pump(1.5)
    for _ in 0..<3 {
        measure("covered by its own app", [one], seconds: 2)
        command("front 1")
        pump(0.6)
        command("front 2")
        pump(0.6)
    }
    command("size 2 460 328")
    command("shift 2 66 57")
    pump(0.5)
    command("title 2 Renamed")
    check(wait(2) { second.state.title == "Renamed" }, "a new title: \(second.state.title)")
    let before = second.state.frame
    command("shift 2 50 40")
    check(wait(2) { second.state.frame.minX - before.minX == 50 && !second.state.flags.contains(.ourDoing) }, "it moves by itself: \(second.state.frame.origin)")
    mark()
    session.act(.minimise, on: two)
    check(wait(4) { second.state.flags.contains(.minimised) }, "minimising it")
    let had = second.pictures
    session.act(.restore, on: two)
    check(wait(4) { !second.state.flags.contains(.minimised) && second.pictures > had }, "and bringing it back")
    pump(0.7)
    session.act(.close, on: two)
    check(wait(3) { gone.contains(two) }, "closing it")
} else { check(false, "Command-N opened a second window: \(newLog())") }

for _ in 0..<5 { command("new") }
wait(4) { windows.values.filter { !$0.state.attached && $0.pictures > 0 }.count >= 6 }
pump(1)
let several = windows.values.filter { !$0.state.attached }.map(\.state.id)
lock.lock()
for id in several { for n in 1...8 where shm?.number(n) == id { measured[id] = n } }
lock.unlock()
measure("\(several.count) windows", several)

check(badges() == 0, "still no sharing badge")

// MARK: Sound

do {
    mark()
    lock.lock(); soundBytes = 0; lock.unlock()
    let asked = uptimeNs()
    command("sound 1")
    if ProcessInfo.processInfo.environment["SOUND"] == "1" {
        func heard() -> Bool { lock.lock(); defer { lock.unlock() }; return soundBytes > 48_000 }
        func since(_ t: UInt64) -> Double { Double(uptimeNs() - t) / 1e6 }
        // From when the app plays it: a busy Mac can take seconds to get there.
        let plays = wait(10) { logged("sound started 1") }
        let began = uptimeNs()
        check(plays, String(format: "the app plays a sound %.0f ms after it is asked to", Double(began - asked) / 1e6) + (plays ? "" : ": the app logged [\(newLog())]"))
        if plays {
            wait(1.5, heard)
            let ms = since(began)
            check(heard(), String(format: "what the app plays: %d ms of it, %.0f ms after it began", soundBytes / 192, ms))
            wait(3) { logged("sound finished") }
            print("          the app logged [\(newLog())], and \(soundBytes / 192) ms were heard")
        }
    }
}

// MARK: The clipboard

let pb = NSPasteboard.general
func pack(_ text: String) -> Data {
    var w = MessageWriter(0)
    w.u16(1); w.u16(1); w.str("public.utf8-plain-text"); w.u32(UInt32(text.utf8.count)); w.raw(Data(text.utf8))
    return w.finished().dropFirst(5)
}
session.setClipboard(pack("from the viewer"))
check(wait(2) { pb.string(forType: .string) == "from the viewer" }, "text copied here is there")
clipboard = nil
pb.clearContents()
pump(0.15)
pb.setString("from the app", forType: .string)
check(wait(2) { clipboard.map { String(decoding: $0, as: UTF8.self).contains("from the app") } ?? false }, "text copied there is here")
check(cursors > 0, "the pointer's shape came")

// MARK: The end

session.act(.quit)
check(wait(5) { lastApp?.state == .gone }, "the app quits when asked, and says so")
finishUp()
