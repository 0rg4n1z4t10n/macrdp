// macrdp viewer: TLS over TCP to macrdp, with the server's certificate
// remembered the first time (as RDP clients do) and checked after that.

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
    private var seenFingerprint: String?
    private var closed = false

    /// Called on `queue` for every message (type, fields).
    var onMessage: ((UInt8, Data) -> Void)?
    var onReady: (() -> Void)?
    var onClose: ((ConnectionError?) -> Void)?

    init(endpoint: NWEndpoint, hostKey: String, trustNewCertificate: Bool) {
        self.endpoint = endpoint
        self.hostKey = hostKey
        self.trustNewCertificate = trustNewCertificate
    }

    func start() {
        let tls = NWProtocolTLS.Options()
        let hostKey = self.hostKey
        let trustNew = trustNewCertificate
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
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
            CertificateStore.remember(fp, for: hostKey)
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
        onClose?(error)
    }

    func cancel() {
        queue.async { self.finish(nil) }
    }

    func send(_ data: Data) {
        connection?.send(content: data, completion: .idempotent)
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
            self.onMessage?(type, data.dropFirst())
            self.receiveHeader()
        }
    }
}
