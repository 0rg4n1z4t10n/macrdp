// macrdp viewer: one connection to macrdp. Signs in, decodes and shows the
// picture, acknowledges each picture once decoded, keeps the server's clock
// in step for measuring latency, and sends input.

import CoreGraphics
import CoreVideo
import Foundation
import Network

public struct ViewerOptions {
    public var user = ""
    public var password = ""
    /// The name to ask the person at the Mac under to be let in, rather than with a password.
    public var askAs: String?
    public var codec: ViewerCodec = .auto
    public var fps: Int = 60
    public var inflight: Int = 2
    /// The largest picture wanted, in pixels (0: the Mac's full size).
    public var maxWidth: Int = 0
    public var maxHeight: Int = 0
    public var bitrateKbps: Int = 0
    public var video = true
    /// Pictures and input by UDP where that works.
    public var udp = true
    /// Decode to BGRA (the benchmark reads pixels).
    public var decodeBGRA = false
    /// Read the latency clock's strip from each picture.
    public var readClock = true
    public var trustNewCertificate = false
    /// The mode to start in, and the name shown on the remote Mac.
    public var mode: ViewerMode = .control
    public var name = ""
    public init() {}
}

/// What one second of the stream looked like.
public struct ViewerStats: CustomStringConvertible {
    public var fps: Double = 0
    public var mbps: Double = 0
    /// Server capture to decoded here, on the server's clock (median and 95th percentile).
    public var latencyMs: Double = 0
    public var latencyP95Ms: Double = 0
    public var encodeMs: Double = 0
    public var decodeMs: Double = 0
    public var networkMs: Double = 0 // capture to received, less encoding
    public var rttMs: Double = 0
    /// From the Mac's screen to decoded here, read from the latency clock's
    /// strip (macrdp's menu, Show the Latency Clock); 0 when it is not shown.
    public var clockLatencyMs: Double = 0
    public var clockLatencyP95Ms: Double = 0
    public var codec: ViewerCodec = .hevc
    public var width = 0
    public var height = 0
    /// Set while messages go by UDP.
    public var udp: LinkStats?

    public var description: String {
        String(format: "%dx%d %@ %.0f fps %.1f Mbit/s  latency %.1f ms (p95 %.1f)  encode %.1f  network %.1f  decode %.1f  rtt %.1f",
               width, height, codec.shortName, fps, mbps, latencyMs, latencyP95Ms, encodeMs, networkMs, decodeMs, rttMs)
            + (udp.map { String(format: "  UDP (%.1f%% lost, %llu recovered)", $0.lossRate * 100, $0.recovered) } ?? "  TCP")
            + (clockLatencyMs > 0 ? String(format: "  clock %.1f ms (p95 %.1f)", clockLatencyMs, clockLatencyP95Ms) : "")
    }
}

/// The offset between the server's clock and ours, from the ping with the shortest round trip.
final class ClockSync {
    private var samples: [(rtt: UInt64, offset: Int64)] = []
    private(set) var offset: Int64 = 0 // server minus ours
    private(set) var rtt: UInt64 = 0
    private(set) var valid = false

    func add(sent: UInt64, server: UInt64, received: UInt64) {
        guard received >= sent else { return }
        let rtt = received - sent
        let mid = Int64(bitPattern: sent &+ rtt / 2)
        samples.append((rtt, Int64(bitPattern: server) &- mid))
        if samples.count > 16 { samples.removeFirst() }
        let best = samples.min { $0.rtt < $1.rtt }!
        offset = best.offset
        self.rtt = rtt
        valid = true
    }

    /// Our clock reading in the server's clock.
    func toServer(_ ns: UInt64) -> UInt64 { UInt64(bitPattern: Int64(bitPattern: ns) &+ offset) }
    func toLocal(_ serverNs: UInt64) -> UInt64 { UInt64(bitPattern: Int64(bitPattern: serverNs) &- offset) }
}

public struct ViewerWelcome {
    public var width: Int
    public var height: Int
    public var codec: ViewerCodec
    /// The Mac's display, in points.
    public var displayWidth: Double
    public var displayHeight: Double
    public var hostName: String
    /// The protocol version macrdp speaks (2 and later: requests, as macrdp-mcp uses them).
    public var version: Int = 1
}

public final class ViewerSession {
    public let renderer: FrameRenderer?
    private let connection: ViewerConnection
    private let decoder = VideoDecoder()
    private let decodeQueue = DispatchQueue(label: "macrdp.viewer.decode", qos: .userInteractive)
    private let options: ViewerOptions
    private let clock = ClockSync()
    private var pingTimer: DispatchSourceTimer?
    private var welcomed = false
    private var needKeyframe = true
    private var decodeFailures = 0
    private var slowDecodes = 0
    private var decodedCount = 0

    // Statistics (decode queue).
    private var windowStart = uptimeNs()
    private var frames = 0
    private var bytes = 0
    private var latencies: [Double] = []
    private var encodeUs: UInt64 = 0
    private var decodeUs: UInt64 = 0
    private var networkMs: Double = 0
    private var clockLatencies: [Double] = []

    public private(set) var welcome: ViewerWelcome?
    public private(set) var codec: ViewerCodec = .hevc
    public let modes: ModeState

    private var ask: AskCode?
    private var endedWhy: String?

    // Callbacks, all on the main queue except onFrame.
    /// The person at the Mac is being asked: the code that their screen shows too, and how many seconds they have.
    public var onAsking: ((String, Int) -> Void)?
    public var onWelcome: ((ViewerWelcome) -> Void)?
    public var onClose: ((String?, String?) -> Void)? // message, a new certificate's fingerprint
    public var onStats: ((ViewerStats) -> Void)?
    /// The remote Mac said what this connection may do.
    public var onMode: (() -> Void)?
    public var onCursorShape: ((CGImage?, CGPoint) -> Void)?
    public var onCursorPosition: ((CGPoint) -> Void)?
    /// Each decoded picture, on the decoding thread: the image, when the
    /// server captured it (our clock), when it was decoded (our clock).
    public var onFrame: ((CVPixelBuffer, UInt64, UInt64, Bool) -> Void)?

    public init(endpoint: NWEndpoint, hostKey: String, options: ViewerOptions, renderer: FrameRenderer?) {
        self.options = options
        self.renderer = renderer
        modes = ModeState(options.mode, name: options.name)
        connection = ViewerConnection(endpoint: endpoint, hostKey: hostKey, trustNewCertificate: options.trustNewCertificate,
                                      asking: options.askAs != nil)
        decoder.wantBGRA = options.decodeBGRA
        decoder.onDecoded = { [weak self] image, info, decodedNs in self?.decoded(image, info, decodedNs) }
        decoder.onError = { [weak self] status in self?.decodeFailed(status) }
        connection.onReady = { [weak self] in self?.sendHello() }
        connection.onMessage = { [weak self] type, body in self?.received(type, body) }
        connection.onClose = { [weak self] error in
            guard let self else { return }
            self.pingTimer?.cancel()
            var fingerprint: String?
            var message = self.endedWhy ?? error?.description
            if case .certificateChanged(let fp)? = error { fingerprint = fp }
            if !self.welcomed && message == nil { message = "macrdp closed the connection." }
            DispatchQueue.main.async { self.onClose?(message, fingerprint) }
        }
    }

    public func start() { connection.start() }

    /// The Mac's certificate is not the one known here, and is not remembered yet. Only after asking to be let in.
    public var certificateIsNew: Bool { connection.certificateIsNew }
    /// Once someone has compared the code.
    public func rememberCertificate() { connection.rememberCertificate() }

    public func stop() {
        send { $0 = MessageWriter(Msg.releaseAll) }
        connection.cancel()
        pingTimer?.cancel()
        decodeQueue.async { self.decoder.invalidate() }
    }

    // MARK: Sending

    /// Until macrdp's welcome, nothing goes out but what signs in.
    private func send(_ build: (inout MessageWriter) -> Void) {
        var w = MessageWriter(0)
        build(&w)
        let type = w.data[w.data.startIndex + 4]
        guard welcome != nil || type == Msg.hello || type == Msg.askNumber else { return }
        connection.send(w.finished())
    }

    private func sendHello() {
        var flags = options.video ? HelloFlag.video : 0
        if VideoDecoder.canDecodeHEVC { flags |= HelloFlag.hevc | HelloFlag.hevc444 }
        if options.udp { flags |= HelloFlag.udp }
        if options.askAs != nil { flags |= HelloFlag.ask }
        send { w in
            w = MessageWriter(Msg.hello, capacity: 128)
            w.u16(1)
            w.u16(flags)
            w.u8(options.codec.rawValue)
            w.u8(UInt8(clamping: options.fps))
            w.u16(UInt16(clamping: options.inflight))
            w.u32(UInt32(clamping: options.maxWidth))
            w.u32(UInt32(clamping: options.maxHeight))
            w.u32(UInt32(clamping: options.bitrateKbps))
            w.str(options.askAs == nil ? options.user : "")
            w.str(options.askAs == nil ? options.password : "")
            if let name = options.askAs { w.str(name) }
        }
    }

    private func ping() {
        send { w in w = MessageWriter(Msg.ping); w.u64(uptimeNs()) }
    }

    private var controls: Bool { modes.mode == .control }

    public func setMode(_ m: ViewerMode) {
        if m != .control { releaseAll() }
        if let message = modes.want(m) { connection.send(message) }
    }

    private func guide(_ act: GuideAct, _ x: Double, _ y: Double) {
        send { w in w = MessageWriter(Msg.guide); w.u8(act.rawValue); w.f32(Float(x)); w.f32(Float(y)) }
    }

    /// The pointer went out of the picture.
    public func leave() { if modes.mode == .guide { guide(.leave, 0, 0) } }

    public func move(x: Double, y: Double) {
        if modes.mode == .guide { return guide(.move, x, y) }
        guard controls else { return }
        send { w in w = MessageWriter(Msg.move); w.f32(Float(x)); w.f32(Float(y)) }
    }

    /// button: 0 left, 1 right, 2 middle.
    public func button(_ button: Int, down: Bool, x: Double, y: Double) {
        if button == 0, modes.mode == .guide { return guide(down ? .press : .release, x, y) }
        guard controls else { return }
        send { w in
            w = MessageWriter(Msg.button); w.u8(UInt8(clamping: button)); w.u8(down ? 1 : 0)
            w.f32(Float(x)); w.f32(Float(y))
        }
    }

    /// Pixel deltas as NSEvent's scrollingDeltaX/Y. phase: 0 none, 1 began, 2 changed, 3 ended,
    /// 4 cancelled, 5 may begin; momentum: 0 none, 1 began, 2 changed, 3 ended.
    public func scroll(dx: Double, dy: Double, phase: Int = 0, momentum: Int = 0) {
        guard controls else { return }
        send { w in
            w = MessageWriter(Msg.scroll); w.f32(Float(dx)); w.f32(Float(dy))
            w.u8(UInt8(clamping: phase)); w.u8(UInt8(clamping: momentum))
        }
    }

    /// At the pointer.
    public func gesture(_ g: RemoteGesture) {
        guard controls, welcome?.takesGestures == true else { return }
        send { w in w = MessageWriter(Msg.gesture); g.write(&w) }
    }

    /// A Mac virtual key code.
    public func key(_ code: UInt16, down: Bool) {
        guard controls else { return }
        send { w in w = MessageWriter(Msg.key); w.u16(code); w.u8(down ? 1 : 0) }
    }

    public func text(_ s: String) {
        guard controls else { return }
        send { w in w = MessageWriter(Msg.text, capacity: 16 + s.utf8.count); w.str(s) }
    }

    public func releaseAll() { send { $0 = MessageWriter(Msg.releaseAll) } }

    public func requestCodec(_ codec: ViewerCodec) {
        guard codec != .auto else { return }
        send { w in w = MessageWriter(Msg.codec); w.u8(codec.rawValue) }
    }

    // MARK: Receiving (network queue)

    private func received(_ type: UInt8, _ body: Data) {
        let signsIn = [Msg.welcome, Msg.askCommitment, Msg.askReveal, Msg.ended].contains(type)
        guard welcomed || signsIn else { return }
        var r = MessageReader(body)
        switch type {
        case Msg.welcome:
            let version = Int(r.u16())
            let ok = r.u8() == 1
            let message = r.str()
            let width = Int(r.u32()), height = Int(r.u32())
            let codec = ViewerCodec(rawValue: r.u8()) ?? .hevc
            let dw = Double(r.f32()), dh = Double(r.f32())
            let host = r.str()
            guard ok, options.askAs == nil || ask?.revealed == true else {
                connection.cancel()
                let why = options.askAs != nil ? "\(host) runs an older macrdp, which can't be asked. Update it there, or sign in with the password."
                    : message.isEmpty ? "Sign-in failed." : message
                DispatchQueue.main.async { self.onClose?(why, nil) }
                return
            }
            welcomed = true
            self.codec = codec
            var w = ViewerWelcome(width: width, height: height, codec: codec, displayWidth: dw, displayHeight: dh, hostName: host)
            w.version = version
            welcome = w
            if let message = modes.welcomed(version: version) { connection.send(message) }
            DispatchQueue.main.async { self.onWelcome?(w) }
            startPings()
        case Msg.askCommitment:
            guard options.askAs != nil, ask == nil, let secret = connection.secret(label: AskCode.label, count: AskCode.size),
                  let a = AskCode(secret: secret, commitment: Data(r.rest())) else { return askFailed() }
            ask = a
            send { w in w = MessageWriter(Msg.askNumber, capacity: 64); w.raw(a.number) }
        case Msg.askReveal:
            let number = Data(r.bytes(AskCode.size))
            let seconds = Int(r.u16())
            guard !r.bad, let code = ask?.reveal(number) else { return askFailed() }
            DispatchQueue.main.async { self.onAsking?(code, seconds) }
        case Msg.ended:
            endedWhy = r.str()
            connection.cancel()
        case Msg.modeNow:
            modes.received(body)
            DispatchQueue.main.async { self.onMode?() }
        case Msg.pong:
            let sent = r.u64(), server = r.u64()
            clock.add(sent: sent, server: server, received: uptimeNs())
        case Msg.format:
            let codec = ViewerCodec(rawValue: r.u8()) ?? .hevc
            let width = Int(r.u32()), height = Int(r.u32())
            let count = Int(r.u8())
            var sets: [Data] = []
            for _ in 0..<count {
                let n = Int(r.u16())
                sets.append(Data(r.bytes(n)))
            }
            guard !r.bad else { return }
            decodeQueue.async {
                if !self.decoder.setFormat(codec: codec, parameterSets: sets) {
                    self.decodeFailed(-1)
                    return
                }
                self.codec = codec
                if var w = self.welcome, w.width != width || w.height != height || w.codec != codec {
                    w.width = width; w.height = height; w.codec = codec
                    self.welcome = w
                    DispatchQueue.main.async { self.onWelcome?(w) }
                }
            }
        case Msg.frame:
            let number = r.u32()
            let flags = r.u8()
            let capture = r.u64()
            let encodeUs = r.u32(), waitUs = r.u32()
            let payload = r.rest()
            guard !r.bad else { return }
            let info = FrameInfo(number: number, keyframe: flags & 1 != 0, refresh: flags & 2 != 0, captureNs: capture,
                                 encodeUs: encodeUs, waitUs: waitUs, receivedNs: uptimeNs(), bytes: payload.count + 30)
            decodeQueue.async { self.decode(payload, info) }
        case Msg.cursorShape:
            let w = Int(r.u16()), h = Int(r.u16()), hx = Double(r.u16()), hy = Double(r.u16())
            let pixels = r.rest()
            let image = w > 0 && h > 0 && pixels.count >= w * h * 4 ? Self.cursorImage(pixels, w, h) : nil
            DispatchQueue.main.async { self.onCursorShape?(image, CGPoint(x: hx, y: hy)) }
        case Msg.cursorPos:
            let x = Double(r.f32()), y = Double(r.f32())
            DispatchQueue.main.async { self.onCursorPosition?(CGPoint(x: x, y: y)) }
        default:
            onOtherMessage?(type, body)
        }
    }

    private func askFailed() {
        endedWhy = "This connection could not be checked at both ends, so nobody was asked."
        connection.cancel()
    }

    /// Messages this session does not handle itself (a request's response),
    /// on the network queue.
    var onOtherMessage: ((UInt8, Data) -> Void)?

    /// Sends a message built elsewhere (MessageWriter.finished()).
    func send(message: Data) { connection.send(message) }

    private func startPings() {
        let t = DispatchSource.makeTimerSource(queue: connection.queue)
        var count = 0
        t.schedule(deadline: .now(), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            count += 1
            // Ten quick ones to start, then one a second.
            if count <= 10 || count % 10 == 0 { self.ping() }
        }
        t.resume()
        pingTimer = t
    }

    static func cursorImage(_ pixels: Data, _ w: Int, _ h: Int) -> CGImage? {
        // BGRA with straight alpha.
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        var rgba = [UInt8](pixels.prefix(w * h * 4))
        for i in stride(from: 0, to: rgba.count, by: 4) { rgba.swapAt(i, i + 2) }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info, provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    // MARK: Decoding (decode queue)

    private func decode(_ payload: Data, _ info: FrameInfo) {
        if needKeyframe && !info.keyframe {
            // Still acknowledge, so the server keeps sending; it was asked for a keyframe.
            ack(info.number, decodeUs: 0)
            return
        }
        needKeyframe = false
        bytes += info.bytes
        decoder.decode(payload, info: info)
    }

    private func ack(_ number: UInt32, decodeUs: UInt32) {
        send { w in w = MessageWriter(Msg.ack); w.u32(number); w.u32(decodeUs) }
    }

    private func decoded(_ image: CVPixelBuffer, _ info: FrameInfo, _ decodedNs: UInt64) {
        renderer?.show(image)
        let decodeUs = UInt32(clamping: (decodedNs - min(info.receivedNs, decodedNs)) / 1000)
        ack(info.number, decodeUs: decodeUs)
        decodeFailures = 0
        decodedCount += 1
        let captureLocal = clock.valid ? clock.toLocal(info.captureNs) : 0
        onFrame?(image, captureLocal, decodedNs, info.refresh)
        if options.readClock, clock.valid, let w = welcome, w.displayWidth > 0,
           let shown = ClockStrip.read(image, pixelsPerPoint: Double(w.width) / w.displayWidth) {
            let ms = ClockStrip.latency(shown: shown, serverNs: clock.toServer(decodedNs))
            if ms < 5000 { clockLatencies.append(ms) }
        }

        frames += 1
        encodeUs += UInt64(info.encodeUs)
        self.decodeUs += UInt64(decodeUs)
        if clock.valid && !info.refresh && decodedNs > captureLocal {
            let ms = Double(decodedNs - captureLocal) / 1e6
            if ms < 5000 {
                latencies.append(ms)
                if info.receivedNs > captureLocal {
                    networkMs += max(0, Double(info.receivedNs - captureLocal) / 1e6 - Double(info.encodeUs + info.waitUs) / 1000)
                }
            }
        }
        // HEVC 4:4:4 decoded in software on a device that has no hardware
        // for it is too slow: fall back to 4:2:0.
        if codec == .hevc444 && decodeUs > 25_000 {
            slowDecodes += 1
            if slowDecodes == 20 { fallBack("4:4:4 decodes too slowly here") }
        }
        let now = uptimeNs()
        if now - windowStart >= 1_000_000_000 { report(now) }
    }

    private func decodeFailed(_ status: OSStatus) {
        decodeFailures += 1
        needKeyframe = true
        send { $0 = MessageWriter(Msg.keyframe) }
        if decodeFailures >= 3 && codec != .h264 {
            fallBack("decoding failed (\(status))")
        }
    }

    private func fallBack(_ why: String) {
        let next: ViewerCodec = codec == .hevc444 ? .hevc : .h264
        NSLog("macrdp viewer: %@, asking for %@", why, next.shortName)
        decodeFailures = 0
        slowDecodes = 0
        requestCodec(next)
    }

    private func report(_ now: UInt64) {
        let seconds = Double(now - windowStart) / 1e9
        var s = ViewerStats()
        s.fps = Double(frames) / seconds
        s.mbps = Double(bytes) * 8 / seconds / 1e6
        latencies.sort()
        if !latencies.isEmpty {
            s.latencyMs = latencies[latencies.count / 2]
            s.latencyP95Ms = latencies[min(latencies.count - 1, Int(Double(latencies.count) * 0.95))]
            s.networkMs = networkMs / Double(latencies.count)
        }
        if frames > 0 {
            s.encodeMs = Double(encodeUs) / Double(frames) / 1000
            s.decodeMs = Double(decodeUs) / Double(frames) / 1000
        }
        s.rttMs = Double(clock.rtt) / 1e6
        if !clockLatencies.isEmpty {
            clockLatencies.sort()
            s.clockLatencyMs = clockLatencies[clockLatencies.count / 2]
            s.clockLatencyP95Ms = clockLatencies[min(clockLatencies.count - 1, Int(Double(clockLatencies.count) * 0.95))]
        }
        s.codec = codec
        s.width = welcome?.width ?? 0
        s.height = welcome?.height ?? 0
        if let link = connection.linkStats, link.usable { s.udp = link }
        windowStart = now
        frames = 0; bytes = 0; latencies.removeAll(keepingCapacity: true); clockLatencies.removeAll(keepingCapacity: true); encodeUs = 0; decodeUs = 0; networkMs = 0
        DispatchQueue.main.async { self.onStats?(s) }
    }

    /// The server's clock now, for the latency clock strip.
    public func serverNow() -> UInt64? { clock.valid ? clock.toServer(uptimeNs()) : nil }
}
