// macrdp viewer: TLS over TCP to macrdp, with the server's certificate
// remembered the first time (as RDP clients do) and checked after that, and
// UDP beside it once macrdp offers it (Link.swift).

import CryptoKit
import Foundation
import Network
import Security

public enum ConnectionError: Error, CustomStringConvertible {
    case certificateChanged(String)
    case failed(String)
    case closed

    public var description: String {
        switch self {
        case .certificateChanged:
            return "This Mac's certificate is not the one it had before."
        case .failed(let why): return why
        case .closed: return "The connection closed."
        }
    }
}

/// Remembered certificate fingerprints, by host.
public enum CertificateStore {
    static func key(_ host: String) -> String { "certificate." + host }
    public static func fingerprint(for host: String) -> String? {
        UserDefaults.standard.string(forKey: key(host))
    }
    public static func remember(_ fingerprint: String, for host: String) {
        UserDefaults.standard.set(fingerprint, forKey: key(host))
    }
}

final class ViewerConnection {
    let queue = DispatchQueue(label: "macrdp.viewer.net", qos: .userInteractive)
    private var connection: NWConnection?
    private let endpoint: NWEndpoint
    private let hostKey: String
    private let trustNewCertificate: Bool
    /// Asking to be let in: the certificate is remembered only once someone has compared the code.
    private let asking: Bool
    private var seenFingerprint: String?
    private var closed = false

    private let linkLock = NSLock()
    private var link: ViewerLink?
    private var controlMessages: UInt32 = 0
    private var gone: [UInt32: UInt32] = [:] // a window, and the number of the message that it had closed

    /// Called on `queue` for every message (type, fields).
    var onMessage: ((UInt8, Data) -> Void)?
    var onReady: (() -> Void)?
    var onClose: ((ConnectionError?) -> Void)?

    init(endpoint: NWEndpoint, hostKey: String, trustNewCertificate: Bool, asking: Bool = false) {
        self.endpoint = endpoint
        self.hostKey = hostKey
        self.trustNewCertificate = trustNewCertificate
        self.asking = asking
    }

    func start() {
        let tls = NWProtocolTLS.Options()
        let hostKey = self.hostKey
        let trustNew = trustNewCertificate
        let asking = self.asking
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, asking ? .TLSv13 : .TLSv12)
        // A resumed connection would not show its certificate.
        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { [weak self] _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let leaf = chain.first else {
                complete(false)
                return
            }
            let der = SecCertificateCopyData(leaf) as Data
            let fp = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
            self?.seenFingerprint = fp
            if let known = CertificateStore.fingerprint(for: hostKey), known != fp, !trustNew {
                complete(false)
                return
            }
            if !asking { CertificateStore.remember(fp, for: hostKey) }
            complete(true)
        }, queue)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.connectionTimeout = 10
        let params = NWParameters(tls: tls, tcp: tcp)
        params.serviceClass = .interactiveVideo
        params.prohibitedInterfaceTypes = [.cellular]

        let c = NWConnection(to: endpoint, using: params)
        connection = c
        c.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onReady?()
                self.receiveHeader()
            case .failed(let error):
                self.finish(self.describe(error))
            case .waiting(let error):
                // No route yet (Wi-Fi off, wrong address): give up rather than wait forever.
                self.finish(self.describe(error))
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        c.start(queue: queue)
    }

    private func describe(_ error: NWError) -> ConnectionError {
        if case .tls = error, let fp = seenFingerprint,
           let known = CertificateStore.fingerprint(for: hostKey), known != fp {
            return .certificateChanged(fp)
        }
        return .failed(error.localizedDescription)
    }

    private func finish(_ error: ConnectionError?) {
        if closed { return }
        closed = true
        connection?.cancel()
        currentLink?.stop()
        onClose?(error)
    }

    var certificateIsNew: Bool { seenFingerprint == nil || seenFingerprint != CertificateStore.fingerprint(for: hostKey) }

    func rememberCertificate() {
        if let fp = seenFingerprint { CertificateStore.remember(fp, for: hostKey) }
    }

    /// A secret that only the two ends of this TLS connection have (RFC 9266).
    func secret(label: String, count: Int) -> Data? {
        guard let tls = connection?.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
              let made = label.withCString({ sec_protocol_metadata_create_secret(tls.securityProtocolMetadata, label.utf8.count, $0, count) })
        else { return nil }
        let secret = Data(made as DispatchData)
        return secret.count == count ? secret : nil
    }

    func cancel() {
        queue.async { self.finish(nil) }
    }

    func send(_ data: Data) {
        linkLock.lock()
        defer { linkLock.unlock() }
        if let link { link.send(data) } else { sendTCP(data) }
    }

    private func sendTCP(_ data: Data) {
        connection?.send(content: data, completion: .idempotent)
    }

    // MARK: By UDP

    private var currentLink: ViewerLink? {
        linkLock.lock()
        defer { linkLock.unlock() }
        return link
    }

    var linkStats: LinkStats? { currentLink?.stats }

    private func startLink(_ body: Data) {
        guard !closed, currentLink == nil, let offer = LinkOffer(body), case .hostPort(let host, _)? = connection?.currentPath?.remoteEndpoint else { return }
        guard let l = ViewerLink(offer: offer, host: host, received: { [weak self] stream, barrier, message in
            guard let self else { return }
            self.queue.async { self.numbered(stream, barrier, message) }
        }, tcp: { [weak self] in self?.sendTCP($0) }) else { return }
        // Goes over TCP, as UDP isn't up yet, and so after everything that had no number.
        linkLock.lock()
        defer { linkLock.unlock() }
        l.send(MessageWriter(Msg.linked).finished())
        link = l
    }

    /// A numbered message that came over TCP.
    private func numbered(_ body: Data) {
        if let link = currentLink { return link.receive(body) }
        // Without UDP here, all of them come this way and in order.
        var r = MessageReader(body)
        let stream = r.u32()
        _ = r.u32()
        let barrier = r.u32()
        numbered(stream, barrier, r.rest())
    }

    private func numbered(_ stream: UInt32, _ barrier: UInt32, _ message: Data) {
        guard !closed, let type = message.first else { return }
        let body = message.dropFirst()
        if stream == 0 { controlMessages += 1 }
        switch type {
        case Msg.windowGone:
            var r = MessageReader(body)
            gone[r.u32()] = controlMessages
        case Msg.windowFormat, Msg.windowPicture, Msg.windowMask, Msg.windowStill:
            // Sent before the window closed, but overtaken by that.
            var r = MessageReader(body)
            if let at = gone[r.u32()], barrier <= at { return }
        default:
            break
        }
        onMessage?(type, body)
    }

    private func receiveHeader() {
        connection?.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, complete, error in
            guard let self else { return }
            guard let data, data.count == 4, error == nil else {
                self.finish(error.map { self.describe($0) } ?? (complete ? nil : .closed))
                return
            }
            let b = [UInt8](data)
            let n = Int(UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24))
            guard n >= 1, n < 64 << 20 else {
                self.finish(.failed("macrdp sent something this viewer does not understand."))
                return
            }
            self.receiveBody(n)
        }
    }

    private func receiveBody(_ n: Int) {
        connection?.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] data, _, complete, error in
            guard let self else { return }
            guard let data, data.count == n, error == nil else {
                self.finish(error.map { self.describe($0) } ?? (complete ? nil : .closed))
                return
            }
            let type = data[data.startIndex]
            switch type {
            case Msg.linkOffer: self.startLink(data.dropFirst())
            case Msg.numberedBack: self.numbered(data.dropFirst())
            default: self.onMessage?(type, data.dropFirst())
            }
            self.receiveHeader()
        }
    }
}
