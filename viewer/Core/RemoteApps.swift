// macrdp viewer: an app of the remote Mac, window by window
// (docs/viewer-protocol.md, Windows of an app).

import CoreGraphics
import CoreVideo
import Foundation
import Network

extension Msg {
    static let request: UInt8 = 12
    static let appOpen: UInt8 = 32
    static let windowFocus: UInt8 = 33
    static let windowSize: UInt8 = 34
    static let windowAction: UInt8 = 35
    static let windowAck: UInt8 = 36
    static let windowMove: UInt8 = 37
    static let windowButton: UInt8 = 38
    static let windowScroll: UInt8 = 39
    static let windowLeave: UInt8 = 44
    static let windowKeyframe: UInt8 = 40
    static let appAction: UInt8 = 41
    static let clipboard: UInt8 = 42
    static let windowGesture: UInt8 = 43

    static let response: UInt8 = 70
    static let app: UInt8 = 96
    static let window: UInt8 = 97
    static let windowGone: UInt8 = 98
    static let windowFormat: UInt8 = 99
    static let windowPicture: UInt8 = 100
    static let windowMask: UInt8 = 101
    static let windowDrag: UInt8 = 102
    static let windowFront: UInt8 = 103
    static let clipboardChanged: UInt8 = 104
    static let sound: UInt8 = 105
    static let windowStill: UInt8 = 106
}

public struct RemoteWindowFlags: OptionSet, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }
    public static let resizable = RemoteWindowFlags(rawValue: 1)
    public static let minimisable = RemoteWindowFlags(rawValue: 2)
    public static let closable = RemoteWindowFlags(rawValue: 4)
    public static let minimised = RemoteWindowFlags(rawValue: 8)
    public static let fullScreen = RemoteWindowFlags(rawValue: 16)
    public static let onTop = RemoteWindowFlags(rawValue: 32)
    /// Its frame changed because this side asked for a size.
    public static let ourDoing = RemoteWindowFlags(rawValue: 64)
}

public struct RemoteWindowState: Equatable, Sendable {
    public var id: UInt32
    /// The window it belongs to (a sheet, popover, menu or tooltip), or 0.
    public var parent: UInt32
    /// The window whose place it takes (another tab of it), or 0.
    public var instead: UInt32
    public var attached: Bool
    public var flags: RemoteWindowFlags
    /// Points, from the top left of the remote screen.
    public var frame: CGRect
    /// Remote pixels a point.
    public var scale: Double
    public var title: String
}

public enum RemoteAppState: UInt8, Sendable {
    case running = 1, gone, failed, hidden, shown
}

public struct RemoteAppInfo: Sendable {
    public var state: RemoteAppState
    public var pid: Int
    public var name: String
    public var bundleId: String
    public var why: String
}

public enum RemoteWindowAction: UInt8, Sendable {
    case close = 1, minimise, restore, zoom, fullScreen, leaveFullScreen
}

public enum RemoteAppAction: UInt8, Sendable {
    case activate = 1, hide, unhide, quit
    /// Another app is in use here: its windows are to look inactive.
    case stepBack
    /// The remote Mac's pointer and front app are used for this app, or left alone.
    case usePointer, sparePointer
}

/// One decoded picture of a window. The window is the top left part of the image.
public struct RemoteWindowPicture {
    public var window: UInt32
    public var image: CVPixelBuffer
    public var width: Int
    public var height: Int
    /// How transparent each pixel is, when that changed: an 8-bit image, or nil for opaque.
    public var maskChanged: Bool
    public var mask: CGImage?
    public var refresh: Bool
    /// On this side's clock (ns); capturedNs is 0 until the clocks are in step.
    public var capturedNs: UInt64
    public var decodedNs: UInt64
    public var encodeUs: UInt32
    public var decodeUs: UInt32
}

public final class RemoteAppSession {
    public struct Options {
        public var user = ""
        public var password = ""
        public var codec: ViewerCodec = .auto
        public var fps = 60
        public var inflight = 2
        public var bitrateKbps = 0
        public var trustNewCertificate = false
        public var udp = true
        public var mode: ViewerMode = .control
        public var name = ""
        public init() {}
    }

    /// Everything below except onPicture and onSound is called on the main queue, in the order it came.
    public var onWelcome: ((ViewerWelcome) -> Void)?
    public var onClose: ((String?) -> Void)?
    public var onApp: ((RemoteAppInfo) -> Void)?
    public var onWindow: ((RemoteWindowState) -> Void)?
    public var onWindowGone: ((UInt32) -> Void)?
    /// The press just sent was on the window's title bar: move the window here.
    public var onDrag: ((UInt32) -> Void)?
    /// The remote app's key window changed.
    public var onFront: ((UInt32) -> Void)?
    public var onCursorShape: ((CGImage?, CGPoint) -> Void)?
    public var onClipboard: ((Data) -> Void)?
    /// 48 kHz stereo, 16 bits, interleaved; on the network queue.
    public var onSound: ((Data) -> Void)?
    /// On the window's decoding queue.
    public var onPicture: ((RemoteWindowPicture) -> Void)?

    /// Why it closed, when the Mac's certificate is not the one it had: its new fingerprint.
    public private(set) var changedCertificate: String?

    public private(set) var signInRefused = false

    public let modes: ModeState
    /// The remote Mac said what this connection may do.
    public var onMode: (() -> Void)?

    private let connection: ViewerConnection
    private let options: Options
    private let clock = ClockSync()
    private var pingTimer: DispatchSourceTimer?
    private var welcomed = false
    private var takesGestures = false
    private var videos: [UInt32: Video] = [:] // network queue

    private let lock = NSLock()
    private var nextRequest: UInt32 = 1
    private var requests: [UInt32: (Result<([String: Any], Data), Error>) -> Void] = [:]

    public init(endpoint: NWEndpoint, hostKey: String, options: Options) {
        self.options = options
        modes = ModeState(options.mode, name: options.name)
        connection = ViewerConnection(endpoint: endpoint, hostKey: hostKey, trustNewCertificate: options.trustNewCertificate)
        connection.onReady = { [weak self] in self?.sendHello() }
        connection.onMessage = { [weak self] type, body in self?.received(type, body) }
        connection.onClose = { [weak self] error in
            guard let self else { return }
            self.pingTimer?.cancel()
            for v in self.videos.values { v.stop() }
            self.videos.removeAll()
            self.lock.lock()
            let waiting = self.requests.values.map { $0 }
            self.requests.removeAll()
            self.lock.unlock()
            for done in waiting { done(.failure(ConnectionError.closed)) }
            if case .certificateChanged(let fp)? = error { self.changedCertificate = fp }
            let message = error?.description ?? (self.welcomed ? nil : "macrdp closed the connection.")
            DispatchQueue.main.async { self.onClose?(message) }
        }
    }

    public func start() { connection.start() }

    public func stop() {
        releaseAll()
        connection.cancel()
    }

    // MARK: Sending

    private func send(_ type: UInt8, capacity: Int = 32, _ build: (inout MessageWriter) -> Void = { _ in }) {
        var w = MessageWriter(type, capacity: capacity)
        build(&w)
        connection.send(w.finished())
    }

    private func sendHello() {
        var flags: UInt16 = 8
        if VideoDecoder.canDecodeHEVC { flags |= HelloFlag.hevc | HelloFlag.hevc444 }
        if options.udp { flags |= HelloFlag.udp }
        send(Msg.hello, capacity: 128) { w in
            w.u16(3)
            w.u16(flags)
            w.u8(options.codec.rawValue)
            w.u8(UInt8(clamping: options.fps))
            w.u16(UInt16(clamping: options.inflight))
            w.u32(0)
            w.u32(0)
            w.u32(UInt32(clamping: options.bitrateKbps))
            w.str(options.user)
            w.str(options.password)
        }
    }

    /// app: a bundle identifier or a path on the remote Mac. The size and scale are this screen's.
    public func open(app: String, screen: CGSize, scale: Double) {
        send(Msg.appOpen) { w in
            w.str(app)
            w.f32(Float(screen.width))
            w.f32(Float(screen.height))
            w.f32(Float(scale))
        }
    }

    private var controls: Bool { modes.mode == .control }

    public func setMode(_ m: ViewerMode) {
        if m != .control { releaseAll() }
        if let message = modes.want(m) { connection.send(message) }
    }

    private func guide(_ act: GuideAct, _ window: UInt32, _ p: CGPoint) {
        send(Msg.windowGuide) { w in w.u32(window); w.u8(act.rawValue); w.f32(Float(p.x)); w.f32(Float(p.y)) }
    }

    /// Sends a message built elsewhere (MessageWriter.finished()).
    func send(message: Data) { connection.send(message) }

    public func focus(_ window: UInt32) { if controls { send(Msg.windowFocus) { $0.u32(window) } } }

    public func resize(_ window: UInt32, to size: CGSize) {
        guard controls else { return }
        send(Msg.windowSize) { w in w.u32(window); w.f32(Float(size.width)); w.f32(Float(size.height)) }
    }

    public func act(_ action: RemoteWindowAction, on window: UInt32) {
        guard controls else { return }
        send(Msg.windowAction) { w in w.u32(window); w.u8(action.rawValue) }
    }

    /// A whole new picture of a window.
    public func wantPicture(_ window: UInt32) { send(Msg.windowKeyframe) { $0.u32(window) } }

    public func act(_ action: RemoteAppAction) {
        guard controls || action.rawValue > RemoteAppAction.quit.rawValue else { return }
        send(Msg.appAction) { $0.u8(action.rawValue) }
    }

    /// Points from the window's top left.
    public func move(_ window: UInt32, to p: CGPoint) {
        if modes.mode == .guide { return guide(.move, window, p) }
        guard controls else { return }
        send(Msg.windowMove) { w in w.u32(window); w.f32(Float(p.x)); w.f32(Float(p.y)) }
    }

    /// The pointer went out of the window.
    public func leave(_ window: UInt32) {
        if modes.mode == .guide { return guide(.leave, window, .zero) }
        if controls { send(Msg.windowLeave) { $0.u32(window) } }
    }

    public func button(_ button: Int, down: Bool, _ window: UInt32, at p: CGPoint) {
        if button == 0, modes.mode == .guide { return guide(down ? .press : .release, window, p) }
        guard controls else { return }
        send(Msg.windowButton) { w in
            w.u32(window); w.u8(UInt8(clamping: button)); w.u8(down ? 1 : 0); w.f32(Float(p.x)); w.f32(Float(p.y))
        }
    }

    public func scroll(_ window: UInt32, at p: CGPoint, dx: Double, dy: Double, phase: Int, momentum: Int) {
        guard controls else { return }
        send(Msg.windowScroll, capacity: 48) { w in
            w.u32(window); w.f32(Float(p.x)); w.f32(Float(p.y)); w.f32(Float(dx)); w.f32(Float(dy))
            w.u8(UInt8(clamping: phase)); w.u8(UInt8(clamping: momentum))
        }
    }

    public func gesture(_ g: RemoteGesture, _ window: UInt32, at p: CGPoint) {
        guard controls, takesGestures else { return }
        send(Msg.windowGesture, capacity: 48) { w in w.u32(window); w.f32(Float(p.x)); w.f32(Float(p.y)); g.write(&w) }
    }

    public func key(_ code: UInt16, down: Bool) { if controls { send(Msg.key) { w in w.u16(code); w.u8(down ? 1 : 0) } } }
    public func text(_ s: String) { if controls { send(Msg.text) { $0.str(s) } } }
    public func releaseAll() { send(Msg.releaseAll) }

    /// A packed pasteboard (Clipboard.pack).
    public func setClipboard(_ packed: Data) {
        guard controls else { return }
        send(Msg.clipboard, capacity: packed.count + 8) { $0.raw(packed) }
    }

    /// A request answered by macrdp, or an error. done runs on the network queue.
    public func request(_ method: String, _ arguments: [String: Any] = [:],
                        done: @escaping (Result<([String: Any], Data), Error>) -> Void) {
        guard let json = try? JSONSerialization.data(withJSONObject: arguments) else { return }
        lock.lock()
        let id = nextRequest
        nextRequest += 1
        requests[id] = done
        lock.unlock()
        send(Msg.request, capacity: json.count + 64) { w in
            w.u32(id); w.str(method); w.u32(UInt32(json.count)); w.raw(json)
        }
    }

    // MARK: Receiving (network queue)

    private func onMain(_ body: @escaping () -> Void) { DispatchQueue.main.async(execute: body) }

    private func received(_ type: UInt8, _ body: Data) {
        var r = MessageReader(body)
        switch type {
        case Msg.welcome:
            let version = Int(r.u16())
            let ok = r.u8() == 1
            let why = r.str()
            let width = Int(r.u32()), height = Int(r.u32())
            let codec = ViewerCodec(rawValue: r.u8()) ?? .hevc
            let dw = Double(r.f32()), dh = Double(r.f32())
            var w = ViewerWelcome(width: width, height: height, codec: codec, displayWidth: dw, displayHeight: dh, hostName: r.str())
            w.version = version
            if !ok || version < 3 {
                signInRefused = !ok
                let message = !ok ? (why.isEmpty ? "Sign-in failed." : why)
                    : "\(w.hostName) runs an older macrdp, which can't show single apps. Update macrdp on it."
                onMain { self.onClose?(message); self.onClose = nil }
                connection.cancel()
                return
            }
            welcomed = true
            takesGestures = w.takesGestures
            if let message = modes.welcomed(version: version) { connection.send(message) }
            onMain { self.onWelcome?(w) }
            startPings()
        case Msg.modeNow:
            modes.received(body)
            onMain { self.onMode?() }
        case Msg.pong:
            let sent = r.u64(), server = r.u64()
            clock.add(sent: sent, server: server, received: uptimeNs())
        case Msg.app:
            guard let state = RemoteAppState(rawValue: r.u8()) else { return }
            let info = RemoteAppInfo(state: state, pid: Int(Int32(bitPattern: r.u32())), name: r.str(), bundleId: r.str(), why: r.str())
            onMain { self.onApp?(info) }
        case Msg.window:
            let id = r.u32(), parent = r.u32(), instead = r.u32()
            let attached = r.u8() == 1
            let flags = RemoteWindowFlags(rawValue: r.u16())
            let frame = CGRect(x: Double(r.f32()), y: Double(r.f32()), width: Double(r.f32()), height: Double(r.f32()))
            let scale = Double(r.f32())
            let title = r.str()
            guard !r.bad else { return }
            let state = RemoteWindowState(id: id, parent: parent, instead: instead, attached: attached, flags: flags, frame: frame, scale: scale, title: title)
            onMain { self.onWindow?(state) }
        case Msg.windowGone:
            let id = r.u32()
            videos.removeValue(forKey: id)?.stop()
            onMain { self.onWindowGone?(id) }
        case Msg.windowFormat:
            video(r.u32()).format(r)
        case Msg.windowMask:
            video(r.u32()).mask(r)
        case Msg.windowStill:
            video(r.u32()).still(r)
        case Msg.windowPicture:
            video(r.u32()).picture(r, receivedNs: uptimeNs())
        case Msg.windowDrag:
            let id = r.u32()
            onMain { self.onDrag?(id) }
        case Msg.windowFront:
            let id = r.u32()
            onMain { self.onFront?(id) }
        case Msg.cursorShape:
            let w = Int(r.u16()), h = Int(r.u16()), hx = Double(r.u16()), hy = Double(r.u16())
            let pixels = r.rest()
            let image = w > 0 && h > 0 && pixels.count >= w * h * 4 ? ViewerSession.cursorImage(pixels, w, h) : nil
            onMain { self.onCursorShape?(image, CGPoint(x: hx, y: hy)) }
        case Msg.clipboardChanged:
            let data = Data(r.rest())
            onMain { self.onClipboard?(data) }
        case Msg.sound:
            onSound?(Data(r.rest()))
        case Msg.response:
            let id = r.u32()
            let ok = r.u8() == 1
            let why = r.str()
            let json = Data(r.bytes(Int(r.u32())))
            let bytes = Data(r.rest())
            lock.lock()
            let done = requests.removeValue(forKey: id)
            lock.unlock()
            if ok {
                let result = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
                done?(.success((result, bytes)))
            } else {
                done?(.failure(ConnectionError.failed(why)))
            }
        default:
            break
        }
    }

    private func startPings() {
        let t = DispatchSource.makeTimerSource(queue: connection.queue)
        var count = 0
        t.schedule(deadline: .now(), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            count += 1
            if count <= 10 || count % 10 == 0 { self.send(Msg.ping) { $0.u64(uptimeNs()) } }
        }
        t.resume()
        pingTimer = t
    }

    public var roundTripMs: Double { Double(clock.rtt) / 1e6 }
    public var linkStats: LinkStats? { connection.linkStats }

    // MARK: One window's pictures

    private func video(_ id: UInt32) -> Video {
        if let v = videos[id] { return v }
        let v = Video(id: id, session: self)
        videos[id] = v
        return v
    }

    private final class Video {
        private let id: UInt32
        private weak var session: RemoteAppSession?
        private let queue = DispatchQueue(label: "macrdp.window.decode", qos: .userInteractive)
        private let decoder = VideoDecoder()
        private var needKeyframe = true
        private var visible: [UInt32: (Int, Int)] = [:]
        private var stillNs: UInt64 = 0
        private var maskChanged = false
        private var newMask: CGImage?

        init(id: UInt32, session: RemoteAppSession) {
            self.id = id
            self.session = session
            decoder.wantBGRA = true
            decoder.onDecoded = { [weak self] image, info, ns in self?.decoded(image, info, ns) }
            decoder.onError = { [weak self] _ in self?.failed() }
        }

        func stop() { queue.async { self.decoder.invalidate() } }

        func format(_ reader: MessageReader) {
            var r = reader
            let codec = ViewerCodec(rawValue: r.u8()) ?? .hevc
            _ = r.u32()
            _ = r.u32()
            var sets: [Data] = []
            for _ in 0..<Int(r.u8()) { sets.append(Data(r.bytes(Int(r.u16())))) }
            guard !r.bad else { return }
            queue.async {
                if !self.decoder.setFormat(codec: codec, parameterSets: sets) { self.failed() }
            }
        }

        func mask(_ reader: MessageReader) {
            var r = reader
            let w = Int(r.u16()), h = Int(r.u16())
            let kind = r.u8()
            let packed = Data(r.rest())
            guard !r.bad, w > 0, h > 0 else { return }
            queue.async {
                self.newMask = kind == 0 ? nil : Self.image(packed, w, h, compressed: kind == 1)
                self.maskChanged = true
            }
        }

        private static func image(_ packed: Data, _ w: Int, _ h: Int, compressed: Bool) -> CGImage? {
            guard let alpha = compressed ? unpackLZFSE(packed, size: w * h) : packed, alpha.count == w * h,
                  let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue),
                  let to = c.data else { return nil }
            let stride = c.bytesPerRow
            alpha.withUnsafeBytes { from in
                for y in 0..<h { memcpy(to + y * stride, from.baseAddress! + y * w, w) }
            }
            return c.makeImage()
        }

        func picture(_ reader: MessageReader, receivedNs: UInt64) {
            var r = reader
            let w = Int(r.u16()), h = Int(r.u16())
            let number = r.u32()
            let flags = r.u8()
            let captured = r.u64()
            let encodeUs = r.u32(), waitUs = r.u32()
            let payload = r.rest()
            guard !r.bad else { return }
            let info = FrameInfo(number: number, keyframe: flags & 1 != 0, refresh: flags & 2 != 0, captureNs: captured,
                                 encodeUs: encodeUs, waitUs: waitUs, receivedNs: receivedNs, bytes: payload.count)
            queue.async {
                if self.needKeyframe && !info.keyframe {
                    self.ack(number, 0)
                    return
                }
                self.needKeyframe = false
                self.visible[number] = (w, h)
                self.decoder.decode(payload, info: info)
            }
        }

        /// A window's first picture, or the first of a size that needs a new decoder, sent as it is.
        func still(_ reader: MessageReader) {
            var r = reader
            let w = Int(r.u16()), h = Int(r.u16())
            let captured = r.u64()
            let kind = r.u8()
            let packed = Data(r.rest())
            guard !r.bad, w > 0, h > 0 else { return }
            queue.async {
                guard let session = self.session, let pixels = kind == 1 ? unpackLZFSE(packed, size: w * h * 4) : packed,
                      pixels.count == w * h * 4 else { return }
                self.stillNs = captured
                var made: CVPixelBuffer?
                CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA,
                                    [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &made)
                guard let image = made else { return }
                CVPixelBufferLockBaseAddress(image, [])
                if let base = CVPixelBufferGetBaseAddress(image) {
                    let stride = CVPixelBufferGetBytesPerRow(image)
                    pixels.withUnsafeBytes { from in
                        for y in 0..<h { memcpy(base + y * stride, from.baseAddress! + y * w * 4, w * 4) }
                    }
                    // The mask has the transparency.
                    for y in 0..<h {
                        let row = (base + y * stride).assumingMemoryBound(to: UInt32.self)
                        for x in 0..<w { row[x] |= 0xff00_0000 }
                    }
                }
                CVPixelBufferUnlockBaseAddress(image, [])
                let p = RemoteWindowPicture(window: self.id, image: image, width: w, height: h, maskChanged: self.maskChanged,
                                            mask: self.newMask, refresh: true,
                                            capturedNs: session.clock.valid ? session.clock.toLocal(captured) : 0,
                                            decodedNs: uptimeNs(), encodeUs: 0, decodeUs: 0)
                self.maskChanged = false
                session.onPicture?(p)
            }
        }

        private func ack(_ number: UInt32, _ us: UInt32) {
            session?.send(Msg.windowAck) { w in w.u32(id); w.u32(number); w.u32(us) }
        }

        private func failed() {
            needKeyframe = true
            session?.send(Msg.windowKeyframe) { $0.u32(id) }
        }

        private func decoded(_ image: CVPixelBuffer, _ info: FrameInfo, _ ns: UInt64) {
            let us = UInt32(clamping: (ns - min(info.receivedNs, ns)) / 1000)
            ack(info.number, us)
            guard let session, let size = visible.removeValue(forKey: info.number), info.captureNs >= stillNs else { return }
            let p = RemoteWindowPicture(window: id, image: image, width: size.0, height: size.1, maskChanged: maskChanged,
                                        mask: newMask, refresh: info.refresh,
                                        capturedNs: session.clock.valid ? session.clock.toLocal(info.captureNs) : 0,
                                        decodedNs: ns, encodeUs: info.encodeUs, decodeUs: us)
            maskChanged = false
            session.onPicture?(p)
        }
    }
}

import Compression

func unpackLZFSE(_ packed: Data, size: Int) -> Data? {
    var out = Data(count: size)
    let n = out.withUnsafeMutableBytes { dst in
        packed.withUnsafeBytes { src in
            compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                      src.bindMemory(to: UInt8.self).baseAddress!, packed.count, nil, COMPRESSION_LZFSE)
        }
    }
    return n == size ? out : nil
}
