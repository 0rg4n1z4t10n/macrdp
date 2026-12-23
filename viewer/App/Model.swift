// macrdp viewer: the app's state, the Macs found on the network, and the
// saved connection settings.

import Combine
import CoreGraphics
import Foundation
import Network
import Security
import SwiftUI

struct DiscoveredMac: Identifiable, Hashable {
    let name: String
    var id: String { name }
}

enum PictureSize: String, CaseIterable, Identifiable {
    case fit, half, full
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fit: return "Fit this screen"
        case .half: return "Half of this screen (faster)"
        case .full: return "The Mac's full size"
        }
    }
}

enum Keychain {
    static let service = "io.github.t0rr3sp3dr0.macrdp.viewer"

    static func password(for account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func save(_ password: String, for account: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
        var add = q
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}

final class ViewerModel: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, connected
        case failed(String)
    }

    @Published var phase: Phase = .idle
    @Published var macs: [DiscoveredMac] = []
    @Published var stats: ViewerStats?
    @Published var welcome: ViewerWelcome?
    @Published var changedCertificate: String?
    @Published var cursorImage: CGImage?
    @Published var cursorHot = CGPoint.zero
    /// Where the Mac's pointer is, in picture pixels.
    @Published var remoteCursor = CGPoint.zero

    let renderer = FrameRenderer()
    private(set) var session: ViewerSession?
    private var browser: NWBrowser?
    private var lastTarget: (String, UInt16, Bool)?

    func startBrowsing() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_macrdp._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let names = results.compactMap { r -> String? in
                if case .service(let name, _, _, _) = r.endpoint { return name }
                return nil
            }
            DispatchQueue.main.async {
                self?.macs = Array(Set(names)).sorted().map { DiscoveredMac(name: $0) }
            }
        }
        b.start(queue: .main)
        browser = b
    }

    /// host: an address or name, or a Bonjour name when bonjour is true.
    func connect(host: String, port: UInt16, bonjour: Bool, options: ViewerOptions) {
        disconnect()
        let endpoint: NWEndpoint
        if bonjour {
            endpoint = .service(name: host, type: "_macrdp._tcp", domain: "local.", interface: nil)
        } else {
            endpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 3399)
        }
        lastTarget = (host, port, bonjour)
        let s = ViewerSession(endpoint: endpoint, hostKey: bonjour ? "bonjour:" + host : host + ":\(port)",
                              options: options, renderer: renderer)
        s.onWelcome = { [weak self] w in
            self?.welcome = w
            self?.phase = .connected
        }
        s.onClose = { [weak self, weak s] message, fingerprint in
            guard let self, let s, self.session === s else { return }
            self.session = nil
            self.renderer.clear()
            self.stats = nil
            if let fingerprint {
                self.changedCertificate = fingerprint
                self.phase = .failed(message ?? "The Mac's certificate changed.")
            } else {
                self.phase = message.map { .failed($0) } ?? .idle
            }
        }
        s.onStats = { [weak self] st in self?.stats = st }
        s.onCursorShape = { [weak self] image, hot in
            self?.cursorImage = image
            self?.cursorHot = hot
        }
        s.onCursorPosition = { [weak self] p in self?.remoteCursor = p }
        session = s
        phase = .connecting
        s.start()
    }

    func disconnect() {
        session?.stop()
        session = nil
        renderer.clear()
        stats = nil
        if phase != .idle { phase = .idle }
    }
}
