// macrdp-probe: checks what this Mac allows for screen capture and hardware
// video encoding, and measures basic timings. Used in CI to learn what the
// GitHub macOS runners can do.

import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import VideoToolbox

func log(_ s: String) {
    FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!)
}

func nowMs() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
}

// MARK: - Encoder probe

final class EncodeStats: @unchecked Sendable {
    let lock = NSLock()
    var submitted: [Int64: Double] = [:]
    var latencies: [Double] = []
    var bytes = 0
    var keyframes = 0
    var errors = 0
}

func makePixelBuffer(width: Int, height: Int, frame: Int) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault, width, height,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        attrs as CFDictionary, &pb)
    guard status == kCVReturnSuccess, let buf = pb else { return nil }
    CVPixelBufferLockBaseAddress(buf, [])
    // Luma: moving gradient with a sharp "text-like" stripe pattern.
    if let y = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let p = y.assumingMemoryBound(to: UInt8.self)
        for row in 0..<height {
            let line = p + row * stride
            for col in 0..<width {
                let v = ((col + frame * 8) & 0xFF) ^ ((row / 8) & 1 == 0 ? 0 : 0x80)
                line[col] = UInt8(truncatingIfNeeded: 16 + (v * 219) / 255)
            }
        }
    }
    if let uv = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
        let p = uv.assumingMemoryBound(to: UInt8.self)
        for row in 0..<(height / 2) {
            memset(p + row * stride, 128, width)
        }
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    return buf
}

func probeEncoder(width: Int, height: Int, frames: Int, requireHardware: Bool) {
    log("== encoder probe \(width)x\(height) requireHardware=\(requireHardware)")
    var spec: [CFString: Any] = [
        kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
    ]
    if requireHardware {
        spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
    }
    let stats = EncodeStats()
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        width: Int32(width), height: Int32(height),
        codecType: kCMVideoCodecType_H264,
        encoderSpecification: spec as CFDictionary,
        imageBufferAttributes: nil,
        compressedDataAllocator: nil,
        outputCallback: nil, refcon: nil,
        compressionSessionOut: &session)
    guard status == noErr, let session else {
        log("encoder.create_status=\(status) (failed)")
        return
    }
    defer { VTCompressionSessionInvalidate(session) }

    func set(_ key: CFString, _ value: CFTypeRef) {
        let s = VTSessionSetProperty(session, key: key, value: value)
        if s != noErr { log("encoder.set \(key) status=\(s)") }
    }
    set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
    set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
    set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
    set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: 600))
    set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: 40_000_000))
    set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: 60))

    var hw: CFTypeRef?
    VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                          allocator: kCFAllocatorDefault, valueOut: &hw)
    log("encoder.using_hardware=\((hw as? Bool).map { String($0) } ?? "unknown")")
    VTCompressionSessionPrepareToEncodeFrames(session)

    var buffers: [CVPixelBuffer] = []
    for i in 0..<8 {
        if let b = makePixelBuffer(width: width, height: height, frame: i) { buffers.append(b) }
    }
    guard !buffers.isEmpty else { log("encoder.pixelbuffer_failed"); return }

    let start = nowMs()
    for i in 0..<frames {
        let pts = CMTime(value: Int64(i), timescale: 60)
        stats.lock.lock(); stats.submitted[Int64(i)] = nowMs(); stats.lock.unlock()
        let s = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffers[i % buffers.count],
            presentationTimeStamp: pts, duration: CMTime(value: 1, timescale: 60),
            frameProperties: nil, infoFlagsOut: nil
        ) { status, _, sample in
            let t = nowMs()
            stats.lock.lock(); defer { stats.lock.unlock() }
            guard status == noErr, let sample else { stats.errors += 1; return }
            let ptsv = CMSampleBufferGetPresentationTimeStamp(sample).value
            if let sub = stats.submitted[ptsv] { stats.latencies.append(t - sub) }
            stats.bytes += CMSampleBufferGetTotalSampleSize(sample)
            if let atts = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
               let first = atts.first, (first[kCMSampleAttachmentKey_NotSync] as? Bool) != true {
                stats.keyframes += 1
            }
        }
        if s != noErr { stats.errors += 1 }
        // Pace like a 60 fps source so the numbers reflect real-time behaviour.
        let target = start + Double(i + 1) * (1000.0 / 60.0)
        let wait = target - nowMs()
        if wait > 0 { usleep(useconds_t(wait * 1000)) }
    }
    VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    let lat = stats.latencies.sorted()
    func pct(_ p: Double) -> String {
        guard !lat.isEmpty else { return "n/a" }
        return String(format: "%.2f", lat[min(lat.count - 1, Int(Double(lat.count) * p))])
    }
    log("encoder.frames_out=\(lat.count) errors=\(stats.errors) keyframes=\(stats.keyframes)")
    log("encoder.latency_ms p50=\(pct(0.5)) p95=\(pct(0.95)) max=\(pct(1.0))")
    log(String(format: "encoder.avg_kbytes_per_frame=%.1f", Double(stats.bytes) / Double(max(lat.count, 1)) / 1024))
}

// MARK: - Capture probe

final class CaptureOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    let lock = NSLock()
    var complete = 0
    var idle = 0
    var other = 0
    var first: Double?
    var last: Double?
    var dirtyRectCount = 0
    var width = 0
    var height = 0

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let t = nowMs()
        lock.lock(); defer { lock.unlock() }
        guard let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = atts.first,
              let raw = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { other += 1; return }
        switch status {
        case .complete:
            complete += 1
            if first == nil { first = t }
            last = t
            if let rects = info[.dirtyRects] as? [Any] { dirtyRectCount += rects.count }
            if let pb = CMSampleBufferGetImageBuffer(sb) {
                width = CVPixelBufferGetWidth(pb); height = CVPixelBufferGetHeight(pb)
            }
        case .idle: idle += 1
        default: other += 1
        }
    }
}

func probeCapture(seconds: Double) async {
    log("== capture probe")
    log("capture.preflight_access=\(CGPreflightScreenCaptureAccess())")
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        log("capture.displays=\(content.displays.count) windows=\(content.windows.count)")
        guard let display = content.displays.first else { log("capture.no_display"); return }
        log("capture.display=\(display.width)x\(display.height) id=\(display.displayID)")
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        let scale = Int(filter.pointPixelScale)
        cfg.width = display.width * max(scale, 1)
        cfg.height = display.height * max(scale, 1)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.queueDepth = 5
        cfg.showsCursor = false
        let out = CaptureOutput()
        let stream = SCStream(filter: filter, configuration: cfg, delegate: nil)
        try stream.addStreamOutput(out, type: .screen, sampleHandlerQueue: DispatchQueue(label: "capture"))
        try await stream.startCapture()
        // Make the screen change so complete frames are produced.
        let changer = Task.detached {
            let end = nowMs() + seconds * 1000
            while nowMs() < end {
                let p = CGPoint(x: Double.random(in: 50...500), y: Double.random(in: 50...500))
                CGWarpMouseCursorPosition(p)
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        changer.cancel()
        try await stream.stopCapture()
        out.lock.lock(); defer { out.lock.unlock() }
        let span = ((out.last ?? 0) - (out.first ?? 0)) / 1000
        let fps = span > 0 ? Double(out.complete - 1) / span : 0
        log("capture.frames complete=\(out.complete) idle=\(out.idle) other=\(out.other)")
        log("capture.size=\(out.width)x\(out.height) dirty_rects=\(out.dirtyRectCount)")
        log(String(format: "capture.complete_fps=%.1f", fps))
    } catch {
        log("capture.error=\(error)")
    }
}

// MARK: - Main

let info = ProcessInfo.processInfo
log("macrdp-probe")
log("os=\(info.operatingSystemVersionString) cpus=\(info.activeProcessorCount) mem_gb=\(info.physicalMemory / 1_073_741_824)")
probeEncoder(width: 1920, height: 1080, frames: 240, requireHardware: false)
probeEncoder(width: 1920, height: 1080, frames: 240, requireHardware: true)
probeEncoder(width: 3840, height: 2160, frames: 120, requireHardware: false)
await probeCapture(seconds: 3)
log("done")
