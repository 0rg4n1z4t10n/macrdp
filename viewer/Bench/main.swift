// macrdp-bench: a headless macrdp viewer that measures the stream.
//
//   macrdp-bench --host 127.0.0.1 [--port 3399] [--user NAME] [--seconds 10]
//                [--codec auto|hevc444|hevc|h264] [--fps 60] [--size WxH]
//                [--latency FILE] [--min-frames N] [--expect-codec NAME]
//                [--ask NAME] [--ask-code FILE] [--try-files] [--move-test] [--json FILE] [--tcp] [--expect-udp] [--expect-tcp]
//
// --ask: asks the person at the Mac to be let in, and writes the code to FILE.
// The password comes from the MACRDP_PASSWORD environment variable. With
// --latency, it reads the colour of capturebench --animate's square in every
// picture and, from when capturebench drew that colour, measures latency
// from the screen to here by the pixels alone (both on one Mac). It also
// reads how sharp the one-pixel red and blue stripes came through (4:4:4
// keeps them apart; 4:2:0 blends them to purple).

import CoreGraphics
import CoreVideo
import Foundation
import Network

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}
func flag(_ name: String) -> Bool { CommandLine.arguments.contains(name) }

let host = arg("--host") ?? "127.0.0.1"
let port = UInt16(arg("--port") ?? "3399") ?? 3399
let seconds = Double(arg("--seconds") ?? "10") ?? 10
let minFrames = Int(arg("--min-frames") ?? "1") ?? 1
var options = ViewerOptions()
options.user = arg("--user") ?? NSUserName()
options.password = ProcessInfo.processInfo.environment["MACRDP_PASSWORD"] ?? ""
options.fps = Int(arg("--fps") ?? "60") ?? 60
options.askAs = arg("--ask")
options.decodeBGRA = true
options.trustNewCertificate = true
options.udp = !flag("--tcp")
switch arg("--codec") ?? "auto" {
case "hevc444": options.codec = .hevc444
case "hevc": options.codec = .hevc
case "h264": options.codec = .h264
default: options.codec = .auto
}
if let size = arg("--size") {
    let parts = size.split(separator: "x").compactMap { Int($0) }
    if parts.count == 2 { options.maxWidth = parts[0]; options.maxHeight = parts[1] }
}

// capturebench's shared memory (tools/latency_shm.h).
struct LatencyShm {
    let base: UnsafeRawPointer
    init?(path: String) {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        let m = mmap(nil, 4096, PROT_READ, MAP_SHARED, fd, 0)
        close(fd)
        guard let m, m != UnsafeMutableRawPointer(bitPattern: -1) else { return nil }
        base = UnsafeRawPointer(m)
    }
    func u32(_ off: Int) -> UInt32 { base.load(fromByteOffset: off, as: UInt32.self) }
    var valid: Bool { u32(0) == 0x6d72_6470 && u32(4) > 0 }
    var displayWidth: Int { Int(u32(4)) }
    var displayHeight: Int { Int(u32(8)) }
    var px: Int { Int(u32(12)) }
    var py: Int { Int(u32(16)) }
    func commitNs(_ level: Int) -> UInt64 {
        (base + 24 + level * 8).assumingMemoryBound(to: UInt64.self).pointee
    }
    var stripesX: Int { Int(u32(24 + 50 * 8)) }
    var stripesY: Int { Int(u32(24 + 50 * 8 + 4)) }
    var stripesSize: Int { Int(u32(24 + 50 * 8 + 8)) }
}

let shm = arg("--latency").flatMap { LatencyShm(path: $0) }
var pixelLatencies: [Double] = []
var stampLatencies: [Double] = []
var gaps: [Double] = [] // between one picture and the next, while the screen moves
var lastDecodedNs: UInt64 = 0
var unreadable = 0
var lastLevel = -1
var decoded = 0
var sharpness: Double = -1
var allStats: [ViewerStats] = []
var welcome: ViewerWelcome?
var codecsSeen = Set<String>()
var closedMessage: String?
var cursorMoves: [CGPoint] = []
let lock = NSLock()

func readFrame(_ image: CVPixelBuffer, captureNs: UInt64, decodedNs: UInt64, refresh: Bool) {
    lock.lock(); defer { lock.unlock() }
    decoded += 1
    if lastDecodedNs > 0, !refresh { gaps.append(Double(decodedNs - lastDecodedNs) / 1e6) }
    lastDecodedNs = decodedNs
    if !refresh, captureNs > 0, decodedNs > captureNs { stampLatencies.append(Double(decodedNs - captureNs) / 1e6) }
    guard let shm, shm.valid, CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA else { return }
    CVPixelBufferLockBaseAddress(image, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
    let w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image)
    let stride = CVPixelBufferGetBytesPerRow(image)
    guard let base = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return }
    let x = shm.px * w / shm.displayWidth, y = shm.py * h / shm.displayHeight
    if x < w, y < h {
        let g = Int(base[y * stride + x * 4 + 1])
        let i = (g - 20 + 2) / 4
        if g >= 18, i >= 0, i < 50 {
            if i != lastLevel {
                lastLevel = i
                let drawn = shm.commitNs(i)
                if drawn > 0, decodedNs > drawn, decodedNs - drawn < 2_000_000_000 {
                    pixelLatencies.append(Double(decodedNs - drawn) / 1e6)
                }
            }
        } else {
            unreadable += 1
        }
    }
    // The stripes, once the picture is still (a refresh), at full size only.
    if refresh, shm.stripesSize > 0, w == shm.displayWidth {
        let s = shm.stripesSize
        var sum = 0, n = 0
        for yy in (shm.stripesY + s / 4)..<(shm.stripesY + 3 * s / 4) where yy < h {
            for xx in (shm.stripesX + s / 4)..<(shm.stripesX + 3 * s / 4) where xx < w {
                let p = base + yy * stride + xx * 4
                sum += abs(Int(p[2]) - Int(p[0]))
                n += 1
            }
        }
        if n > 0 { sharpness = Double(sum) / Double(n) }
    }
}

let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
let session = ViewerSession(endpoint: endpoint, hostKey: "bench:\(host):\(port)", options: options, renderer: nil)
session.onFrame = { image, captureNs, decodedNs, refresh in readFrame(image, captureNs: captureNs, decodedNs: decodedNs, refresh: refresh) }
session.onAsking = { code, seconds in
    print("macrdp-bench: asking, code \(code), \(seconds) s")
    fflush(stdout)
    if let file = arg("--ask-code") { try? Data(code.utf8).write(to: URL(fileURLWithPath: file)) }
}
session.onOtherMessage = { type, body in
    guard type == Msg.response else { return }
    var r = MessageReader(body)
    _ = r.u32()
    print("macrdp-bench: files: \(r.u8() == 1 ? "listed" : r.str())")
    fflush(stdout)
}
session.onWelcome = { w in
    if flag("--try-files") {
        var m = MessageWriter(Msg.request)
        m.u32(1); m.str("file.list"); m.u32(0)
        session.send(message: m.finished())
    }
    welcome = w
    print("macrdp-bench: connected to \(w.hostName): \(w.width)x\(w.height) \(w.codec.shortName), display \(Int(w.displayWidth))x\(Int(w.displayHeight)) points")
    fflush(stdout)
}
session.onStats = { s in
    allStats.append(s)
    codecsSeen.insert(s.codec.shortName)
    print("macrdp-bench: \(s)")
    fflush(stdout)
}
session.onCursorPosition = { p in cursorMoves.append(p) }
var done = false
session.onClose = { message, _ in
    closedMessage = message ?? "closed"
    done = true
}
session.start()

let start = Date()
var moveSent = false
while !done && Date().timeIntervalSince(start) < seconds {
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    if flag("--move-test"), !moveSent, let w = welcome, Date().timeIntervalSince(start) > 2 {
        moveSent = true
        session.move(x: Double(w.width) * 0.25, y: Double(w.height) * 0.25)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            session.move(x: Double(w.width) * 0.5, y: Double(w.height) * 0.5)
        }
    }
}
session.stop()
RunLoop.main.run(until: Date().addingTimeInterval(0.3))

func pct(_ a: [Double], _ p: Double) -> Double {
    guard !a.isEmpty else { return .nan }
    let s = a.sorted()
    return s[min(s.count - 1, Int(Double(s.count) * p))]
}

lock.lock()
let fpsAvg = allStats.isEmpty ? 0 : allStats.map(\.fps).reduce(0, +) / Double(allStats.count)
let mbpsAvg = allStats.isEmpty ? 0 : allStats.map(\.mbps).reduce(0, +) / Double(allStats.count)
let encode = allStats.isEmpty ? 0 : allStats.map(\.encodeMs).reduce(0, +) / Double(allStats.count)
let decode = allStats.isEmpty ? 0 : allStats.map(\.decodeMs).reduce(0, +) / Double(allStats.count)
print(String(format: "macrdp-bench: %d pictures, %.1f fps, %.1f Mbit/s, encode %.1f ms, decode %.1f ms, codec %@",
             decoded, fpsAvg, mbpsAvg, encode, decode, codecsSeen.sorted().joined(separator: ", ")))
if let u = allStats.last?.udp {
    print(String(format: "macrdp-bench: by UDP: %.1f%% lost, %llu pieces recovered, datagrams of %d", u.lossRate * 100, u.recovered, u.datagramSize))
}
if !stampLatencies.isEmpty {
    print(String(format: "macrdp-bench: latency by timestamps (server capture -> decoded here): p50 %.1f ms, p95 %.1f ms, p99 %.1f ms, max %.1f ms (%d)",
                 pct(stampLatencies, 0.5), pct(stampLatencies, 0.95), pct(stampLatencies, 0.99), pct(stampLatencies, 1), stampLatencies.count))
    print(String(format: "macrdp-bench: gaps between pictures: %d over 50 ms, longest %.0f ms", gaps.filter { $0 > 50 }.count, pct(gaps, 1)))
}
if shm != nil {
    print(String(format: "macrdp-bench: latency by pixels (drawn on screen -> decoded here): p50 %.1f ms, p95 %.1f ms, max %.1f ms (%d, %d unreadable)",
                 pct(pixelLatencies, 0.5), pct(pixelLatencies, 0.95), pct(pixelLatencies, 1), pixelLatencies.count, unreadable))
    if sharpness >= 0 { print(String(format: "macrdp-bench: colour stripes |R-B| %.0f of 255 (sharp above 150)", sharpness)) }
}
let clockStats = allStats.filter { $0.clockLatencyMs > 0 }
if !clockStats.isEmpty {
    print(String(format: "macrdp-bench: latency by the latency clock (Mac's screen -> decoded here): median of seconds %.1f ms, p95 %.1f ms (%d seconds)",
                 pct(clockStats.map(\.clockLatencyMs), 0.5), pct(clockStats.map(\.clockLatencyP95Ms), 0.5), clockStats.count))
}
if flag("--move-test") {
    let last = cursorMoves.last
    print("macrdp-bench: pointer moves reported: \(cursorMoves.count), last \(last.map { "\(Int($0.x)),\(Int($0.y))" } ?? "none")")
}
var rc: Int32 = 0
if flag("--expect-clock"), clockStats.isEmpty { print("macrdp-bench: error: the latency clock was not read"); rc = 1 }
if let m = closedMessage, decoded == 0 { print("macrdp-bench: \(m)"); rc = 1 }
if decoded < minFrames { print("macrdp-bench: error: only \(decoded) pictures (wanted \(minFrames))"); rc = 1 }
let byUDP = allStats.last?.udp != nil
if flag("--expect-udp"), !byUDP { print("macrdp-bench: error: the pictures did not come by UDP"); rc = 1 }
if flag("--expect-tcp"), byUDP { print("macrdp-bench: error: the pictures came by UDP"); rc = 1 }
if let want = arg("--expect-codec"), !codecsSeen.contains(want) {
    print("macrdp-bench: error: expected \(want), got \(codecsSeen.sorted())"); rc = 1
}
if flag("--move-test"), let w = welcome {
    let ok = cursorMoves.contains { abs($0.x - Double(w.width) * 0.5) < 3 && abs($0.y - Double(w.height) * 0.5) < 3 }
    if !ok { print("macrdp-bench: error: the pointer did not go where the viewer sent it"); rc = 1 }
}
if let json = arg("--json") {
    let out: [String: Any] = [
        "pictures": decoded, "fps": fpsAvg, "mbps": mbpsAvg, "encodeMs": encode, "decodeMs": decode,
        "latencyP50": pct(stampLatencies, 0.5).isNaN ? -1 : pct(stampLatencies, 0.5),
        "pixelLatencyP50": pct(pixelLatencies, 0.5).isNaN ? -1 : pct(pixelLatencies, 0.5),
        "stripes": sharpness, "codecs": codecsSeen.sorted(),
    ]
    if let d = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]) {
        try? d.write(to: URL(fileURLWithPath: json))
    }
}
lock.unlock()
exit(rc)
