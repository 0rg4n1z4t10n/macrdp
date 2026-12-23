// macrdp viewer: hardware video decoding (VideoToolbox) and showing the
// picture (AVSampleBufferDisplayLayer, each picture shown as soon as it is
// decoded, with no buffering).

import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

struct FrameInfo {
    var number: UInt32
    var keyframe: Bool
    var refresh: Bool
    var captureNs: UInt64 // server clock
    var encodeUs: UInt32
    var waitUs: UInt32
    var receivedNs: UInt64
    var bytes: Int
}

final class VideoDecoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private(set) var codec: ViewerCodec = .hevc
    /// Output pixel format: BGRA when asked (the benchmark reads pixels), else
    /// the decoder's own 4:2:0 (4:4:4 pictures come out as BGRA).
    var wantBGRA = false

    /// Called on the decoding thread with each picture.
    var onDecoded: ((CVPixelBuffer, FrameInfo, UInt64) -> Void)?
    var onError: ((OSStatus) -> Void)?

    deinit { invalidate() }

    func invalidate() {
        if let s = session {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
        }
        session = nil
    }

    static var canDecodeHEVC: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) }

    /// A new stream format (before a keyframe). Returns false if it cannot be decoded.
    func setFormat(codec: ViewerCodec, parameterSets: [Data]) -> Bool {
        guard !parameterSets.isEmpty else { return false }
        var desc: CMFormatDescription?
        let status: OSStatus = withPointers(parameterSets) { pointers, sizes in
            if codec == .h264 {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
            }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &desc)
        }
        guard status == noErr, let desc else { return false }
        if let old = format, session != nil, CMFormatDescriptionEqual(old, otherFormatDescription: desc), codec == self.codec {
            return true
        }
        invalidate()
        self.codec = codec
        format = desc

        let pixelFormat = (wantBGRA || codec == .hevc444) ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var spec: [String: Any] = [:]
        #if os(macOS)
        spec[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String] = true
        #endif
        var s: VTDecompressionSession?
        let st = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: desc,
                                              decoderSpecification: spec as CFDictionary,
                                              imageBufferAttributes: attrs as CFDictionary,
                                              outputCallback: nil, decompressionSessionOut: &s)
        guard st == noErr, let s else { return false }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = s
        return true
    }

    /// Decodes one picture (NAL units each after a 4-byte length) and waits for it.
    func decode(_ data: Data, info: FrameInfo) {
        guard let session, let format else { return }
        var block: CMBlockBuffer?
        let n = data.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: n,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: n, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block else { return }
        let copied = data.withUnsafeBytes { raw -> OSStatus in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n)
        }
        guard copied == noErr else { return }
        var sample: CMSampleBuffer?
        var size = n
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return }
        var infoOut = VTDecodeInfoFlags()
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: &infoOut) {
            [weak self] status, _, image, _, _ in
            guard let self else { return }
            if status != noErr || image == nil {
                self.onError?(status)
                return
            }
            self.onDecoded?(image!, info, uptimeNs())
        }
        if st != noErr { onError?(st) }
    }

    private func withPointers<R>(_ sets: [Data], _ body: ([UnsafePointer<UInt8>], [Int]) -> R) -> R {
        let buffers = sets.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: max(d.count, 1))
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { buffers.forEach { $0.deallocate() } }
        return body(buffers.map { UnsafePointer($0) }, sets.map { $0.count })
    }
}

/// Shows decoded pictures on a layer, each at once.
public final class FrameRenderer {
    public let layer = AVSampleBufferDisplayLayer()
    private var format: CMVideoFormatDescription?
    private var lastSize = CGSize.zero
    private var lastFormatType: OSType = 0

    public init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    func show(_ image: CVPixelBuffer) {
        let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        let type = CVPixelBufferGetPixelFormatType(image)
        if format == nil || size != lastSize || type != lastFormatType {
            var f: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &f)
            format = f
            lastSize = size
            lastFormatType = type
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
                                                       formatDescription: format, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr, let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(sample)
    }

    func clear() {
        layer.flushAndRemoveImage()
    }
}
