// macrdp viewer: the messages of macrdp's viewer protocol (docs/viewer-protocol.md).
// Each message is a 32-bit little-endian length, then a type byte and its
// fields, little-endian.

import Foundation

public enum ViewerCodec: UInt8, CaseIterable, Identifiable, Sendable {
    case auto = 0
    case hevc444 = 1
    case hevc = 2
    case h264 = 3

    public var id: UInt8 { rawValue }
    public var label: String {
        switch self {
        case .auto: return "Best available"
        case .hevc444: return "HEVC 4:4:4 (full colour)"
        case .hevc: return "HEVC 4:2:0"
        case .h264: return "H.264 4:2:0"
        }
    }
    public var shortName: String {
        switch self {
        case .auto: return "auto"
        case .hevc444: return "HEVC 4:4:4"
        case .hevc: return "HEVC 4:2:0"
        case .h264: return "H.264"
        }
    }
}

enum Msg {
    // viewer -> server
    static let hello: UInt8 = 1
    static let ping: UInt8 = 2
    static let ack: UInt8 = 3
    static let move: UInt8 = 4
    static let button: UInt8 = 5
    static let scroll: UInt8 = 6
    static let key: UInt8 = 7
    static let text: UInt8 = 8
    static let keyframe: UInt8 = 9
    static let codec: UInt8 = 10
    static let releaseAll: UInt8 = 11
    static let gesture: UInt8 = 13
    /// From here on this side's messages are numbered (Link.swift).
    static let linked: UInt8 = 14
    static let numbered: UInt8 = 15
    static let askNumber: UInt8 = 20
    // server -> viewer
    static let welcome: UInt8 = 64
    static let format: UInt8 = 65
    static let frame: UInt8 = 66
    static let pong: UInt8 = 67
    static let cursorShape: UInt8 = 68
    static let cursorPos: UInt8 = 69
    static let linkOffer: UInt8 = 71
    static let numberedBack: UInt8 = 72
    static let askCommitment: UInt8 = 80
    static let askReveal: UInt8 = 81
    static let ended: UInt8 = 82
}

enum HelloFlag {
    static let video: UInt16 = 1
    static let hevc: UInt16 = 2
    static let hevc444: UInt16 = 4
    static let udp: UInt16 = 16
    static let ask: UInt16 = 128
}

struct MessageWriter {
    private(set) var data: Data

    init(_ type: UInt8, capacity: Int = 32) {
        data = Data(capacity: capacity)
        data.append(contentsOf: [0, 0, 0, 0, type])
    }

    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { data.append(UInt8(v & 0xff)); data.append(UInt8(v >> 8)) }
    mutating func u32(_ v: UInt32) {
        data.append(contentsOf: [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8(v >> 24)])
    }
    mutating func u64(_ v: UInt64) { u32(UInt32(v & 0xffff_ffff)); u32(UInt32(v >> 32)) }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
    mutating func str(_ s: String) {
        let bytes = Array(s.utf8.prefix(65535))
        u16(UInt16(bytes.count))
        data.append(contentsOf: bytes)
    }
    mutating func raw(_ d: Data) { data.append(d) }

    func finished() -> Data {
        var d = data
        let n = UInt32(d.count - 4)
        d[d.startIndex] = UInt8(n & 0xff)
        d[d.startIndex + 1] = UInt8((n >> 8) & 0xff)
        d[d.startIndex + 2] = UInt8((n >> 16) & 0xff)
        d[d.startIndex + 3] = UInt8(n >> 24)
        return d
    }
}

struct MessageReader {
    let data: Data
    private var pos: Int
    private(set) var bad = false

    init(_ data: Data) {
        self.data = data
        pos = data.startIndex
    }

    var remaining: Int { data.endIndex - pos }

    private mutating func take(_ n: Int) -> Int? {
        if bad || remaining < n { bad = true; return nil }
        let p = pos
        pos += n
        return p
    }

    mutating func u8() -> UInt8 {
        guard let p = take(1) else { return 0 }
        return data[p]
    }
    mutating func u16() -> UInt16 {
        guard let p = take(2) else { return 0 }
        return UInt16(data[p]) | (UInt16(data[p + 1]) << 8)
    }
    mutating func u32() -> UInt32 {
        guard let p = take(4) else { return 0 }
        return UInt32(data[p]) | (UInt32(data[p + 1]) << 8) | (UInt32(data[p + 2]) << 16) | (UInt32(data[p + 3]) << 24)
    }
    mutating func u64() -> UInt64 {
        let lo = UInt64(u32())
        return lo | (UInt64(u32()) << 32)
    }
    mutating func f32() -> Float {
        let f = Float(bitPattern: u32())
        return f.isFinite ? f : 0
    }
    mutating func str() -> String {
        let n = Int(u16())
        guard let p = take(n) else { return "" }
        return String(decoding: data[p..<(p + n)], as: UTF8.self)
    }
    mutating func bytes(_ n: Int) -> Data {
        guard let p = take(n) else { return Data() }
        return data[p..<(p + n)]
    }
    mutating func rest() -> Data {
        let p = pos
        pos = data.endIndex
        return data[p..<data.endIndex]
    }
}

/// The clock every timestamp in the protocol uses (the server's is the same
/// clock on the Mac; the offset between the two is measured with pings).
@inline(__always) public func uptimeNs() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
}
