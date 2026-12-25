// macrdp-mcp: one connection to a Mac running macrdp, as an agent uses it.
// It keeps the newest picture (to see when the screen changes, and as a
// screenshot when macrdp is too old to take one itself), and sends
// requests (agent.m on the Mac's side) for everything else.

import CoreGraphics
import CoreVideo
import Foundation
import Network

enum AgentMsg {
    static let request: UInt8 = 12
    static let response: UInt8 = 70
}

/// A display of the remote Mac, in global points (top left of the main display is 0,0).
struct DisplayInfo {
    var id: UInt32
    var frame: CGRect
    var pixelWidth: Int
    var pixelHeight: Int
    var scale: Double
    var main: Bool
    var streamed: Bool

    var json: JSONObject {
        ["id": Int(id), "main": main, "streamed": streamed, "scale": scale,
         "frame": ["x": Double(frame.minX), "y": Double(frame.minY), "width": Double(frame.width), "height": Double(frame.height)],
         "pixels": "\(pixelWidth)x\(pixelHeight)"]
    }
}

/// How the newest screenshot of a display maps to the display: its image
/// covers `rect` (the display's own points) at imageWidth x imageHeight.
struct ShotMapping {
    var display: UInt32
    var rect: CGRect
    var imageWidth: Int
    var imageHeight: Int
}

struct Screenshot {
    var data: Data // PNG or JPEG
    var mime: String
    var width: Int
    var height: Int
    var display: UInt32
    var rect: CGRect // display points
    var lossless: Bool
}

final class AgentSession {
    let name: String
    let label: String // host:port, as the agent named it
    let user: String
    private let viewer: ViewerSession
    private let lock = NSLock()
    private var pending: [UInt32: CheckedContinuation<(JSONObject, Data), Error>] = [:]
    private var nextRequest: UInt32 = 1
    private var _welcome: ViewerWelcome?
    private var _displays: [DisplayInfo] = []
    private var frame: CVPixelBuffer?
    private var _changes = 0
    private var samples: [UInt8] = []
    private var sampleSize = (0, 0)
    private var _lastChangeNs: UInt64 = uptimeNs()
    private var _lastActionNs: UInt64 = 0
    private var _cursor: CGPoint?
    private var _stats: ViewerStats?
    private var _closed: String?
    private var _mappings: [UInt32: ShotMapping] = [:]
    let connectedAt = Date()

    init(name: String, label: String, endpoint: NWEndpoint, hostKey: String, user: String, password: String,
         trustNewCertificate: Bool, codec: ViewerCodec, fps: Int) {
        self.name = name
        self.label = label
        self.user = user
        var o = ViewerOptions()
        o.user = user
        o.password = password
        o.codec = codec
        o.fps = fps
        o.decodeBGRA = true
        o.readClock = false
        o.udp = false
        o.name = "macrdp-mcp"
        o.trustNewCertificate = trustNewCertificate
        viewer = ViewerSession(endpoint: endpoint, hostKey: hostKey, options: o, renderer: nil)
    }

    var welcome: ViewerWelcome? { lock.locked { _welcome } }
    var version: Int { welcome?.version ?? 0 }
    var displays: [DisplayInfo] { lock.locked { _displays } }
    var changes: Int { lock.locked { _changes } }
    var lastChangeNs: UInt64 { lock.locked { _lastChangeNs } }
    var lastActionNs: UInt64 { lock.locked { _lastActionNs } }
    var stats: ViewerStats? { lock.locked { _stats } }
    var closedReason: String? { lock.locked { _closed } }
    var cursorPixels: CGPoint? { lock.locked { _cursor } }
    func mapping(_ display: UInt32) -> ShotMapping? { lock.locked { _mappings[display] } }
    func setMapping(_ m: ShotMapping) { lock.locked { _mappings[m.display] = m } }

    var streamedDisplay: DisplayInfo? { displays.first { $0.streamed } ?? displays.first }

    // MARK: Connecting

    func start(timeout: Double = 15) async throws {
        // Frames carry the picture: keep the newest one, decoded to BGRA.
        viewer.onFrame = { [weak self] image, _, decodedNs, refresh in
            guard let self else { return }
            self.lock.locked { self.frame = image }
            if !refresh, self.changedVisibly(image) { self.frameArrived(decodedNs: decodedNs, refresh: false) }
        }
        viewer.onCursorPosition = { [weak self] p in
            guard let self else { return }
            self.lock.locked { self._cursor = p }
        }
        viewer.onStats = { [weak self] s in
            guard let self else { return }
            self.lock.locked { self._stats = s }
        }
        viewer.onOtherMessage = { [weak self] type, body in
            if type == AgentMsg.response { self?.response(body) }
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            var resumed = false // main queue only
            viewer.onWelcome = { [weak self] w in
                guard let self else { return }
                self.lock.locked { self._welcome = w }
                if !resumed { resumed = true; c.resume() }
            }
            viewer.onClose = { [weak self] message, fingerprint in
                guard let self else { return }
                var why = message ?? "The connection closed."
                if let fingerprint {
                    why += " Its certificate is now SHA-256 \(fingerprint). If you expected that (macrdp was reinstalled), connect again with trust_new_certificate."
                }
                self.closed(why)
                if !resumed { resumed = true; c.resume(throwing: ToolError(why)) }
            }
            viewer.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                if !resumed {
                    resumed = true
                    self?.viewer.stop()
                    c.resume(throwing: ToolError("No answer from macrdp within \(Int(timeout)) seconds."))
                }
            }
        }
        try? await refreshDisplays()
    }

    /// Whether a new picture differs from the last one by more than a
    /// blinking text cursor: a grid of samples, every few pixels, compared.
    private func changedVisibly(_ buffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return true }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return true }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
        let step = max(2, w / 480)
        let cols = w / step, rows = h / step
        var next = [UInt8](repeating: 0, count: cols * rows)
        for r in 0..<rows {
            let row = base + r * step * stride
            for c in 0..<cols {
                let p = row + c * step * 4
                next[r * cols + c] = UInt8((Int(p[0]) + 2 * Int(p[1]) + Int(p[2])) / 4)
            }
        }
        let previous = samples
        let previousSize = sampleSize
        samples = next
        sampleSize = (cols, rows)
        guard previousSize == (cols, rows), previous.count == next.count else { return true }
        var changed = 0, minX = cols, maxX = -1, minY = rows, maxY = -1
        for i in 0..<next.count where abs(Int(next[i]) - Int(previous[i])) > 24 {
            changed += 1
            let x = i % cols, y = i / cols
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        }
        if changed == 0 { return false }
        // A text cursor is one column of samples wide.
        return changed >= 12 || (maxX - minX >= 1 && maxY - minY >= 1 && changed >= 3)
    }

    private func frameArrived(decodedNs: UInt64, refresh: Bool) {
        guard !refresh else { return }
        lock.locked {
            _changes += 1
            _lastChangeNs = decodedNs
        }
    }

    private func closed(_ why: String) {
        let waiting: [CheckedContinuation<(JSONObject, Data), Error>] = lock.locked {
            if _closed == nil { _closed = why }
            let w = Array(pending.values)
            pending.removeAll()
            return w
        }
        for c in waiting { c.resume(throwing: ToolError("The session closed: \(why)")) }
    }

    func stop() {
        viewer.stop()
        closed("Disconnected.")
    }

    @discardableResult
    func refreshDisplays() async throws -> [DisplayInfo] {
        guard version >= 2 else {
            // An older macrdp: only the display it streams, as the welcome describes it.
            guard let w = welcome else { return [] }
            let d = DisplayInfo(id: 0, frame: CGRect(x: 0, y: 0, width: w.displayWidth, height: w.displayHeight),
                                pixelWidth: w.width, pixelHeight: w.height,
                                scale: w.displayWidth > 0 ? Double(w.width) / w.displayWidth : 1, main: true, streamed: true)
            lock.locked { _displays = [d] }
            return [d]
        }
        let (json, _) = try await request("displays")
        var list: [DisplayInfo] = []
        for d in json["displays"] as? [JSONObject] ?? [] {
            let f = d.object("frame") ?? [:]
            list.append(DisplayInfo(id: UInt32(d.int("id") ?? 0),
                                    frame: CGRect(x: f.double("x") ?? 0, y: f.double("y") ?? 0,
                                                  width: f.double("width") ?? 0, height: f.double("height") ?? 0),
                                    pixelWidth: d.int("pixelWidth") ?? 0, pixelHeight: d.int("pixelHeight") ?? 0,
                                    scale: d.double("scale") ?? 1, main: d.bool("main") ?? false,
                                    streamed: d.bool("streamed") ?? false))
        }
        lock.locked { _displays = list }
        return list
    }

    // MARK: Requests

    func request(_ method: String, _ args: JSONObject = [:], payload: Data = Data(), timeout: Double = 30) async throws -> (JSONObject, Data) {
        if let why = closedReason { throw ToolError("The session \(name) is closed: \(why)") }
        guard version >= 2 else {
            throw ToolError("macrdp on \(label) is older than 0.0.11, so it cannot do this. Update macrdp on that Mac.")
        }
        let json = try JSONSerialization.data(withJSONObject: args)
        let id: UInt32 = lock.locked {
            let i = nextRequest
            nextRequest &+= 1
            return i
        }
        var m = Data([0, 0, 0, 0, AgentMsg.request])
        m.appendU32(id)
        m.appendStr(method)
        m.appendU32(UInt32(json.count))
        m.append(json)
        m.append(payload)
        let n = UInt32(m.count - 4)
        m[0] = UInt8(n & 0xff); m[1] = UInt8((n >> 8) & 0xff); m[2] = UInt8((n >> 16) & 0xff); m[3] = UInt8(n >> 24)
        return try await withCheckedThrowingContinuation { c in
            lock.locked { pending[id] = c }
            viewer.send(message: m)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.resolve(id, .failure(ToolError("macrdp did not answer \(method) within \(Int(timeout)) seconds.")))
            }
        }
    }

    private func resolve(_ id: UInt32, _ result: Result<(JSONObject, Data), Error>) {
        let c = lock.locked { pending.removeValue(forKey: id) }
        c?.resume(with: result)
    }

    private func response(_ body: Data) {
        var r = MessageReader(body)
        let id = r.u32()
        let ok = r.u8() == 1
        let error = r.str()
        let n = Int(r.u32())
        let json = r.bytes(n)
        let payload = r.rest()
        guard !r.bad else { return }
        if !ok {
            resolve(id, .failure(ToolError(error.isEmpty ? "macrdp refused." : error)))
            return
        }
        let obj = (n > 0 ? (try? JSONSerialization.jsonObject(with: Data(json))) : nil) as? JSONObject ?? [:]
        resolve(id, .success((obj, Data(payload))))
    }

    // MARK: Input

    /// The person at that Mac can limit what others do there, at any time.
    private func mayAct() throws {
        if let why = closedReason { throw ToolError("The session \(name) is closed: \(why)") }
        guard viewer.modes.mode == .control else {
            throw ToolError("The Mac \(label) is set so that you can only look at it. Whoever uses it can change that in macrdp's menu there.")
        }
    }

    func markAction() { lock.locked { _lastActionNs = uptimeNs() } }

    /// action: move, down or up. point: the display's own points.
    func pointer(_ action: String, display: UInt32, at point: CGPoint, button: Int = 0) async throws {
        try mayAct()
        markAction()
        if version >= 2 {
            _ = try await request("pointer", ["display": Int(display), "x": Double(point.x), "y": Double(point.y),
                                              "action": action, "button": button])
            return
        }
        guard let w = welcome, w.displayWidth > 0 else { throw ToolError("Not connected yet.") }
        let px = Double(point.x) * Double(w.width) / w.displayWidth
        let py = Double(point.y) * Double(w.height) / w.displayHeight
        switch action {
        case "down": viewer.button(button, down: true, x: px, y: py)
        case "up": viewer.button(button, down: false, x: px, y: py)
        default: viewer.move(x: px, y: py)
        }
    }

    func key(_ code: UInt16, down: Bool) throws {
        try mayAct()
        markAction()
        viewer.key(code, down: down)
    }

    func text(_ s: String) throws {
        try mayAct()
        markAction()
        viewer.text(s)
    }

    /// phase as a trackpad's: 1 began, 2 changed, 3 ended.
    func scroll(dx: Double, dy: Double, phase: Int = 0) throws {
        try mayAct()
        markAction()
        viewer.scroll(dx: dx, dy: dy, phase: phase)
    }

    func releaseAll() { viewer.releaseAll() }

    // MARK: Pictures

    /// The newest picture of the streamed display.
    func frameImage() -> CGImage? {
        guard let f = lock.locked({ frame }) else { return nil }
        return Images.cgImage(from: f)
    }

    /// A screenshot: rect in the display's points (nil: all of it), at
    /// outWidth x outHeight pixels (nil: the display's own pixels).
    func screenshot(display: UInt32, rect: CGRect?, outWidth: Int?, outHeight: Int?, cursor: Bool = true,
                    format: String = "png", quality: Double = 0.85) async throws -> Screenshot {
        if version >= 2 {
            var args: JSONObject = ["display": Int(display), "cursor": cursor, "format": format, "quality": quality]
            if let rect {
                args["rect"] = ["x": Double(rect.minX), "y": Double(rect.minY), "width": Double(rect.width), "height": Double(rect.height)]
            }
            if let outWidth, let outHeight { args["width"] = outWidth; args["height"] = outHeight }
            let (json, data) = try await request("screenshot", args, timeout: 20)
            let r = json.object("rect") ?? [:]
            return Screenshot(data: data, mime: format == "png" ? "image/png" : "image/jpeg",
                              width: json.int("width") ?? 0, height: json.int("height") ?? 0,
                              display: UInt32(json.int("display") ?? Int(display)),
                              rect: CGRect(x: r.double("x") ?? 0, y: r.double("y") ?? 0,
                                           width: r.double("width") ?? 0, height: r.double("height") ?? 0),
                              lossless: true)
        }
        // An older macrdp: the newest picture of the stream.
        guard let image = frameImage(), let d = streamedDisplay else {
            throw ToolError("No picture has arrived from \(label) yet.")
        }
        let full = CGRect(x: 0, y: 0, width: d.frame.width, height: d.frame.height)
        let area = (rect ?? full).intersection(full)
        let sx = Double(image.width) / Double(full.width), sy = Double(image.height) / Double(full.height)
        guard let cropped = image.cropping(to: CGRect(x: area.minX * sx, y: area.minY * sy,
                                                      width: area.width * sx, height: area.height * sy)) else {
            throw ToolError("That part of the screen is empty.")
        }
        let w = outWidth ?? cropped.width, h = outHeight ?? cropped.height
        let scaled = (w == cropped.width && h == cropped.height) ? cropped : (Images.scale(cropped, width: w, height: h) ?? cropped)
        guard let data = Images.encode(scaled, format: format, quality: quality) else {
            throw ToolError("The picture could not be encoded.")
        }
        return Screenshot(data: data, mime: format == "png" ? "image/png" : "image/jpeg",
                          width: scaled.width, height: scaled.height, display: d.id, rect: area, lossless: false)
    }
}

extension Data {
    mutating func appendU32(_ v: UInt32) {
        append(contentsOf: [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8(v >> 24)])
    }
    mutating func appendStr(_ s: String) {
        let b = Array(s.utf8.prefix(65535))
        append(contentsOf: [UInt8(b.count & 0xff), UInt8(b.count >> 8)])
        append(contentsOf: b)
    }
}
