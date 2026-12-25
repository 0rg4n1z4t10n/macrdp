// macrdp viewer: what a connection does on the remote Mac: only watch it,
// point things out to the person there, or control it (docs/viewer-protocol.md,
// Modes). The remote Mac holds everyone to the most it allows; this side sends
// nothing that the mode doesn't have, so that it holds with an older macrdp too.

import CoreGraphics
import Foundation

public enum ViewerMode: UInt8, CaseIterable, Identifiable, Comparable, Codable, Sendable {
    case watch = 1, guide, control

    public var id: UInt8 { rawValue }
    public static func < (a: ViewerMode, b: ViewerMode) -> Bool { a.rawValue < b.rawValue }

    /// As a choice.
    public var label: String {
        switch self {
        case .watch: return "Only Watch"
        case .guide: return "Point Things Out"
        case .control: return "Control"
        }
    }
    /// As what is going on.
    public var doing: String {
        switch self {
        case .watch: return "Watching"
        case .guide: return "Pointing Things Out"
        case .control: return "In Control"
        }
    }
    public var symbol: String {
        switch self {
        case .watch: return "eye"
        case .guide: return "hand.draw"
        case .control: return "cursorarrow"
        }
    }
    public static let settingsKey = "startMode"
}

enum GuideAct: UInt8 { case move = 0, press, release, leave }

extension Msg {
    static let mode: UInt8 = 16
    static let guide: UInt8 = 17
    static let windowGuide: UInt8 = 45
    static let modeNow: UInt8 = 73
}

/// One connection's mode. From any thread.
public final class ModeState {
    private let lock = NSLock()
    private var _wanted: ViewerMode
    private var _most = ViewerMode.control
    private var _version = 0
    private var _colour: UInt32 = 0xff7a00
    let name: String

    init(_ wanted: ViewerMode, name: String) {
        _wanted = wanted
        self.name = name
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    public var wanted: ViewerMode { locked { _wanted } }
    /// The most that the remote Mac allows now.
    public var most: ViewerMode { locked { _most } }
    /// What this viewer's pointer and lines look like there, 0xRRGGBB.
    public var colour: UInt32 { locked { _colour } }
    /// Older ones can't show what is pointed out.
    public var canGuide: Bool { locked { _version >= 5 } }

    public var mode: ViewerMode {
        locked {
            let m = min(_wanted, _most)
            return m == .guide && _version < 5 ? .watch : m
        }
    }
    public func allows(_ m: ViewerMode) -> Bool { m <= most && (m != .guide || canGuide) }

    func welcomed(version: Int) -> Data? {
        locked { _version = version }
        return version >= 5 ? message() : nil
    }

    func want(_ m: ViewerMode) -> Data? {
        locked { _wanted = m }
        return canGuide ? message() : nil
    }

    func received(_ body: Data) {
        var r = MessageReader(body)
        _ = r.u8()
        let most = ViewerMode(rawValue: r.u8()), colour = r.u32()
        guard !r.bad, let most else { return }
        locked {
            _most = most
            if colour != 0 { _colour = colour }
        }
    }

    private func message() -> Data {
        var w = MessageWriter(Msg.mode, capacity: 64)
        w.u8(wanted.rawValue)
        w.str(name)
        return w.finished()
    }
}

/// The pointer that the person at the remote Mac sees, for this side too.
public enum GuidePointer {
    public static let size = CGSize(width: 22, height: 30)
    public static let tip = CGPoint(x: 3, y: 3)
    private static let corners: [(Double, Double)] = [(0, 0), (0, 20), (5, 15.5), (8.5, 23), (12, 21.4), (8.7, 14), (15, 14)]

    public static func cgColour(_ rgb: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }

    /// `scale` pixels a point.
    public static func image(_ rgb: UInt32, scale: Int = 3) -> CGImage? {
        let w = Int(size.width) * scale, h = Int(size.height) * scale
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        c.translateBy(x: tip.x, y: size.height - tip.y)
        c.scaleBy(x: 1, y: -1)
        c.addLines(between: corners.map { CGPoint(x: $0.0, y: $0.1) })
        c.closePath()
        c.setLineJoin(.round)
        c.setLineWidth(1.5)
        c.setFillColor(cgColour(rgb))
        c.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        c.drawPath(using: .fillStroke)
        return c.makeImage()
    }
}
