// macrdp viewer: the app's state, the Macs found on the network, and the
// saved connection settings.

import Combine
import CoreGraphics
import Foundation
import Network
import Security
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct DiscoveredMac: Identifiable, Hashable {
    let name: String
    var id: String { name }
}

/// Who this is, for the person at the remote Mac.
enum Person {
    static var name: String {
        #if os(iOS)
        return UIDevice.current.name
        #else
        return NSFullUserName()
        #endif
    }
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
    /// Remote apps keep their own: macOS asks before one program reads what another saved.
    static let service = (Bundle.main.bundleIdentifier ?? "").hasPrefix("io.github.t0rr3sp3dr0.macrdp.app.")
        ? "io.github.t0rr3sp3dr0.macrdp.app" : "io.github.t0rr3sp3dr0.macrdp.viewer"

    static func password(for account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func forget(_ account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: account] as CFDictionary)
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
        /// code: empty until macrdp has asked the person there.
        case asking(code: String, until: Date, accepted: Bool)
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

    @Published private(set) var mode = ViewerMode.control
    /// Shown over the picture for a moment.
    @Published private(set) var notice: String?
    private var noticeEnds: DispatchWorkItem?

    let renderer = FrameRenderer()
    /// The last two minutes of statistics, a second each.
    private(set) var history: [ViewerStats] = []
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
        s.onAsking = { [weak self, weak s] code, seconds in
            guard let self, self.session === s else { return }
            self.phase = .asking(code: code, until: Date().addingTimeInterval(Double(seconds)), accepted: false)
        }
        s.onWelcome = { [weak self, weak s] w in
            guard let self, let s, self.session === s else { return }
            self.welcome = w
            if case .asking(let code, let until, _) = self.phase, s.certificateIsNew {
                self.phase = .asking(code: code, until: until, accepted: true)
            } else {
                self.phase = .connected
                self.modeChanged(limited: false)
            }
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
        s.onStats = { [weak self] st in
            guard let self else { return }
            self.stats = st
            self.history.append(st)
            if self.history.count > 120 { self.history.removeFirst(self.history.count - 120) }
        }
        s.onMode = { [weak self, weak s] in
            guard let self, let s, self.session === s else { return }
            self.modeChanged(limited: true)
        }
        s.onCursorShape = { [weak self] image, hot in
            self?.cursorImage = image
            self?.cursorHot = hot
        }
        s.onCursorPosition = { [weak self] p in self?.remoteCursor = p }
        session = s
        mode = options.mode
        history.removeAll()
        phase = options.askAs == nil ? .connecting : .asking(code: "", until: .distantFuture, accepted: false)
        s.start()
    }

    // MARK: Watching, guiding, controlling

    func allows(_ m: ViewerMode) -> Bool { session?.modes.allows(m) ?? false }

    func setMode(_ m: ViewerMode) {
        session?.setMode(m)
        modeChanged(limited: false)
    }

    private func modeChanged(limited: Bool) {
        guard let modes = session?.modes else { return }
        let now = modes.mode
        guard now != mode || now != modes.wanted else { return objectWillChange.send() }
        let same = now == mode
        mode = now
        if now == modes.wanted { return tell(now.doing) }
        if same && limited { return objectWillChange.send() }
        if modes.most < modes.wanted {
            tell(now == .guide ? "That Mac lets you point things out, not control it" : "That Mac only lets you watch")
        } else {
            tell("Only watching: pointing things out needs a newer macrdp on that Mac")
        }
    }

    /// Something that this mode doesn't do was tried.
    func refused() { tell(mode == .guide ? "Pointing things out: your keys and scrolling stay here" : "Only watching: nothing you do here reaches that Mac") }

    private func tell(_ text: String) {
        noticeEnds?.cancel()
        notice = text
        let ends = DispatchWorkItem { [weak self] in self?.notice = nil }
        noticeEnds = ends
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: ends)
    }

    /// The last minute in a few lines, to paste somewhere.
    func summary() -> String {
        let last = Array(history.suffix(60))
        guard !last.isEmpty else { return "macrdp Viewer: no numbers yet" }
        func median(_ v: [Double]) -> Double {
            let s = v.sorted()
            return s.isEmpty ? 0 : s[s.count / 2]
        }
        let clock = last.filter { $0.clockLatencyMs > 0 }
        var lines = [
            String(format: "macrdp Viewer, last %d seconds: %dx%d %@", last.count, last.last!.width, last.last!.height,
                   last.last!.codec.shortName),
            String(format: "latency (Mac's capture to decoded here): median %.1f ms, 95th percentile %.1f ms",
                   median(last.map(\.latencyMs)), median(last.map(\.latencyP95Ms))),
            String(format: "frames per second %.1f, %.1f Mbit/s, encode %.1f ms, network %.1f ms, decode %.1f ms, ping %.1f ms",
                   median(last.map(\.fps)), median(last.map(\.mbps)), median(last.map(\.encodeMs)),
                   median(last.map(\.networkMs)), median(last.map(\.decodeMs)), median(last.map(\.rttMs))),
        ]
        if !clock.isEmpty {
            lines.append(String(format: "latency clock (Mac's screen to decoded here): median %.1f ms, 95th percentile %.1f ms",
                                median(clock.map(\.clockLatencyMs)), median(clock.map(\.clockLatencyP95Ms))))
        }
        return lines.joined(separator: "\n")
    }

    func copySummary() {
        #if os(iOS)
        UIPasteboard.general.string = summary()
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary(), forType: .string)
        #endif
    }

    /// The person at the Mac saw the same code.
    func sameCode() {
        session?.rememberCertificate()
        phase = .connected
        modeChanged(limited: false)
    }

    func disconnect() {
        session?.stop()
        session = nil
        renderer.clear()
        stats = nil
        if phase != .idle { phase = .idle }
    }
}
