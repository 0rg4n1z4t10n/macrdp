// macrdp viewer: reads the latency clock's strip of squares (macrdp's menu,
// Show the Latency Clock) from a decoded picture. The strip is 24 squares
// of 16 points at the top-left of the Mac's screen: white, black, then the
// Mac's uptime in milliseconds modulo 2^22 in binary, most significant bit
// first (server/latencyclock.h).

import CoreVideo
import Foundation

enum ClockStrip {
    static let cellPoints = 16.0
    static let bits = 22

    /// The time the strip shows (ms, modulo 2^22), or nil when there is no strip.
    static func read(_ image: CVPixelBuffer, pixelsPerPoint s: Double) -> UInt32? {
        let w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image)
        let cell = cellPoints * s
        guard cell >= 3, Double(w) > cell * Double(bits + 2), Double(h) > cell else { return nil }
        let format = CVPixelBufferGetPixelFormatType(image)
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let luma: (Int, Int) -> Int
        if format == kCVPixelFormatType_32BGRA {
            guard let base = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(image)
            luma = { x, y in Int(base[y * stride + x * 4 + 1]) }
        } else if CVPixelBufferIsPlanar(image) {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
            luma = { x, y in Int(base[y * stride + x]) }
        } else {
            return nil
        }
        // The middle of each square, averaged over a few pixels.
        func level(_ i: Int) -> Int {
            let cx = Int((Double(i) + 0.5) * cell), cy = Int(cell / 2)
            let r = max(1, Int(cell / 5))
            var sum = 0, n = 0
            for y in (cy - r)...(cy + r) where y >= 0 && y < h {
                for x in (cx - r)...(cx + r) where x >= 0 && x < w {
                    sum += luma(x, y)
                    n += 1
                }
            }
            return n > 0 ? sum / n : 128
        }
        guard level(0) > 180, level(1) < 70 else { return nil }
        var value: UInt32 = 0
        for b in 0..<bits {
            let l = level(b + 2)
            if l > 180 { value = (value << 1) | 1 } else if l < 70 { value <<= 1 } else { return nil }
        }
        return value
    }

    /// Milliseconds from the time shown to `serverNs`, the server's clock now.
    static func latency(shown: UInt32, serverNs: UInt64) -> Double {
        let mask: UInt64 = (1 << UInt64(bits)) - 1
        let nowMs = (serverNs / 1_000_000) & mask
        let diff = (nowMs &+ (mask + 1) &- UInt64(shown)) & mask
        // the fraction of the millisecond the strip rounds off
        return Double(diff) + Double(serverNs % 1_000_000) / 1e6
    }
}
