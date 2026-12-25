// macrdp viewer: a trackpad's or Magic Mouse's gestures, as they are sent
// (docs/viewer-protocol.md, Gestures).

import Foundation

public struct RemoteGesture: Equatable, Sendable {
    public static let magnify: UInt8 = 1
    public static let rotate: UInt8 = 2
    public static let smartMagnify: UInt8 = 3
    public static let pageSwipe: UInt8 = 4
    /// How hard a click is pressed: x is the stage (2: a force click), y how near the next one is.
    public static let pressure: UInt8 = 5
    public static let lookUp: UInt8 = 6
    /// The Dock's: this plus a motion, less one (sideways, up and down, pinch...).
    public static let dock: UInt8 = 16
    public static let dockMotions = 14

    public var kind: UInt8
    /// 0 none, 1 began, 2 changed, 3 ended, 4 cancelled, 5 may begin.
    public var phase: Int
    public var value: Double
    public var x: Double
    public var y: Double

    public init(_ kind: UInt8, phase: Int = 0, value: Double = 0, x: Double = 0, y: Double = 0) {
        (self.kind, self.phase, self.value, self.x, self.y) = (kind, phase, value, x, y)
    }

    func write(_ w: inout MessageWriter) {
        w.u8(kind); w.u8(UInt8(clamping: phase)); w.f32(Float(value)); w.f32(Float(x)); w.f32(Float(y))
    }
}

extension ViewerWelcome {
    /// Older ones don't know the message.
    public var takesGestures: Bool { version >= 4 }
}
