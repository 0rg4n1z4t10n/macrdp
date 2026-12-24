// macrdp viewer: plays what the remote app plays.

#if os(macOS)
import AVFoundation

final class RemoteSound {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private let queue = DispatchQueue(label: "macrdp.app.sound", qos: .userInteractive)
    private var ready = false
    private var ends: Double = 0 // when what is queued ends, uptime seconds

    /// How much is kept waiting, against pictures and network that come unevenly.
    private let cushion = 0.05
    private let most = 0.2

    /// 16-bit stereo, interleaved, 48 kHz.
    func play(_ samples: Data) {
        queue.async { self.schedule(samples) }
    }

    private func schedule(_ samples: Data) {
        if !ready {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            ready = true
        }
        if !engine.isRunning {
            // No sound output, or it has just changed.
            guard (try? engine.start()) != nil else { return }
            player.play()
            ends = 0
        }
        let frames = samples.count / 4
        let now = Double(uptimeNs()) / 1e9
        if ends > now + most { return }
        if ends < now {
            append(frames: Int(cushion * 48000)) { _, _ in 0 }
            ends = now + cushion
        }
        samples.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            append(frames: frames) { channel, i in Float(Int16(littleEndian: s[i * 2 + channel])) / 32768 }
        }
        ends += Double(frames) / 48000
    }

    private func append(frames: Int, _ sample: (Int, Int) -> Float) {
        guard frames > 0, let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let c = b.floatChannelData else { return }
        b.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<2 { for i in 0..<frames { c[channel][i] = sample(channel, i) } }
        player.scheduleBuffer(b, completionHandler: nil)
    }
}
#endif
