// macrdp viewer: messages by UDP, beside the TLS connection
// (docs/viewer-transport.md). transport/ does the work; here are its keys, its
// socket and what goes on which of its streams.

import CryptoKit
import Foundation
import Network

public struct LinkStats: Sendable {
    /// Messages go by UDP now (else TCP carries them).
    public var usable = false
    public var lossRate = 0.0
    public var rttMs = 0.0
    public var recovered: UInt64 = 0
    public var datagramSize = 0
}

/// What macrdp says about its UDP port, over TLS.
struct LinkOffer {
    let port: UInt16
    let connection: UInt32
    let receiveKey: SymmetricKey
    let sendKey: SymmetricKey

    init?(_ body: Data) {
        var r = MessageReader(body)
        port = r.u16()
        connection = r.u32()
        receiveKey = SymmetricKey(data: r.bytes(Int(DG_KEY_SIZE)))
        sendKey = SymmetricKey(data: r.bytes(Int(DG_KEY_SIZE)))
        if r.bad || port == 0 || connection == 0 { return nil }
    }
}

final class ViewerLink {
    private enum Stream {
        static let input = UInt32(DG_CONTROL)
        static let acks: UInt32 = 1
    }

    private let offer: LinkOffer
    private let lock = NSLock()
    private var port: OpaquePointer?
    private var link: OpaquePointer?

    /// A message (type and fields) and the number of control messages it came after. On any thread.
    private let received: (_ stream: UInt32, _ barrier: UInt32, Data) -> Void
    /// A whole message to send over TCP. On any thread.
    private let tcp: (Data) -> Void

    init?(offer: LinkOffer, host: NWEndpoint.Host, received: @escaping (UInt32, UInt32, Data) -> Void, tcp: @escaping (Data) -> Void) {
        self.offer = offer
        self.received = received
        self.tcp = tcp
        guard let (peer, here) = Self.addresses(host, offer.port) else { return nil }
        port = here.withUnsafeBytes { dgport_open($0.bindMemory(to: sockaddr.self).baseAddress!, socklen_t(here.count)) }
        guard let port else { return nil }
        var cb = dglink_callbacks()
        cb.context = Unmanaged.passUnretained(self).toOpaque()
        cb.seal = { context, nonce, aad, aadSize, plain, n, out in
            let me = Unmanaged<ViewerLink>.fromOpaque(context!).takeUnretainedValue()
            guard let nonce = try? AES.GCM.Nonce(data: UnsafeRawBufferPointer(start: nonce, count: Int(DG_NONCE_SIZE))),
                  let box = try? AES.GCM.seal(UnsafeRawBufferPointer(start: plain, count: n), using: me.offer.sendKey, nonce: nonce,
                                              authenticating: UnsafeRawBufferPointer(start: aad, count: aadSize)) else { return false }
            box.ciphertext.copyBytes(to: out!, count: n)
            box.tag.copyBytes(to: out! + n, count: Int(DG_TAG_SIZE))
            return true
        }
        cb.open = { context, nonce, aad, aadSize, sealed, n, out in
            let me = Unmanaged<ViewerLink>.fromOpaque(context!).takeUnretainedValue()
            let size = n - Int(DG_TAG_SIZE)
            guard size >= 0, let nonce = try? AES.GCM.Nonce(data: UnsafeRawBufferPointer(start: nonce, count: Int(DG_NONCE_SIZE))),
                  let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: UnsafeRawBufferPointer(start: sealed, count: size),
                                                   tag: UnsafeRawBufferPointer(start: sealed! + size, count: Int(DG_TAG_SIZE))),
                  let plain = try? AES.GCM.open(box, using: me.offer.receiveKey,
                                                authenticating: UnsafeRawBufferPointer(start: aad, count: aadSize)) else { return false }
            plain.copyBytes(to: out!, count: size)
            return true
        }
        cb.deliver = { context, stream, barrier, message, n in
            let me = Unmanaged<ViewerLink>.fromOpaque(context!).takeUnretainedValue()
            me.received(stream, barrier, Data(bytesNoCopy: message!, count: n, deallocator: .free))
        }
        cb.tcp = { context, stream, number, barrier, message, n in
            let me = Unmanaged<ViewerLink>.fromOpaque(context!).takeUnretainedValue()
            var w = MessageWriter(Msg.numbered, capacity: n + 17)
            w.u32(stream)
            w.u32(number)
            w.u32(barrier)
            w.raw(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: message!), count: n, deallocator: .none))
            me.tcp(w.finished())
        }
        link = peer.withUnsafeBytes { dglink_new(port, offer.connection, $0.bindMemory(to: sockaddr.self).baseAddress!, socklen_t(peer.count), &cb) }
        guard link != nil else {
            dgport_close(port)
            self.port = nil
            return nil
        }
    }

    deinit { stop() }

    /// Not from received.
    func stop() {
        lock.lock()
        let (l, p) = (link, port)
        link = nil
        port = nil
        lock.unlock()
        if let l { dglink_free(l) }
        if let p { dgport_close(p) }
    }

    /// A message as MessageWriter.finished() makes it.
    func send(_ message: Data) {
        let type = message[message.startIndex + 4]
        let stream = type == Msg.ping || type == Msg.ack || type == Msg.windowAck ? Stream.acks : Stream.input
        lock.lock()
        defer { lock.unlock() }
        guard let link else { return }
        message.withUnsafeBytes { dglink_send(link, stream, $0.baseAddress! + 4, $0.count - 4, true) }
    }

    /// The fields of a numbered message that came over TCP.
    func receive(_ body: Data) {
        var r = MessageReader(body)
        let stream = r.u32(), number = r.u32(), barrier = r.u32()
        let message = r.rest()
        guard !r.bad, !message.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let link else { return }
        message.withUnsafeBytes { dglink_receive_tcp(link, stream, number, barrier, $0.baseAddress!, $0.count) }
    }

    var stats: LinkStats? {
        var s = dg_stats()
        lock.lock()
        defer { lock.unlock() }
        guard let link else { return nil }
        dglink_stats(link, &s)
        return LinkStats(usable: s.usable, lossRate: s.lossRate, rttMs: s.rttMs, recovered: s.recovered, datagramSize: Int(s.datagramSize))
    }

    /// macrdp's address and one of ours to match, as sockaddr bytes.
    private static func addresses(_ host: NWEndpoint.Host, _ port: UInt16) -> (Data, Data)? {
        switch host {
        case .ipv4(let address):
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            var any = a
            a.sin_port = port.bigEndian
            _ = withUnsafeMutableBytes(of: &a.sin_addr) { address.rawValue.copyBytes(to: $0) }
            return (Data(bytes: &a, count: MemoryLayout<sockaddr_in>.size), Data(bytes: &any, count: MemoryLayout<sockaddr_in>.size))
        case .ipv6(let address):
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            a.sin6_family = sa_family_t(AF_INET6)
            var any = a
            a.sin6_port = port.bigEndian
            a.sin6_scope_id = UInt32(address.interface?.index ?? 0)
            _ = withUnsafeMutableBytes(of: &a.sin6_addr) { address.rawValue.copyBytes(to: $0) }
            return (Data(bytes: &a, count: MemoryLayout<sockaddr_in6>.size), Data(bytes: &any, count: MemoryLayout<sockaddr_in6>.size))
        default:
            return nil
        }
    }
}
