// macrdp-mcp: pictures (decoding, scaling, encoding) and reading text in
// them (Vision, on this Mac).

import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Vision
import VideoToolbox

enum Images {
    static func cgImage(from buffer: CVPixelBuffer) -> CGImage? {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image
    }

    static func decode(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    static func scale(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    static func encode(_ image: CGImage, format: String, quality: Double = 0.85) -> Data? {
        let data = NSMutableData()
        let type = format == "png" ? "public.png" : "public.jpeg"
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, type as CFString, 1, nil) else { return nil }
        let props: [CFString: Any] = format == "png" ? [:] : [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// The size that fits width x height in maxWidth x maxHeight, never larger.
    static func fit(width: Int, height: Int, maxWidth: Int, maxHeight: Int) -> (Int, Int) {
        guard width > 0, height > 0 else { return (width, height) }
        let s = min(1.0, min(Double(maxWidth) / Double(width), Double(maxHeight) / Double(height)))
        return (max(1, Int((Double(width) * s).rounded())), max(1, Int((Double(height) * s).rounded())))
    }

    /// A pixel by pixel comparison of two small pictures: the share that differs.
    static func difference(_ a: CGImage, _ b: CGImage) -> Double {
        let w = 160, h = 100
        func pixels(_ i: CGImage) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            buf.withUnsafeMutableBytes { p in
                if let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                    ctx.draw(i, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
            }
            return buf
        }
        let pa = pixels(a), pb = pixels(b)
        var differ = 0
        for i in stride(from: 0, to: pa.count, by: 4) {
            if abs(Int(pa[i]) - Int(pb[i])) + abs(Int(pa[i + 1]) - Int(pb[i + 1])) + abs(Int(pa[i + 2]) - Int(pb[i + 2])) > 24 {
                differ += 1
            }
        }
        return Double(differ) / Double(w * h)
    }
}

/// A line of text found in a picture, with its box in the picture's pixels (top left 0,0).
struct TextLine {
    var text: String
    var box: CGRect
    var confidence: Double
    fileprivate var candidate: VNRecognizedText?
    fileprivate var imageSize: CGSize = .zero

    /// The box of part of the line (a word in it), else the whole line.
    func subBox(of range: Range<String.Index>) -> CGRect {
        guard let c = candidate, let r = try? c.boundingBox(for: range) else { return box }
        return OCR.pixelRect(r.boundingBox, imageSize)
    }
}

enum OCR {
    static func pixelRect(_ normalized: CGRect, _ size: CGSize) -> CGRect {
        CGRect(x: normalized.minX * size.width, y: (1 - normalized.maxY) * size.height,
               width: normalized.width * size.width, height: normalized.height * size.height)
    }

    static func read(_ image: CGImage, fast: Bool = false, languages: [String]? = nil) throws -> [TextLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = false
        if let languages { request.recognitionLanguages = languages }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        let size = CGSize(width: image.width, height: image.height)
        var out: [TextLine] = []
        for o in request.results ?? [] {
            guard let c = o.topCandidates(1).first else { continue }
            var line = TextLine(text: c.string, box: pixelRect(o.boundingBox, size), confidence: Double(c.confidence))
            line.candidate = c
            line.imageSize = size
            out.append(line)
        }
        // Reading order: top to bottom, then left to right.
        out.sort { a, b in
            abs(a.box.midY - b.box.midY) < min(a.box.height, b.box.height) / 2 ? a.box.minX < b.box.minX : a.box.midY < b.box.midY
        }
        return out
    }
}
